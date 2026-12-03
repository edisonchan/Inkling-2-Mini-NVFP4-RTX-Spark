# Replace the live engine (dist\) with the build produced under dist-new\ (a later, verified build of the same
# recipe). Run .\stop.ps1 first: this script refuses while the server is alive, because a running exe is a loaded
# image and cannot be swapped underneath it. Nothing is started by this script; it only swaps the files that
# .\start.ps1 launches.
#
# Usage:
#   .\stop.ps1             # stop the running server
#   .\scripts\replace.ps1  # back up the old exe and swap dist\ for dist-new\
#   .\start.ps1            # start the new build (Load: ~8-10 s for this model)
#
# The build-stamp and the prepared marker are recomputed after the copy, so start.ps1 sees them as current and does
# not rebuild. The old exe is kept as a .bak next to it: roll back with a copy back, not by re-running this.
param(
    [string]$BuildDir = 'dist-new'
)

$ErrorActionPreference = 'Stop'
Set-Location -LiteralPath (Split-Path -Parent $PSScriptRoot)
. (Join-Path $PSScriptRoot 'config.ps1')
# A stale MODEL_DIR (or any setting) left in the caller's shell would win over .env: config.ps1's Setting()
# reads the environment first. Clear ours and re-read, so the marker we write describes the real .env values.
Clear-TfEnvironment
. (Join-Path $PSScriptRoot 'config.ps1')

$NEW_ROOT = Join-Path $PROJECT_DIR $BuildDir
$NEW_EXE = Join-Path $NEW_ROOT 'native\bin\tensorfold-native.exe'

function Die([string]$Message) {
    [Console]::Error.WriteLine("[replace] ERROR: $Message")
    exit 1
}

# The server must be stopped: the PID file is the record, the port is the backstop for a crashed server whose file
# is left behind.
$pidFile = Join-Path $STATE_DIR 'server.pid'
$runningPid = $null
if (Test-Path -LiteralPath $pidFile) {
    $text = (Get-Content -LiteralPath $pidFile -Raw).Trim()
    if ($text) {
        $proc = Get-Process -Id ([int]$text) -ErrorAction SilentlyContinue
        if ($proc -and $proc.ProcessName -eq [System.IO.Path]::GetFileNameWithoutExtension($SERVER_EXE)) {
            $runningPid = $proc.Id
        }
    }
}
$listener = $null
try { $listener = Get-NetTCPConnection -State Listen -LocalPort $PORT -ErrorAction Stop | Select-Object -First 1 } catch { $listener = $null }
if ($runningPid -or $listener) {
    $who = if ($runningPid) { "pid $runningPid" } else { "port $PORT is still occupied" }
    Die "the server is still running ($who): stop it with .\stop.ps1, then run this script again"
}

# The built tree must be there and usable, and there must be an existing install to replace.
if (-not (Test-Path -LiteralPath $NEW_EXE)) {
    Die "the build directory $NEW_ROOT holds no native\bin\tensorfold-native.exe: build first (--prefix dist-new, or pass -BuildDir)"
}
$newExe = Get-Item -LiteralPath $NEW_EXE
if ($newExe.Length -lt 1048576) { Die "$NEW_EXE is only $($newExe.Length) bytes: not a usable build" }
if (-not (Test-Path -LiteralPath $SERVER_EXE)) { Die "no server to replace at $SERVER_EXE (is dist\ in place?)" }
$oldStamp = if (Test-Path -LiteralPath $BUILD_STAMP) { (Get-Content -LiteralPath $BUILD_STAMP -Raw).Trim() } else { 'missing' }

# Back up the old exe and stamp before anything is overwritten (never overwrite a backup).
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$bak = "$SERVER_EXE.bak-$stamp"
Copy-Item -LiteralPath $SERVER_EXE -Destination $bak
$bakStamp = $null
if (Test-Path -LiteralPath $BUILD_STAMP) {
    $bakStamp = "$BUILD_STAMP.bak-$stamp"
    Copy-Item -LiteralPath $BUILD_STAMP -Destination $bakStamp
}
Write-Host "[replace] backed up the old exe to $bak"

# The new exe over the old.
Copy-Item -LiteralPath $NEW_EXE -Destination $SERVER_EXE -Force

# The fatbins, so dist\ stays a consistent install. The exe embeds them and never reads them at runtime, so this is
# for the install's own coherence; a missing or empty fatbins folder is a warning, not a failure.
$fatbinSrc = Join-Path $NEW_ROOT 'fatbin'
$newFatbins = if (Test-Path -LiteralPath $fatbinSrc) { @(Get-ChildItem -LiteralPath $fatbinSrc -Filter '*.fatbin' -File) } else { @() }
if ($newFatbins.Count -gt 0) {
    $fatbinDst = Join-Path $TF_PREFIX 'fatbin'
    New-Item -ItemType Directory -Force -Path $fatbinDst | Out-Null
    foreach ($f in $newFatbins) { Copy-Item -LiteralPath $f.FullName -Destination $fatbinDst -Force }
    $have = (Get-ChildItem -LiteralPath $fatbinDst -Filter '*.fatbin' -File).Count
    if ($have -ne $newFatbins.Count) { Die "fatbin copy incomplete: $have of $($newFatbins.Count) in dist\fatbin" }
    Write-Host "[replace] copied $($newFatbins.Count) fatbins into dist\fatbin"
} else {
    Write-Host "[replace] no fatbins under ${fatbinSrc}: dist\fatbin left as it was (the exe embeds them)"
}

# The stamp and the marker describe the new dist\, not what was there.
$newBuildHash = Get-BuildHash
[System.IO.File]::WriteAllText($BUILD_STAMP, $newBuildHash, (New-Object System.Text.UTF8Encoding($false)))
[System.IO.File]::WriteAllText($PREPARED_MARKER, (Get-PreparedState), (New-Object System.Text.UTF8Encoding($false)))

Write-Host ""
Write-Host "[replace] dist is replaced: $SERVER_EXE ($($newExe.Length) bytes)"
Write-Host "[replace] build-stamp: $oldStamp -> $newBuildHash"
Write-Host "[replace] old exe backup: $bak"
if ($bakStamp) { Write-Host "[replace] old stamp backup: $bakStamp" }
Write-Host ""
Write-Host "[replace] Nothing is running. To start the new build:  .\start.ps1"
Write-Host "[replace] To roll back: copy $bak back over $SERVER_EXE and restore the stamp"
