# Shared helpers for setup.ps1, start-voice-assistant.ps1 and talk.ps1.
# Dot-sourced, not run directly.

$script:RepoRoot   = Split-Path -Parent $PSScriptRoot
# config.json is the template that ships with the repository and is never
# written to. Your machine's answers go in config.local.json, which is ignored
# by git, so pulling an update never clobbers your paths.
$script:ConfigPath = Join-Path $PSScriptRoot 'config.json'
$script:LocalPath  = Join-Path $PSScriptRoot 'config.local.json'

function Write-Step  { param($m) Write-Host ""; Write-Host "==> $m" -ForegroundColor Cyan }
function Write-Ok    { param($m) Write-Host "    [ok] $m" -ForegroundColor Green }
function Write-Info  { param($m) Write-Host "    $m" -ForegroundColor Gray }
function Write-Warn2 { param($m) Write-Host "    [!] $m" -ForegroundColor Yellow }
function Write-Fail  { param($m) Write-Host "    [x] $m" -ForegroundColor Red }

function Get-Config {
    if (-not (Test-Path $script:ConfigPath)) {
        throw "config.json is missing from $PSScriptRoot. Re-clone the repository."
    }
    $cfg = Get-Content -Raw -Path $script:ConfigPath | ConvertFrom-Json
    if (Test-Path $script:LocalPath) {
        $local = Get-Content -Raw -Path $script:LocalPath | ConvertFrom-Json
        Merge-Config -Base $cfg -Override $local
    }
    return $cfg
}

# Copy every value present in $Override onto $Base, one level of nesting deep,
# which is as deep as this config goes.
function Merge-Config {
    param($Base, $Override)
    foreach ($p in $Override.PSObject.Properties) {
        if ($null -eq $p.Value) { continue }
        $existing = $Base.PSObject.Properties[$p.Name]
        if ($existing -and $existing.Value -is [PSCustomObject] -and $p.Value -is [PSCustomObject]) {
            Merge-Config -Base $existing.Value -Override $p.Value
        } elseif ($existing) {
            $existing.Value = $p.Value
        } else {
            Add-Member -InputObject $Base -NotePropertyName $p.Name -NotePropertyValue $p.Value -Force
        }
    }
}

function Save-Config {
    param($Config)
    $Config | ConvertTo-Json -Depth 6 | Out-File -FilePath $script:LocalPath -Encoding utf8
}

# Turns a possibly-relative config path into an absolute one, rooted at the repo.
function Resolve-ConfigPath {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return '' }
    if ([System.IO.Path]::IsPathRooted($Path)) { return $Path }
    return [System.IO.Path]::GetFullPath((Join-Path $script:RepoRoot $Path))
}

# Free VRAM in MiB on the given GPU index, or $null when there is no usable
# NVIDIA GPU. A machine with no driver, no card, or a card we cannot query all
# land in the same place: fall back to CPU.
function Get-GpuFreeMiB {
    param([int]$Index = 0)
    $smi = Get-Command nvidia-smi -ErrorAction SilentlyContinue
    if (-not $smi) { return $null }
    try {
        $out = & nvidia-smi --query-gpu=memory.free --format=csv,noheader,nounits 2>$null
    } catch { return $null }
    if (-not $out) { return $null }
    $lines = @($out | Where-Object { $_ -match '^\s*\d+\s*$' })
    if ($lines.Count -eq 0) { return $null }
    if ($Index -ge $lines.Count) { return $null }
    return [int]($lines[$Index].Trim())
}

function Get-GpuNames {
    $smi = Get-Command nvidia-smi -ErrorAction SilentlyContinue
    if (-not $smi) { return @() }
    try { return @(& nvidia-smi --query-gpu=name --format=csv,noheader 2>$null) } catch { return @() }
}

