<#
.SYNOPSIS
    Starts the two local servers, warms them up, and tells you when you can talk.

.DESCRIPTION
    Leave this window open while you use the assistant. Press Ctrl+C here to
    shut both servers down cleanly.

.PARAMETER GpuIndex
    Override the card the language model uses, just for this run.

.PARAMETER NoWarmup
    Skip the warm-up requests. Faster to "ready", but your first real question
    will take about half a minute longer.

.PARAMETER NoWebUi
    Do not start the browser front end, and do not open a browser window.
#>
[CmdletBinding()]
param(
    [int]$GpuIndex = -1,
    [switch]$NoWarmup,
    [switch]$NoWebUi
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')

$cfg = Get-Config
if ($GpuIndex -ge 0) { $cfg.gpuIndex = $GpuIndex }

$logDir = Join-Path $PSScriptRoot 'logs'
if (-not (Test-Path $logDir)) { New-Item -ItemType Directory -Path $logDir -Force | Out-Null }

$llmUrl = "http://127.0.0.1:$($cfg.llmPort)"
$ttsUrl = "http://127.0.0.1:$($cfg.ttsPort)"

$children = New-Object System.Collections.ArrayList
$job = New-KillOnCloseJob
if ($job -eq [IntPtr]::Zero) {
    Write-Warn2 "could not set up automatic cleanup; close this window with Ctrl+C, not the X"
}

function Stop-Children {
    foreach ($p in $children) {
        if ($p -and -not $p.HasExited) {
            try { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue } catch { }
        }
    }
}

function Assert-Path {
    param([string]$Value, [string]$What)
    if (-not $Value) { throw "$What is not configured. Run setup.ps1 first." }
    $p = Resolve-ConfigPath $Value
    if (-not (Test-Path $p)) { throw "$What is missing: $p`nRun setup.ps1 to fetch it." }
    return $p
}

Write-Host ""
Write-Host "  Local Voice Assistant" -ForegroundColor White
Write-Host "  starting up - this takes about a minute the first time" -ForegroundColor DarkGray

# --------------------------------------------------------------------- checks
Write-Step "Checking everything is where it should be"

$binLlm  = Assert-Path $cfg.bin.llamaServer     'llama-server.exe'
$binTts  = Assert-Path $cfg.bin.llamaTtsServer  'llama-tts-server.exe'
if ($cfg.ttsOnCpu -and $cfg.bin.llamaTtsServerCpu) {
    $cpuBin = Resolve-ConfigPath $cfg.bin.llamaTtsServerCpu
    if (Test-Path $cpuBin) { $binTts = $cpuBin }
}
$mLlm    = Assert-Path $cfg.models.llm        'the language model'
$mLlmMm  = Assert-Path $cfg.models.llmMmproj  'the language model projector'
$mTts    = Assert-Path $cfg.models.tts        'the speech model'
$mTtsMm  = Assert-Path $cfg.models.ttsMmproj  'the speech model projector'
$mVoice  = Assert-Path $cfg.models.voice      'the reference voice'
Write-Ok "all files present"

# The voice library: a folder of reference WAVs, one voice per file. Created if
# it is missing so the "add a voice" card in the web UI always has somewhere to
# write; setup.ps1 fills it with a few presets.
$voicesDir = if ($cfg.models.voicesDir) { Resolve-ConfigPath $cfg.models.voicesDir }
             else { Join-Path (Split-Path $mVoice -Parent) 'voices' }
if (-not (Test-Path $voicesDir)) {
    New-Item -ItemType Directory -Path $voicesDir -Force | Out-Null
}
$voiceCount = @(Get-ChildItem -Path $voicesDir -Filter '*.wav' -File -ErrorAction SilentlyContinue).Count
Write-Ok ("voice library: {0} voice(s) in {1}" -f $voiceCount, $voicesDir)

foreach ($port in @($cfg.llmPort, $cfg.ttsPort)) {
    $busy = Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue
    if ($busy) {
        throw "Port $port is already in use. Another copy may still be running - close it, or change the port in package\config.local.json."
    }
}
Write-Ok "ports $($cfg.llmPort) and $($cfg.ttsPort) are free"

try {
    # ---------------------------------------------------------- language model
    Write-Step "Starting the part that listens and thinks"

    # CUDA_VISIBLE_DEVICES is read when the process starts, so setting it here
    # and launching immediately pins this child - and only this child - to one
    # card. On a multi-GPU machine that keeps it off a card you are using.
    $env:CUDA_VISIBLE_DEVICES = "$($cfg.gpuIndex)"

    $llmArgs = @(
        '-m', $mLlm,
        '--mmproj', $mLlmMm,
        '-ngl', "$($cfg.llmGpuLayers)",
        '-c', "$($cfg.contextSize)",
        # Gemma 4 is a thinking model. Left on, it spends the whole token budget
        # reasoning and returns empty content, which the speech server then
        # refuses. This flag is not optional for a voice loop.
        '--reasoning', 'off',
        '--host', '127.0.0.1',
        '--port', "$($cfg.llmPort)"
    )
    Write-Info ("GPU {0}, {1} layers offloaded" -f $cfg.gpuIndex, $cfg.llmGpuLayers)
    $pLlm = Start-Process -FilePath $binLlm -ArgumentList $llmArgs -PassThru -NoNewWindow `
        -RedirectStandardOutput (Join-Path $logDir 'llm.out.log') `
        -RedirectStandardError  (Join-Path $logDir 'llm.err.log')
    [void]$children.Add($pLlm)
    [void](Add-ProcessToJob -Job $job -Process $pLlm)

    # ------------------------------------------------------------ speech model
    Write-Step "Starting the part that speaks"

    if ($cfg.ttsOnCpu) {
        # -1 hides every GPU from this child, so the speech model stays on the
        # CPU and leaves the whole card to the language model. (An empty string
        # will not do: PowerShell deletes the variable instead of blanking it.)
        $env:CUDA_VISIBLE_DEVICES = '-1'
        Write-Info "CPU (about 5.8x realtime - fast enough, and it frees the GPU)"
    } else {
        $env:CUDA_VISIBLE_DEVICES = "$($cfg.gpuIndex)"
        Write-Info "GPU $($cfg.gpuIndex)"
    }

    $ttsArgs = @(
        '-m', $mTts,
        '--mmproj', $mTtsMm,
        # Pocket TTS produces near-silence without a reference clip, and the
        # server refuses to start rather than sound broken.
        '--tts-speaker-file', $mVoice,
        '--host', '127.0.0.1',
        '--port', "$($cfg.ttsPort)"
    )
    # Every WAV in here becomes a named voice the web UI can pick, and the page's
    # "add a voice" card writes new ones back into it. The speaker file above
    # stays as the voice named 'default', so a machine with no voices folder
    # behaves exactly as before.
    if ($voicesDir) { $ttsArgs += @('--tts-voices-dir', $voicesDir) }
    if ($cfg.ttsOnCpu) { $ttsArgs += @('-ngl', '0') }

    $pTts = Start-Process -FilePath $binTts -ArgumentList $ttsArgs -PassThru -NoNewWindow `
        -RedirectStandardOutput (Join-Path $logDir 'tts.out.log') `
        -RedirectStandardError  (Join-Path $logDir 'tts.err.log')
    [void]$children.Add($pTts)
    [void](Add-ProcessToJob -Job $job -Process $pTts)

    $env:CUDA_VISIBLE_DEVICES = $null

    # ----------------------------------------------------------------- health
    Write-Step "Waiting for both to finish loading"
    $t0 = Get-Date
    Wait-ForHttp -Url "$llmUrl/health" -TimeoutSeconds 300 -Label 'the thinking model' -Process $pLlm | Out-Null
    Write-Ok ("thinking model loaded ({0:N0}s)" -f ((Get-Date) - $t0).TotalSeconds)
    Wait-ForHttp -Url "$ttsUrl/health" -TimeoutSeconds 300 -Label 'the speaking model' -Process $pTts | Out-Null
    Write-Ok ("speaking model loaded ({0:N0}s)" -f ((Get-Date) - $t0).TotalSeconds)

    # ---------------------------------------------------------------- warm-up
    if (-not $NoWarmup) {
        Write-Step "Warming up"
        Write-Info "the very first reply is slow while the models allocate memory,"
        Write-Info "so we get that out of the way now instead of making you wait"

        $w0 = Get-Date
        try {
            $body = @{ model = 'gemma'; max_tokens = 8; messages = @(@{ role = 'user'; content = 'hi' }) } | ConvertTo-Json -Depth 5
            Invoke-RestMethod -Uri "$llmUrl/v1/chat/completions" -Method Post -Body $body `
                -ContentType 'application/json' -TimeoutSec 300 | Out-Null
            Write-Ok ("thinking model warm ({0:N1}s)" -f ((Get-Date) - $w0).TotalSeconds)
        } catch {
            Write-Warn2 "warm-up question failed: $($_.Exception.Message)"
        }

        $w1 = Get-Date
        try {
            $body = @{ input = 'Ready.'; response_format = 'wav'; max_seconds = 5 } | ConvertTo-Json
            $r = Invoke-WebRequest -Uri "$ttsUrl/v1/audio/speech" -Method Post -Body $body `
                -ContentType 'application/json' -TimeoutSec 300 -UseBasicParsing
            if ($r.RawContentStream.Length -lt 44) { throw "the speech server returned nothing usable" }
            Write-Ok ("speaking model warm ({0:N1}s)" -f ((Get-Date) - $w1).TotalSeconds)
        } catch {
            Write-Warn2 "warm-up speech failed: $($_.Exception.Message)"
            Write-Warn2 "the assistant may still work, but the first reply will be slow"
        }
    }

    # --------------------------------------------------------------- web UI
    # Optional, and deliberately quiet about failing: the PowerShell path
    # (talk.ps1) is the supported one, and the browser front end is a bonus for
    # anyone who has Python. Missing Python is a note, not an error.
    $webUiPort = if ($cfg.PSObject.Properties['webUiPort']) { $cfg.webUiPort } else { 8123 }
    $webUiUrl = "http://localhost:$webUiPort"
    $pWeb = $null
    if (-not $NoWebUi) {
        Write-Step "Starting the browser front end"
        $py = Get-Command python -ErrorAction SilentlyContinue
        if (-not $py) { $py = Get-Command py -ErrorAction SilentlyContinue }
        $webScript = Join-Path (Split-Path -Parent $PSScriptRoot) 'scripts\webui-server.py'

        if (-not $py) {
            Write-Warn2 "Python was not found, so the web UI is skipped."
            Write-Info  "install it from python.org (or 'winget install Python.Python.3.12') to get it,"
            Write-Info  "or just use .\talk.ps1 - it does not need Python."
        } elseif (-not (Test-Path $webScript)) {
            Write-Warn2 "scripts\webui-server.py is missing, so the web UI is skipped."
        } elseif (Get-NetTCPConnection -LocalPort $webUiPort -State Listen -ErrorAction SilentlyContinue) {
            Write-Warn2 "port $webUiPort is already in use, so the web UI is skipped."
        } else {
            try {
                $webArgs = @($webScript, '--port', "$webUiPort",
                             '--llm-url', $llmUrl, '--tts-url', $ttsUrl)
                $pWeb = Start-Process -FilePath $py.Source -ArgumentList $webArgs -PassThru -NoNewWindow `
                    -RedirectStandardOutput (Join-Path $logDir 'webui.out.log') `
                    -RedirectStandardError  (Join-Path $logDir 'webui.err.log')
                [void]$children.Add($pWeb)
                [void](Add-ProcessToJob -Job $job -Process $pWeb)
                Wait-ForHttp -Url "$webUiUrl/api/health" -TimeoutSeconds 20 -Label 'the web UI' -Process $pWeb | Out-Null
                Write-Ok "web UI on $webUiUrl"
                Start-Process $webUiUrl | Out-Null
            } catch {
                Write-Warn2 "the web UI did not start: $($_.Exception.Message)"
                Write-Info  "see package\logs\webui.err.log - .\talk.ps1 still works"
                $pWeb = $null
            }
        }
    }

    $total = ((Get-Date) - $t0).TotalSeconds

    # ------------------------------------------------------------------ ready
    Write-Host ""
    Write-Host "  ======================================================" -ForegroundColor Green
    Write-Host "   READY" -ForegroundColor Green
    Write-Host "  ======================================================" -ForegroundColor Green
    Write-Host ""
    Write-Host ("   Both models are loaded and warm ({0:N0} seconds)." -f $total) -ForegroundColor White
    Write-Host ""
    if ($pWeb) {
        Write-Host "   Talk to it in your browser:" -ForegroundColor White
        Write-Host "       $webUiUrl" -ForegroundColor Cyan
        Write-Host "   (it should have opened already - hold the mic button and speak)" -ForegroundColor DarkGray
        Write-Host ""
    }
    Write-Host "   Or from PowerShell: open a second window here and run:" -ForegroundColor White
    Write-Host "       .\talk.ps1" -ForegroundColor Cyan
    Write-Host ""
    Write-Host "   Or send it a recording you already have:" -ForegroundColor White
    Write-Host "       .\talk.ps1 -InputWav C:\path\to\question.wav" -ForegroundColor Cyan
    Write-Host ""
    Write-Host "   Leave THIS window open. Press Ctrl+C here when you are done." -ForegroundColor DarkGray
    Write-Host "   Logs, if something goes wrong: package\logs\" -ForegroundColor DarkGray
    Write-Host ""

    # Take Ctrl+C ourselves so we can shut the two servers down properly rather
    # than leaving them running in the background. Not every host has a real
    # console (scheduled tasks, redirected output), so fall back to plain
    # waiting when the keyboard is not ours to read.
    $interactive = $false
    try { [Console]::TreatControlCAsInput = $true; $null = [Console]::KeyAvailable; $interactive = $true }
    catch { Write-Info "no interactive console - waiting until the servers stop or this window closes" }

    while ($true) {
        if ($pLlm.HasExited) { Write-Fail "the thinking model stopped unexpectedly - see package\logs\llm.err.log"; break }
        if ($pTts.HasExited) { Write-Fail "the speaking model stopped unexpectedly - see package\logs\tts.err.log"; break }
        if ($interactive -and [Console]::KeyAvailable) {
            $k = [Console]::ReadKey($true)
            if (($k.Modifiers -band [ConsoleModifiers]::Control) -and $k.Key -eq 'C') {
                Write-Host ""
                Write-Host "  Shutting down..." -ForegroundColor Yellow
                break
            }
        }
        Start-Sleep -Milliseconds 250
    }
}
finally {
    try { [Console]::TreatControlCAsInput = $false } catch { }
    $env:CUDA_VISIBLE_DEVICES = $null
    Stop-Children
    Write-Host "  Stopped. Both servers are closed." -ForegroundColor Gray
    Write-Host ""
}
