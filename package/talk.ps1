<#
.SYNOPSIS
    Ask the assistant something and hear the answer.

.DESCRIPTION
    With no arguments it records from your microphone: press Enter to start,
    Enter again to stop. Then it sends the recording through both models and
    plays the spoken reply.

    Recording needs ffmpeg on your PATH. Without it, pass a WAV you already
    have with -InputWav.

.PARAMETER InputWav
    Send this recording instead of using the microphone.

.PARAMETER Text
    Skip the microphone entirely and just have it speak this text back.

.PARAMETER Output
    Where to write the spoken reply. Default: reply.wav next to this script.

.PARAMETER NoPlay
    Write the reply but do not play it.

.PARAMETER NoStream
    Wait for the whole answer before speaking any of it. By default the reply is
    streamed: each finished sentence is spoken while the model writes the next,
    which starts the audio about a second sooner. Streaming needs Python on your
    PATH; without it this falls back to the non-streaming path automatically.

.PARAMETER Voice
    Speak the reply in this voice, by name. The speech server lists what it has:
        (Invoke-RestMethod http://127.0.0.1:8100/v1/audio/voices).voices.name
    Left out, it uses whatever voice the server started with.

.PARAMETER Device
    ffmpeg microphone name, if the automatic pick is wrong. List them with:
        ffmpeg -list_devices true -f dshow -i dummy

.EXAMPLE
    .\talk.ps1
.EXAMPLE
    .\talk.ps1 -InputWav C:\recordings\question.wav
#>
[CmdletBinding()]
param(
    [string]$InputWav,
    [string]$Text,
    [string]$Output,
    [string]$Voice,
    [switch]$NoPlay,
    [string]$Device,
    [switch]$NoStream,
    [int]$MaxSeconds = 30
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')

$cfg = Get-Config
$llmUrl = "http://127.0.0.1:$($cfg.llmPort)"
$ttsUrl = "http://127.0.0.1:$($cfg.ttsPort)"
if (-not $Output) { $Output = Join-Path $PSScriptRoot 'reply.wav' }

function Test-ServerUp {
    param([string]$Url, [string]$Label)
    try {
        Invoke-WebRequest -Uri "$Url/health" -UseBasicParsing -TimeoutSec 3 | Out-Null
        return $true
    } catch {
        Write-Fail "$Label is not answering on $Url."
        Write-Warn2 "Start it first: double-click 'Start Voice Assistant.bat' and wait for READY."
        return $false
    }
}

if (-not (Test-ServerUp $llmUrl 'The thinking model')) { exit 1 }
if (-not (Test-ServerUp $ttsUrl 'The speaking model')) { exit 1 }

# ------------------------------------------------------------------ recording
function Get-DefaultMic {
    # ffmpeg prints the device list to stderr; run via cmd so PowerShell never
    # sees stderr directly (with ErrorActionPreference=Stop, any stderr line --
    # even a harmless driver notice -- would otherwise kill the script).
    $out = & cmd /c "ffmpeg -hide_banner -list_devices true -f dshow -i dummy 2>&1" | Out-String
    foreach ($line in ($out -split "`r?`n")) {
        if ($line -match '"([^"]+)"\s*\(audio\)') { return $Matches[1] }
    }
    return $null
}

function Start-Recording {
    param([string]$Path)
    $ff = Get-Command ffmpeg -ErrorAction SilentlyContinue
    if (-not $ff) {
        Write-Fail "No microphone recorder found."
        Write-Warn2 "Install ffmpeg (winget install Gyan.FFmpeg) and try again, or record"
        Write-Warn2 "with Windows Sound Recorder, save as WAV, and run:"
        Write-Warn2 "    .\talk.ps1 -InputWav C:\path\to\your.wav"
        return $null
    }
    $mic = if ($Device) { $Device } else { Get-DefaultMic }
    if (-not $mic) {
        Write-Fail "ffmpeg could not find a microphone."
        Write-Warn2 "List your devices with:  ffmpeg -list_devices true -f dshow -i dummy"
        Write-Warn2 "then pass the one you want:  .\talk.ps1 -Device ""Microphone (Realtek)"""
        return $null
    }
    Write-Info "microphone: $mic"
    Write-Host ""
    Write-Host "  Press Enter to start speaking..." -ForegroundColor White
    [void][Console]::ReadLine()

    # Build the command line by hand: the device name contains spaces, and
    # Start-Process -ArgumentList joins arguments without quoting them.
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $ff.Source
    $psi.Arguments = ('-hide_banner -loglevel error -y -f dshow -i "audio={0}" -ar 24000 -ac 1 "{1}"' -f $mic, $Path)
    $psi.UseShellExecute = $false
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $p = [System.Diagnostics.Process]::Start($psi)
    $errTask = $p.StandardError.ReadToEndAsync()

    Write-Host "  Recording. Press Enter when you have finished." -ForegroundColor Green
    [void][Console]::ReadLine()
    # Ask ffmpeg to stop cleanly so it finalizes the WAV header; kill only if
    # it does not oblige.
    try { $p.StandardInput.Write('q'); $p.StandardInput.Close() } catch { }
    if (-not $p.WaitForExit(3000)) { try { $p.Kill() } catch { }; $p.WaitForExit() }
    Set-Content -Path (Join-Path $PSScriptRoot 'logs\rec.err.log') -Value $errTask.Result
    if (-not (Test-Path $Path) -or (Get-Item $Path).Length -lt 1000) {
        Write-Fail "The recording came out empty. Is the microphone muted?"
        return $null
    }
    Write-Ok ("recorded {0}" -f (Format-Size (Get-Item $Path).Length))
    return $Path
}

$logDir = Join-Path $PSScriptRoot 'logs'
if (-not (Test-Path $logDir)) { New-Item -ItemType Directory -Path $logDir -Force | Out-Null }

$wav = $null
if (-not $Text) {
    if ($InputWav) {
        if (-not (Test-Path $InputWav)) { Write-Fail "No such file: $InputWav"; exit 1 }
        $wav = (Resolve-Path $InputWav).Path
        Write-Info "using $wav"
    } else {
        $wav = Start-Recording -Path (Join-Path $PSScriptRoot 'question.wav')
        if (-not $wav) { exit 1 }
    }
}

# ------------------------------------------------------------------ streaming
# The Python chain speaks each sentence as soon as the model finishes it, so the
# reply starts about a second sooner. Only for the recorded path: -Text here
# means "just read this out", which has nothing to stream.
$voiceChat = Join-Path (Split-Path $PSScriptRoot -Parent) 'scripts\voice-chat.py'
if ($wav -and -not $NoStream -and (Test-Path $voiceChat)) {
    $py = Get-Command python -ErrorAction SilentlyContinue
    if (-not $py) { $py = Get-Command py -ErrorAction SilentlyContinue }
    if ($py) {
        Write-Step "Thinking"
        $pyArgs = @($voiceChat, $wav, '-o', $Output,
                    '--llm-url', $llmUrl, '--tts-url', $ttsUrl,
                    '--max-seconds', $MaxSeconds)
        if ($Voice)  { $pyArgs += @('--voice', $Voice) }
        if ($NoPlay) { $pyArgs += '--no-play' }
        & $py.Source @pyArgs
        if ($LASTEXITCODE -eq 0) {
            Write-Ok ("wrote {0} ({1})" -f $Output, (Format-Size (Get-Item $Output).Length))
            exit 0
        }
        Write-Warn2 "Streaming failed; falling back to the plain path."
    }
}

# ---------------------------------------------------------------- ask + speak
$t0 = Get-Date

if ($Text) {
    $reply = $Text
    $tLlm = 0
} else {
    Write-Step "Thinking"
    $b64 = [Convert]::ToBase64String([IO.File]::ReadAllBytes($wav))
    $payload = @{
        model = 'gemma'
        temperature = 0.7
        max_tokens = 192
        messages = @(
            @{ role = 'system'; content = 'You are a helpful voice assistant. Reply in one or two short conversational sentences.' },
            @{ role = 'user'; content = @(
                @{ type = 'text'; text = 'What did the speaker say? Answer them.' },
                @{ type = 'input_audio'; input_audio = @{ data = $b64; format = 'wav' } }
            )}
        )
    } | ConvertTo-Json -Depth 10 -Compress

    try {
        $resp = Invoke-RestMethod -Uri "$llmUrl/v1/chat/completions" -Method Post -Body $payload `
                -ContentType 'application/json' -TimeoutSec 300
    } catch {
        Write-Fail "The thinking model could not answer: $($_.Exception.Message)"
        exit 1
    }
    $reply = $resp.choices[0].message.content
    if ($reply) { $reply = $reply.Trim() }
    $tLlm = ((Get-Date) - $t0).TotalSeconds

    if (-not $reply) {
        Write-Fail "The model replied with nothing at all."
        Write-Warn2 "This is almost always the '--reasoning off' flag going missing."
        Write-Warn2 "Restart with 'Start Voice Assistant.bat', which always sets it."
        exit 1
    }
}

Write-Host ""
Write-Host "  $reply" -ForegroundColor White
Write-Host ""

Write-Step "Speaking"
$t1 = Get-Date
$body = @{ input = $reply; response_format = 'wav' }
if ($MaxSeconds -gt 0) { $body.max_seconds = $MaxSeconds }
if ($Voice) { $body.voice = $Voice }   # OpenAI's field name
try {
    $r = Invoke-WebRequest -Uri "$ttsUrl/v1/audio/speech" -Method Post -UseBasicParsing `
         -Body ($body | ConvertTo-Json) -ContentType 'application/json' -TimeoutSec 300
} catch {
    Write-Fail "The speaking model could not answer: $($_.Exception.Message)"
    exit 1
}
$bytes = $r.RawContentStream.ToArray()
if ($bytes.Length -lt 44 -or [Text.Encoding]::ASCII.GetString($bytes[0..3]) -ne 'RIFF') {
    Write-Fail "The speaking model did not return a WAV file."
    exit 1
}
[IO.File]::WriteAllBytes($Output, $bytes)
$tTts = ((Get-Date) - $t1).TotalSeconds

Write-Ok ("wrote {0} ({1})" -f $Output, (Format-Size $bytes.Length))
Write-Info ("thinking {0:N2}s + speaking {1:N2}s = {2:N2}s" -f $tLlm, $tTts, ((Get-Date) - $t0).TotalSeconds)

if (-not $NoPlay) {
    try {
        $player = New-Object System.Media.SoundPlayer $Output
        $player.PlaySync()
    } catch {
        Write-Warn2 "Could not play the audio automatically. Open it yourself: $Output"
    }
}