# Poll an HTTP endpoint until it answers or we run out of patience.
function Wait-ForHttp {
    param(
        [string]$Url,
        [int]$TimeoutSeconds = 300,
        [string]$Label = 'server',
        [System.Diagnostics.Process]$Process = $null
    )
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    $spin = '|/-\'
    $i = 0
    while ((Get-Date) -lt $deadline) {
        if ($Process -and $Process.HasExited) {
            Write-Host ""
            throw "$Label exited before it became ready (exit code $($Process.ExitCode)). Check the window it opened for the error."
        }
        try {
            $r = Invoke-WebRequest -Uri $Url -UseBasicParsing -TimeoutSec 3 -ErrorAction Stop
            if ($r.StatusCode -eq 200) { Write-Host "`r    " -NoNewline; Write-Host "`r" -NoNewline; return $true }
        } catch {
            # not up yet
        }
        Write-Host ("`r    waiting for {0} {1}" -f $Label, $spin[$i % 4]) -NoNewline
        $i++
        Start-Sleep -Milliseconds 700
    }
    Write-Host ""
    throw "$Label did not become ready within $TimeoutSeconds seconds."
}

# Windows job object with "kill on close": every process we add to it dies when
# this script's process does. Ctrl+C is handled separately and cleanly, but this
# is what saves us when someone closes the window with the X, or the script is
# killed outright - without it the two servers keep running, holding their
# ports and several gigabytes of VRAM, with no window left to stop them.
function New-KillOnCloseJob {
    if (-not ('Win32JobApi' -as [type])) {
        Add-Type -Namespace '' -Name 'Win32JobApi' -MemberDefinition @'
[DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
public static extern IntPtr CreateJobObject(IntPtr a, string lpName);
[DllImport("kernel32.dll", SetLastError=true)]
public static extern bool SetInformationJobObject(IntPtr hJob, int infoClass, IntPtr lpInfo, uint cbInfo);
[DllImport("kernel32.dll", SetLastError=true)]
public static extern bool AssignProcessToJobObject(IntPtr hJob, IntPtr hProcess);
'@
    }
    $job = [Win32JobApi]::CreateJobObject([IntPtr]::Zero, $null)
    if ($job -eq [IntPtr]::Zero) { return [IntPtr]::Zero }

    # JOBOBJECT_EXTENDED_LIMIT_INFORMATION. We only need to set LimitFlags to
    # JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE (0x2000), which sits at offset 16 on
    # x64 (after the 8-byte PerProcessUserTimeLimit and PerJobUserTimeLimit).
    $size = if ([IntPtr]::Size -eq 8) { 144 } else { 112 }
    $buf = [Runtime.InteropServices.Marshal]::AllocHGlobal($size)
    try {
        for ($i = 0; $i -lt $size; $i++) { [Runtime.InteropServices.Marshal]::WriteByte($buf, $i, 0) }
        [Runtime.InteropServices.Marshal]::WriteInt32($buf, 16, 0x2000)
        if (-not [Win32JobApi]::SetInformationJobObject($job, 9, $buf, $size)) { return [IntPtr]::Zero }
    } finally {
        [Runtime.InteropServices.Marshal]::FreeHGlobal($buf)
    }
    return $job
}

function Add-ProcessToJob {
    param([IntPtr]$Job, [System.Diagnostics.Process]$Process)
    if ($Job -eq [IntPtr]::Zero) { return $false }
    try { return [Win32JobApi]::AssignProcessToJobObject($Job, $Process.Handle) } catch { return $false }
}

function Format-Size {
    param([long]$Bytes)
    if ($Bytes -ge 1GB) { return ('{0:N1} GB' -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ('{0:N0} MB' -f ($Bytes / 1MB)) }
    return ('{0:N0} bytes' -f $Bytes)
}

function Get-FreeSpaceBytes {
    param([string]$Path)
    $root = [System.IO.Path]::GetPathRoot([System.IO.Path]::GetFullPath($Path))
    $drive = Get-PSDrive -PSProvider FileSystem | Where-Object { $_.Root -eq $root }
    if (-not $drive) { return $null }
    return [long]$drive.Free
}
