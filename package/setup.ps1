<#
.SYNOPSIS
    One-time setup for the local voice assistant. Finds your GPU, picks weights
    that fit it, fetches everything, and writes the answers into
    config.local.json (your own copy; config.json is the shipped template).

.DESCRIPTION
    Safe to run more than once. Anything already on disk is left alone.

.PARAMETER DryRun
    Report what would be downloaded or copied, and change nothing.

.PARAMETER Quant
    Override the automatic quant choice, e.g. -Quant Q8_0 or -Quant UD-Q4_K_XL.

.PARAMETER GpuIndex
    Which NVIDIA card to plan around. Default 0.

.PARAMETER Force
    Re-resolve every path even if your config already has one.

.EXAMPLE
    .\setup.ps1
.EXAMPLE
    .\setup.ps1 -DryRun
#>
[CmdletBinding()]
param(
    [switch]$DryRun,
    [string]$Quant,
    [int]$GpuIndex = -1,
    [switch]$Force
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')

$LLM_REPO = 'unsloth/gemma-4-E4B-it-GGUF'
$LLM_MMPROJ = 'mmproj-BF16.gguf'
$VOICE_REPO = 'kyutai/tts-voices'
$VOICE_FILE = 'unmute-prod-website/default_voice.wav'

# Pocket TTS GGUFs, converted from kyutai/pocket-tts (CC-BY-4.0).
$TTS_REPO = 'EryriLabs/pocket-tts-en-GGUF'
$TTS_FILES = @('pocket-tts-en.gguf', 'mmproj-pocket-tts-en.gguf')

Write-Host ""
Write-Host "  Local Voice Assistant - setup" -ForegroundColor White
Write-Host "  everything runs on this machine; nothing is sent anywhere" -ForegroundColor DarkGray
if ($DryRun) { Write-Host "  DRY RUN - nothing will be downloaded or written" -ForegroundColor Yellow }

$cfg = Get-Config
if ($GpuIndex -ge 0) { $cfg.gpuIndex = $GpuIndex }

# ---------------------------------------------------------------- GPU + quant
Write-Step "Looking at your graphics card"

$names = Get-GpuNames
$freeMiB = Get-GpuFreeMiB -Index $cfg.gpuIndex
$useCpu = $false

if ($null -eq $freeMiB) {
    Write-Warn2 "No usable NVIDIA GPU found (nvidia-smi missing or GPU $($cfg.gpuIndex) not present)."
    Write-Warn2 "Falling back to CPU. It will work, but replies will take tens of seconds."
    $useCpu = $true
    $chosen = 'UD-Q4_K_XL'
} else {
    for ($i = 0; $i -lt $names.Count; $i++) {
        $f = Get-GpuFreeMiB -Index $i
        $mark = if ($i -eq $cfg.gpuIndex) { '  <- will be used' } else { '' }
        Write-Info ("GPU {0}: {1} - {2:N1} GB free{3}" -f $i, $names[$i], ($f / 1024), $mark)
    }
    $freeGB = $freeMiB / 1024
    if ($freeGB -ge 10) {
        $chosen = 'Q8_0'
        Write-Ok ("{0:N1} GB free: using the full-quality Q8_0 weights." -f $freeGB)
    } elseif ($freeGB -ge 6) {
        $chosen = 'UD-Q4_K_XL'
        Write-Ok ("{0:N1} GB free: using the smaller UD-Q4_K_XL weights, which still sound good." -f $freeGB)
    } else {
        $chosen = 'UD-Q4_K_XL'
        $useCpu = $true
        Write-Warn2 ("Only {0:N1} GB free on GPU {1}. That is not enough for the language model." -f $freeGB, $cfg.gpuIndex)
        Write-Warn2 "Falling back to CPU with the small UD-Q4_K_XL weights. Expect slow replies."
        Write-Warn2 "If another program is using the card, close it and run setup again."
    }
}

if ($Quant) { $chosen = $Quant; Write-Info "Quant overridden on the command line: $chosen" }
elseif ($cfg.quant -ne 'auto' -and -not $Force) { $chosen = $cfg.quant; Write-Info "Quant pinned in your config: $chosen" }

$cfg.quant = $chosen
$cfg.llmGpuLayers = if ($useCpu) { 0 } else { 99 }
$LLM_FILE = "gemma-4-E4B-it-$chosen.gguf"

# ------------------------------------------------------------------- binaries
Write-Step "Looking for the two server programs"

function Find-Binary {
    param([string]$Name, [string]$Current)
    if ($Current -and (Test-Path (Resolve-ConfigPath $Current))) { return (Resolve-ConfigPath $Current) }
    $roots = @(
        (Join-Path $script:RepoRoot 'build\bin\Release'),
        (Join-Path $script:RepoRoot 'build\bin'),
        (Join-Path $script:RepoRoot 'bin'),
        (Join-Path $PSScriptRoot 'bin')
    )
    foreach ($r in $roots) {
        $p = Join-Path $r $Name
        if (Test-Path $p) { return (Resolve-Path $p).Path }
    }
    $cmd = Get-Command $Name -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    return $null
}

$srv = Find-Binary -Name 'llama-server.exe'      -Current $cfg.bin.llamaServer
$tts = Find-Binary -Name 'llama-tts-server.exe'  -Current $cfg.bin.llamaTtsServer

if ($srv) { $cfg.bin.llamaServer = $srv; Write-Ok "llama-server.exe   $srv" }
else      { Write-Fail "llama-server.exe not found." }
if ($tts) { $cfg.bin.llamaTtsServer = $tts; Write-Ok "llama-tts-server.exe   $tts" }
else      { Write-Fail "llama-tts-server.exe not found." }

if (-not $srv -or -not $tts) {
    Write-Host ""
    Write-Warn2 "You need to build llama.cpp once before the assistant can run."
    Write-Warn2 "See the 'Build it yourself' section of the README, then either copy the two"
    Write-Warn2 (".exe files (and their .dll files) into  {0}\bin," -f $PSScriptRoot)
    Write-Warn2 "or create package\config.local.json with the full paths under 'bin'."
}

# ------------------------------------------------------------------ downloads
Write-Step "Sorting out the model files"

$modelsDir = if ($cfg.modelsDir) { Resolve-ConfigPath $cfg.modelsDir } else { Join-Path $script:RepoRoot 'models' }
if (-not (Test-Path $modelsDir) -and -not $DryRun) { New-Item -ItemType Directory -Path $modelsDir -Force | Out-Null }
$cfg.modelsDir = $modelsDir
Write-Info "Model folder: $modelsDir"
$free = Get-FreeSpaceBytes $modelsDir
if ($null -ne $free) { Write-Info ("Free space there: {0}" -f (Format-Size $free)) }

$hfHome = if ($env:HF_HOME) { $env:HF_HOME } else { Join-Path $env:USERPROFILE '.cache\huggingface' }
$hfHub = Join-Path $hfHome 'hub'
$hfCli = Get-Command hf -ErrorAction SilentlyContinue
if (-not $hfCli) { $hfCli = Get-Command huggingface-cli -ErrorAction SilentlyContinue }

# Look for a file that a previous `hf download` already put in the shared cache.
# Reusing it saves re-downloading several gigabytes.
function Find-InHfCache {
    param([string]$Repo, [string]$File)
    if (-not (Test-Path $hfHub)) { return $null }
    $dir = Join-Path $hfHub ('models--' + ($Repo -replace '/', '--'))
    if (-not (Test-Path $dir)) { return $null }
    $snap = Join-Path $dir 'snapshots'
    if (-not (Test-Path $snap)) { return $null }
    $hit = Get-ChildItem -Path $snap -Recurse -Filter ([System.IO.Path]::GetFileName($File)) -File -ErrorAction SilentlyContinue |
           Sort-Object Length -Descending | Select-Object -First 1
    if ($hit -and $hit.Length -gt 0) { return $hit.FullName }
    return $null
}

function Get-HubFile {
    param([string]$Repo, [string]$File, [string]$DestDir)

    $leaf = [System.IO.Path]::GetFileName($File)
    $dest = Join-Path $DestDir $leaf

    if (Test-Path $dest) {
        Write-Ok ("{0} - already here ({1})" -f $leaf, (Format-Size (Get-Item $dest).Length))
        return $dest
    }

    $cached = Find-InHfCache -Repo $Repo -File $File
    if ($cached) {
        Write-Ok ("{0} - found in your Hugging Face cache, reusing it in place" -f $leaf)
        Write-Info $cached
        return $cached
    }

    if ($DryRun) {
        Write-Info ("would download {0} from {1}" -f $leaf, $Repo)
        return $dest
    }

    Write-Info ("downloading {0} from {1} ..." -f $leaf, $Repo)
    if ($hfCli) {
        & $hfCli.Source download $Repo $File --local-dir $DestDir
        if ($LASTEXITCODE -ne 0) { throw "hf download failed for $Repo/$File" }
        # `hf download` keeps the repo's subfolders; flatten so config stays simple.
        $nested = Join-Path $DestDir $File
        if ((Test-Path $nested) -and ($nested -ne $dest)) { Move-Item -Path $nested -Destination $dest -Force }
    } else {
        $url = "https://huggingface.co/$Repo/resolve/main/$File`?download=true"
        Write-Info "no 'hf' command found, using a plain web download (slower, no resume)"
        $old = $ProgressPreference
        try {
            $ProgressPreference = 'Continue'
            Invoke-WebRequest -Uri $url -OutFile $dest -UseBasicParsing
        } finally { $ProgressPreference = $old }
    }
    if (-not (Test-Path $dest)) { throw "download did not produce $dest" }
    Write-Ok ("{0} - {1}" -f $leaf, (Format-Size (Get-Item $dest).Length))
    return $dest
}

# --- language model
if ($Force -or -not $cfg.models.llm -or -not (Test-Path (Resolve-ConfigPath $cfg.models.llm))) {
    $cfg.models.llm = Get-HubFile -Repo $LLM_REPO -File $LLM_FILE -DestDir $modelsDir
} else { Write-Ok "$LLM_FILE - already configured" }

if ($Force -or -not $cfg.models.llmMmproj -or -not (Test-Path (Resolve-ConfigPath $cfg.models.llmMmproj))) {
    $cfg.models.llmMmproj = Get-HubFile -Repo $LLM_REPO -File $LLM_MMPROJ -DestDir $modelsDir
} else { Write-Ok "$LLM_MMPROJ - already configured" }

# --- speech model (local copy until the GGUFs are published)
$ttsSrc = $cfg.pocketTtsLocalSource
foreach ($f in $TTS_FILES) {
    $key = if ($f -like 'mmproj*') { 'ttsMmproj' } else { 'tts' }
    $have = $cfg.models.$key
    if (-not $Force -and $have -and (Test-Path (Resolve-ConfigPath $have))) {
        Write-Ok "$f - already configured"
        continue
    }
    $dest = Join-Path $modelsDir $f
    if (Test-Path $dest) {
        Write-Ok ("{0} - already here ({1})" -f $f, (Format-Size (Get-Item $dest).Length))
        $cfg.models.$key = $dest
        continue
    }
    if ($TTS_REPO) {
        $cfg.models.$key = Get-HubFile -Repo $TTS_REPO -File $f -DestDir $modelsDir
        continue
    }
    $src = Join-Path $ttsSrc $f
    if (Test-Path $src) {
        if ($DryRun) {
            Write-Info ("would copy {0} from {1}" -f $f, $ttsSrc)
            $cfg.models.$key = $src
        } else {
            Write-Info ("copying {0} from {1} ..." -f $f, $ttsSrc)
            Copy-Item -Path $src -Destination $dest -Force
            $cfg.models.$key = $dest
            Write-Ok ("{0} - {1}" -f $f, (Format-Size (Get-Item $dest).Length))
        }
    } else {
        Write-Fail "$f is missing."
        Write-Warn2 "The Pocket TTS GGUFs are not published on Hugging Face yet, so setup"
        Write-Warn2 "cannot fetch them. Convert them from kyutai/pocket-tts using llama.cpp's"
        Write-Warn2 "tools/tts/README.md, put the two .gguf files in:"
        Write-Warn2 "    $modelsDir"
        Write-Warn2 "and run setup again. A published download will replace this step."
    }
}

# --- reference voice
if ($Force -or -not $cfg.models.voice -or -not (Test-Path (Resolve-ConfigPath $cfg.models.voice))) {
    $voiceDest = Join-Path $modelsDir 'default_voice.wav'
    $localVoice = Join-Path $ttsSrc ('voices\' + ($VOICE_FILE -replace '/', '\'))
    if (Test-Path $voiceDest) {
        Write-Ok "default_voice.wav - already here"
        $cfg.models.voice = $voiceDest
    } elseif (Test-Path $localVoice) {
        if ($DryRun) { Write-Info "would copy default_voice.wav from $ttsSrc"; $cfg.models.voice = $localVoice }
        else {
            Copy-Item -Path $localVoice -Destination $voiceDest -Force
            $cfg.models.voice = $voiceDest
            Write-Ok "default_voice.wav - copied from your local voices folder"
        }
    } else {
        $cfg.models.voice = Get-HubFile -Repo $VOICE_REPO -File $VOICE_FILE -DestDir $modelsDir
    }
} else { Write-Ok "default_voice.wav - already configured" }

# --- voice library
# A folder of reference WAVs, one voice per file, named after the file. The
# speech server offers each as a named voice and the web UI shows them as cards.
# Everything here is keyed on the destination name, so running setup again is a
# no-op rather than four more downloads.
Write-Step "Filling the voice library"

$voicesDir = Join-Path $modelsDir 'voices'
if (-not (Test-Path $voicesDir)) { New-Item -ItemType Directory -Path $voicesDir -Force | Out-Null }

function Get-PresetVoice {
    param([string]$Repo, [string]$File, [string]$DestDir, [string]$Name)

    $dest = Join-Path $DestDir "$Name.wav"
    if (Test-Path $dest) {
        Write-Ok ("{0} - already here" -f "$Name.wav")
        return $dest
    }
    if ($DryRun) {
        Write-Info ("would download {0} as {1}.wav" -f [IO.Path]::GetFileName($File), $Name)
        return $dest
    }

    # Downloaded into a scratch folder rather than straight into the library:
    # `hf download` leaves a .cache directory and the repo's own subfolders
    # behind, and the library is a folder a person opens - one WAV per voice,
    # nothing else. Hugging Face also names these after the recording session,
    # so the wanted name is applied on the way in.
    $tmp = Join-Path $DestDir ('.download-' + $Name)
    try {
        if (Test-Path $tmp) { Remove-Item $tmp -Recurse -Force }
        New-Item -ItemType Directory -Path $tmp -Force | Out-Null

        # `hf` writes its progress to stderr, which PowerShell turns into an
        # error record; under `$ErrorActionPreference = 'Stop'` that would abort
        # a download that is in fact going fine. Judge it by the file instead.
        $prev = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try { [void](Get-HubFile -Repo $Repo -File $File -DestDir $tmp) }
        catch { Write-Info $_.Exception.Message }
        finally { $ErrorActionPreference = $prev }

        # Called for its side effect only: `hf` may flatten the file or keep the
        # repo's folder layout, so take the WAV from wherever it actually landed.
        $src = (Get-ChildItem -Path $tmp -Filter '*.wav' -File -Recurse |
                Sort-Object Length -Descending | Select-Object -First 1).FullName
        if (-not $src -or -not (Test-Path $src)) {
            Write-Warn2 ("could not fetch the '{0}' voice" -f $Name)
            return $null
        }
        Move-Item -Path $src -Destination $dest -Force
    } finally {
        if (Test-Path $tmp) { Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue }
    }

    Write-Ok ("{0} - {1}" -f "$Name.wav", (Format-Size (Get-Item $dest).Length))
    return $dest
}

# The default voice is the one the server already uses, so it goes in under the
# name 'default' and stays the one selected until someone picks another. The
# three expresso clips are two different speakers in three different deliveries,
# which is enough for the difference to be obvious the first time you try them.
$defaultInLibrary = Join-Path $voicesDir 'default.wav'
if (-not (Test-Path $defaultInLibrary)) {
    $src = Resolve-ConfigPath $cfg.models.voice
    if ($src -and (Test-Path $src)) {
        if (-not $DryRun) { Copy-Item -Path $src -Destination $defaultInLibrary -Force }
        Write-Ok "default.wav - copied from your reference voice"
    }
} else { Write-Ok "default.wav - already here" }

$presets = @(
    @{ Name = 'calm';      File = 'expresso/ex03-ex01_calm_001_channel1_1143s.wav' },
    @{ Name = 'happy';     File = 'expresso/ex03-ex01_happy_001_channel1_334s.wav' },
    @{ Name = 'narration'; File = 'expresso/ex04-ex01_narration_001_channel1_605s.wav' }
)
foreach ($preset in $presets) {
    try {
        [void](Get-PresetVoice -Repo $VOICE_REPO -File $preset.File -DestDir $voicesDir -Name $preset.Name)
    } catch {
        Write-Warn2 ("could not fetch the '{0}' voice: {1}" -f $preset.Name, $_.Exception.Message)
        Write-Warn2 "The assistant still works; the library will just have one voice fewer."
    }
}
$cfg.models.voicesDir = $voicesDir

# ---------------------------------------------------------------------- save
Write-Step "Saving your settings"
if ($DryRun) {
    Write-Info "dry run: config.local.json left untouched"
} else {
    Save-Config $cfg
    Write-Ok "written to $script:LocalPath"
    Write-Info "(config.json itself is left alone, so updating the repo will not undo this)"
}

# ------------------------------------------------------------------- summary
$missing = @()
foreach ($k in 'llm','llmMmproj','tts','ttsMmproj','voice') {
    $v = $cfg.models.$k
    if (-not $v -or -not (Test-Path (Resolve-ConfigPath $v))) { $missing += $k }
}
if (-not $cfg.bin.llamaServer -or -not $cfg.bin.llamaTtsServer) { $missing += 'the server programs' }

Write-Host ""
if ($missing.Count -eq 0) {
    Write-Host "  Setup finished. Everything is in place." -ForegroundColor Green
    Write-Host ""
    Write-Host "  Next: double-click  'Start Voice Assistant.bat'" -ForegroundColor White
    Write-Host "  The first start takes about a minute while the models warm up." -ForegroundColor DarkGray
} elseif ($DryRun) {
    Write-Host "  Dry run finished. Run setup.ps1 without -DryRun to fetch what is missing." -ForegroundColor Yellow
} else {
    Write-Host "  Setup is not finished. Still missing: $($missing -join ', ')" -ForegroundColor Yellow
    Write-Host "  Scroll up for what to do about each one." -ForegroundColor DarkGray
}
Write-Host ""
