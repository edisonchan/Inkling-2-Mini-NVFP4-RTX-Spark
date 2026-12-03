# The one entry point for this Spark's Inkling-2-Mini deployment. start/stop/restart keep the server; the rest is
# split into two independent tracks that never call each other:
#
#   TensorFold track  Deps (TensorFold) -> Download (TensorFold) -> Build (TensorFold)
#       Zig 0.17, CUDA nvcc, MSVC ARM64: checked, downloaded (installer zips), then the engine compiled
#       (checkout + patches + zig build + tfgrammar.dll). Never touches the vision sources or DLLs.
#
#   Vision track      Deps (Vision) -> Download (Vision) -> Build (Vision)
#       libjpeg-turbo 3.1.4.1 and libwebp 1.6.0 have no Windows ARM64 binaries (upstream ships source only; the
#       official zips are x64, which an ARM64 process cannot load), so their two DLLs must be built from source.
#       Download fetches the source tarballs, Build compiles them with zig cc into dist\native\lib.
#       The engine loads the two DLLs at the first JPEG/WebP request (patch 0050), so the track is independent of
#       the engine build; PNG needs nothing (built into the engine).
#
# Model downloads are one action for both models (upstream checkpoint + DFlash2 draft): it detects what each folder
# already holds against the hub, fetches only what is missing, and resumes partial transfers. No action downloads or
# builds another track. Read-only actions never ask; every action that writes or spawns asks y/N first unless
# -Force is given (scripts can pass -Force). Unexpected errors never leave a stack dump or end the menu loop:
# each script traps them into one ERROR line plus what to do next.
#
# Usage: .\menu.ps1                              # interactive menu
#        .\menu.ps1 -Action start                # start|stop|restart|status|setup|
#        .\menu.ps1 -Action build-vision -Force  # download-tf|download-vision|download-model|
#                                                # deps-tf|deps-vision|build-tf|build-vision
param(
    [Parameter(Position = 0)][string]$Action = '',
    [switch]$Rebuild,
    [switch]$Force
)

$ErrorActionPreference = 'Stop'
# One unexpected error must not bury the menu under a stack dump (or end an SSH session mid-recipe): any error
# that no handler took comes here as one line, with where it happened and what to do next.
trap {
    Write-Host ''
    Write-Host "  $Y menu failed: $_$R"
    Write-Host "  $D $($_.InvocationInfo.PositionMessage)$R"
    Write-Host "  $D the server was not touched by this action; re-run the choice, or check $LOG_DIR if it repeats$R"
    exit 1
}
Set-Location -LiteralPath $PSScriptRoot
. (Join-Path $PSScriptRoot 'scripts\config.ps1')
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }

$CURL = Join-Path $env:SystemRoot 'System32\curl.exe'
if (-not (Test-Path -LiteralPath $CURL)) { $CURL = 'curl.exe' }
$M = "$([char]27)[1;35m"; $B = "$([char]27)[1m"; $D = "$([char]27)[2m"; $G = "$([char]27)[1;32m"
$Y = "$([char]27)[1;33m"; $R = "$([char]27)[0m"
if ([Console]::IsOutputRedirected) { $M = ''; $B = ''; $D = ''; $G = ''; $Y = ''; $R = '' }

$LIBJPEG_TURBO_VERSION = Setting 'LIBJPEG_TURBO_VERSION' '3.1.4.1'
$LIBWEBP_VERSION = Setting 'LIBWEBP_VERSION' '1.6.0'
# The four download URLs are settings like the rest of the recipe (.env or the environment), so a mirror can be set
# per machine; the defaults are the vendors' release files.
$ZIG_URL = Setting 'ZIG_URL' "https://ziglang.org/download/$ZIG_VERSION/zig-aarch64-windows-$ZIG_VERSION.zip"
$VS_BUILD_TOOLS_URL = Setting 'VS_BUILD_TOOLS_URL' 'https://aka.ms/vs/17/release/vs_BuildTools.exe'
$CUDA_URL = Setting 'CUDA_URL' 'https://developer.nvidia.com/cuda-downloads'
$WEBP_URL = Setting 'VISION_WEBP_URL' "https://storage.googleapis.com/downloads.webmproject.org/releases/webp/libwebp-$LIBWEBP_VERSION.tar.gz"
$TURBOJPEG_URL = Setting 'VISION_TURBOJPEG_URL' "https://github.com/libjpeg-turbo/libjpeg-turbo/releases/download/$LIBJPEG_TURBO_VERSION/libjpeg-turbo-$LIBJPEG_TURBO_VERSION.tar.gz"

# ---------------------------------------------------------------- state

function Get-RunningPid {
    if (-not (Test-Path -LiteralPath $PID_FILE)) { return 0 }
    $text = ''
    try { $text = (Get-Content -LiteralPath $PID_FILE -Raw).Trim() } catch { return 0 }
    if ($text -notmatch '^[0-9]+$') { return 0 }
    $proc = Get-Process -Id ([int]$text) -ErrorAction SilentlyContinue
    if (-not $proc) { return 0 }
    # The menu's state line is about this project's server only: a pid reused by another project's
    # tensorfold-native.exe (every TensorFold recipe's server shares the name) reads as stopped here.
    $name = [System.IO.Path]::GetFileNameWithoutExtension((Split-Path -Leaf $SERVER_EXE))
    if ($proc.ProcessName -ne $name) { return 0 }
    $exeFull = $null
    try { if (Test-Path -LiteralPath $SERVER_EXE) { $exeFull = (Get-Item -LiteralPath $SERVER_EXE).FullName } } catch { }
    if ($exeFull) {
        $p = $null
        try { $p = $proc.Path } catch { $p = $null }
        if ($p -and ($p -ine $exeFull)) { return 0 }
    }
    return [int]$text
}

function Get-ApiState([int]$Pid_) {
    $host_ = $BIND_HOST
    if ($host_ -eq '0.0.0.0' -or $host_ -eq '::') { $host_ = '127.0.0.1' }
    if ($host_ -match ':') { $host_ = "[$host_]" }
    try {
        $h = Invoke-RestMethod -Uri "http://${host_}:$PORT/health" -TimeoutSec 3 -ErrorAction Stop
        if ($h.status -eq 'ok') { return 'answering' }
    } catch { }
    if ($Pid_ -gt 0) { return 'loading or busy' }
    return 'down'
}

function Format-Size([long]$Bytes) {
    if ($Bytes -ge 1GB) { return ('{0:N1} GiB' -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ('{0:N0} MiB' -f ($Bytes / 1MB)) }
    if ($Bytes -ge 1KB) { return ('{0:N0} KiB' -f ($Bytes / 1KB)) }
    return "$Bytes B"
}

function Test-FileLocked([string]$Path) {
    try {
        $fs = [System.IO.File]::Open($Path, 'Open', 'ReadWrite', 'None')
        $fs.Close()
        return $false
    } catch { return $true }
}

# Every mutating action asks first, with what it will do spelled out. -Force is the scripted yes; a redirected
# stdin (no console to answer with) refuses rather than running blind.
function Confirm-Action([string]$Title, [string[]]$Details) {
    Write-Host ''
    Write-Host "  $B  $Title$R"
    # $d would be the same variable as $D (PowerShell names are case-insensitive), turning every detail line into
    # a doubled echo; the loop variable must not share a letter with a color code.
    foreach ($detail in $Details) { Write-Host "    $D$detail$R" }
    if ($Force) { Write-Host "    $G -Force: running without asking$R"; return $true }
    if ([Console]::IsOutputRedirected) {
        Write-Host "    $Y no console to ask on; pass -Force to run this action$R"
        return $false
    }
    $ans = Read-Host '  proceed? [y/N]'
    if ($ans -match '^\s*[yY]') { return $true }
    Write-Host "    $D cancelled$R"
    return $false
}

# ---------------------------------------------------------------- read-only views

function Show-Status {
    $pid_ = Get-RunningPid
    $api = Get-ApiState $pid_
    Write-Host ''
    Write-Host "  $B  Server$R"
    $stateText = 'stopped'
    $stateColor = $D
    if ($pid_ -gt 0) { $stateText = "running (pid $pid_)"; $stateColor = $G }
    Write-Host "    state      $stateColor$stateText$R"
    Write-Host "    api        http://${BIND_HOST}:$PORT  -  $api"
    Write-Host "    logs       $LOG_DIR"
    Write-Host ''
}

function Show-Setup {
    $exeLine = 'missing'
    if (Test-Path -LiteralPath $SERVER_EXE) {
        $f = Get-Item -LiteralPath $SERVER_EXE
        $exeLine = "$(Format-Size $f.Length), $($f.LastWriteTime.ToString('yyyy-MM-dd HH:mm'))"
    }
    $stamp = ''
    if (Test-Path -LiteralPath $BUILD_STAMP) { $stamp = (Get-Content -LiteralPath $BUILD_STAMP -Raw).Trim() }
    $wantStamp = ''
    try { $wantStamp = Get-BuildHash } catch { }
    $stampNote = if ($stamp -and $wantStamp) { if ($stamp -eq $wantStamp) { "$stamp $G(matches patches)$R" } else { "$stamp $Y(different from patches' $wantStamp)$R" } } else { '-' }
    $patchNames = @()
    try { $patchNames = @(Get-RecipePatches | ForEach-Object { $_.Name }) } catch { }
    $modelOk = (Test-Path -LiteralPath (Join-Path $MODEL_DIR 'config.json')) -and (Test-Path -LiteralPath (Join-Path $MODEL_DIR $SHARD_NAME))
    $draftOk = (Test-Path -LiteralPath (Join-Path $DRAFTER_DIR 'config.json')) -and (Test-Path -LiteralPath (Join-Path $DRAFTER_DIR $DRAFTER_NAME))
    $codecsDir = Setting 'CODECS_DIR' (Join-Path $TF_WORK 'codecs')

    Write-Host ''
    Write-Host "  $B  Engine (TensorFold track)$R"
    Write-Host "    exe        $SERVER_EXE"
    Write-Host "    built      $exeLine"
    Write-Host "    stamp      $stampNote"
    Write-Host "    patches    $($patchNames.Count) (last $(if ($patchNames.Count) { $patchNames[-1] } else { '-' }))"
    Write-Host "    grammar    $(( Join-Path $SERVER_LIB 'tfgrammar.dll') | ForEach-Object { if (Test-Path -LiteralPath $_) { 'ok' } else { 'MISSING' } })"
    Write-Host "  $B  Vision track$R"
    foreach ($dll in @('turbojpeg.dll', 'webpdecoder.dll')) {
        $p = Join-Path $SERVER_LIB $dll
        if (Test-Path -LiteralPath $p) {
            $f = Get-Item -LiteralPath $p
            Write-Host "    $dll  $(Format-Size $f.Length), $($f.LastWriteTime.ToString('yyyy-MM-dd HH:mm'))"
        } else {
            Write-Host "    $dll  $Y MISSING$R  (run Download (Vision) then Build (Vision); JPEG/WebP inputs are refused without it)"
        }
    }
    $webpTar = Join-Path $codecsDir "libwebp-$LIBWEBP_VERSION.tar.gz"
    $turboTar = Join-Path $codecsDir "libjpeg-turbo-$LIBJPEG_TURBO_VERSION.tar.gz"
    $tars = @()
    if (Test-Path -LiteralPath $webpTar) { $tars += 'libwebp' }
    if (Test-Path -LiteralPath $turboTar) { $tars += 'libjpeg-turbo' }
    Write-Host "    sources    $(if ($tars.Count) { $tars -join ', ' } else { 'not downloaded' }) in $codecsDir"
    Write-Host "  $B  Models$R"
    Write-Host "    model      $MODEL_DIR  $(if ($modelOk) { 'ok' } else { 'MISSING' })"
    Write-Host "    drafter    $DRAFTER_DIR  $(if ($draftOk) { 'ok' } else { 'MISSING' })"
    Write-Host ''
}

function Show-DepsTensorFold {
    Write-Host ''
    Write-Host "  $B  Toolchain for Build (TensorFold)$R   $D(read-only: nothing is installed or downloaded)$R"
    $zigOk = $false
    if ($ZIG -and (Test-Path -LiteralPath $ZIG)) {
        $v = (& $ZIG version 2>$null)
        if ($v -eq $ZIG_VERSION) { Write-Host "    $G ok  $R Zig $v  $D$ZIG$R"; $zigOk = $true }
        else { Write-Host "    $Y --  $R Zig $v at $ZIG, this engine needs $ZIG_VERSION" }
    } else {
        Write-Host "    $Y --  $R Zig $ZIG_VERSION not at $(if ($ZIG) { $ZIG } else { '(ZIG not set)' })"
    }
    if (-not $zigOk) { Write-Host "           $D$ZIG_URL  (Download (TensorFold) fetches it)$R" }

    if ($NVCC -and (Test-Path -LiteralPath $NVCC)) { Write-Host "    $G ok  $R nvcc  $D$NVCC$R" }
    else { Write-Host "    $Y --  $R nvcc (CUDA toolkit $CUDA_MIN+)  $D$CUDA_URL  (Windows, ARM64; install by hand)$R" }

    $cl = Get-Command cl.exe -ErrorAction SilentlyContinue
    if ($cl) { Write-Host "    $G ok  $R cl.exe  $D$($cl.Source)$R" }
    elseif ($VCVARS -and (Test-Path -LiteralPath $VCVARS)) { Write-Host "    $G ok  $R vcvars  $D$VCVARS$R $D(cl.exe arrives at build time)$R" }
    else {
        Write-Host "    $Y --  $R MSVC ARM64 C++ tools"
        Write-Host "           $D$VS_BUILD_TOOLS_URL  (Download (TensorFold) fetches the installer; run it with the C++ ARM64 workload)$R"
    }

    foreach ($t in @('git', 'python')) {
        $c = Get-Command "$t.exe" -ErrorAction SilentlyContinue
        if ($c) { Write-Host "    $G ok  $R $t  $D$($c.Source)$R" } else { Write-Host "    $Y --  $R $t  ${D}needed by the engine build and the checkpoint check$R" }
    }
    if (Test-Path -LiteralPath $CURL) { Write-Host "    $G ok  $R curl.exe  $D$CURL$R" } else { Write-Host "    $Y --  $R curl.exe" }
    $smi = Get-Command nvidia-smi.exe -ErrorAction SilentlyContinue
    if ($smi) { Write-Host "    $G ok  $R nvidia-smi  $D$($smi.Source)$R" } else { Write-Host "    $Y --  $R nvidia-smi  ${D}the driver's; needed at start, not at build$R" }
    Write-Host ''
}

function Show-DepsVision {
    Write-Host ''
    Write-Host "  $B  Decoders for image inputs$R   $D(read-only: nothing is installed or downloaded)$R"
    Write-Host "  $D  libjpeg-turbo $LIBJPEG_TURBO_VERSION and libwebp $LIBWEBP_VERSION ship no Windows ARM64 binaries;$R"
    Write-Host "  $D  upstream's zips are x64 and cannot load into this ARM64 server. Both DLLs are built from the$R"
    Write-Host "  $D  release sources with zig cc, so this track is Download (sources) + Build (zig cc).$R"
    $need = @()
    foreach ($dll in @('turbojpeg.dll', 'webpdecoder.dll')) {
        $p = Join-Path $SERVER_LIB $dll
        if (Test-Path -LiteralPath $p) {
            $f = Get-Item -LiteralPath $p
            Write-Host "    $G ok  $R $dll  $(Format-Size $f.Length), $($f.LastWriteTime.ToString('yyyy-MM-dd HH:mm'))  $D$($p)$R"
        } else {
            Write-Host "    $Y --  $R $dll  ${D}missing: the server refuses JPEG/WebP inputs until Build (Vision) makes it$R"
            $need += $dll
        }
    }
    $codecsDir = Setting 'CODECS_DIR' (Join-Path $TF_WORK 'codecs')
    $webpTar = Join-Path $codecsDir "libwebp-$LIBWEBP_VERSION.tar.gz"
    $turboTar = Join-Path $codecsDir "libjpeg-turbo-$LIBJPEG_TURBO_VERSION.tar.gz"
    if ((Test-Path -LiteralPath $webpTar) -and (Test-Path -LiteralPath $turboTar)) {
        Write-Host "    $G ok  $R sources   ${D}both tarballs in $codecsDir$R"
    } else {
        Write-Host "    $Y --  $R sources   $D$(if (-not (Test-Path -LiteralPath $webpTar)) { "libwebp-$LIBWEBP_VERSION.tar.gz " })$(if (-not (Test-Path -LiteralPath $turboTar)) { "libjpeg-turbo-$LIBJPEG_TURBO_VERSION.tar.gz" }) not in $codecsDir  (Download (Vision) fetches them)$R"
    }
    if ($ZIG -and (Test-Path -LiteralPath $ZIG)) {
        Write-Host "    $G ok  $R zig cc   $D$ZIG$R"
    } else {
        Write-Host "    $Y --  $R zig cc   ${D}the decoder build needs Zig $ZIG_VERSION (Deps (TensorFold))$R"
    }
    $pid_ = Get-RunningPid
    if ($pid_ -gt 0) {
        $locked = @()
        foreach ($dll in @('turbojpeg.dll', 'webpdecoder.dll')) {
            $p = Join-Path $SERVER_LIB $dll
            if ((Test-Path -LiteralPath $p) -and (Test-FileLocked $p)) { $locked += $dll }
        }
        if ($locked.Count) {
            Write-Host "    $Y !!  $R server (pid $pid_) has loaded $($locked -join ', '): stop the server before Build (Vision)"
        }
    }
    Write-Host ''
    if ($need.Count) { Write-Host "  $D  Needed now: $(if ($need.Count -eq 2) { 'both DLLs' } else { $need[0] }) - run Download (Vision), then Build (Vision).$R" }
    else { Write-Host "  $D  Both decoders are in place; Build (Vision) is only needed again with -Rebuild or after a dist\ clean.$R" }
    Write-Host ''
}

# ---------------------------------------------------------------- hubs (checkpoint / draft downloads)

function Get-HubCandidates([string]$Repo) {
    $probes = @(
        @{ Name = 'huggingface'; Endpoint = 'https://huggingface.co'; Rev = ''; Probe = "https://huggingface.co/api/models/$Repo" },
        @{ Name = 'hf-mirror'; Endpoint = 'https://hf-mirror.com'; Rev = ''; Probe = "https://hf-mirror.com/api/models/$Repo" },
        @{ Name = 'modelscope'; Endpoint = 'https://modelscope.cn/models'; Rev = 'master'; Probe = "https://modelscope.cn/api/v1/models/$Repo" }
    )
    $found = @()
    foreach ($p in $probes) {
        $res = & $CURL -sf -o NUL -m 10 -w '%{http_code} %{time_total}' $p.Probe 2>$null
        if ($LASTEXITCODE -ne 0 -or -not $res) { continue }
        $parts = ([string]$res).Trim() -split '\s+'
        if ($parts.Count -lt 2) { continue }
        $seconds = 0.0
        if (-not [double]::TryParse($parts[1], [ref]$seconds)) { continue }
        if ($seconds -le 0) { continue }
        $found += @{ Name = $p.Name; Endpoint = $p.Endpoint; Rev = $p.Rev; Ms = [int]($seconds * 1000) }
    }
    return @($found | Sort-Object { $_.Ms })
}

# One action for both models: detect what each folder already holds against the hub, then fetch what is missing.
# Every hub answer comes from Get-HubCandidates per repository (the checkpoint and the draft may pick different
# hubs), the per-file state comes from scripts/fetch.ps1 -Status, and both run in a child powershell so a failed
# fetch cannot exit this menu. Nothing downloads when the folders are already complete.
function Invoke-DownloadModel {
    $fetch = Join-Path $PSScriptRoot 'scripts\fetch.ps1'
    if (-not (Test-Path -LiteralPath $fetch)) { Write-Host "  $Y scripts\fetch.ps1 is missing; cannot download models$R"; return 1 }
    $targets = @(
        @{ Key = 'checkpoint'; Draft = $false; Repo = (Setting 'HF_REPO' 'thinkingmachines/Inkling-2-Mini'); Dir = $MODEL_DIR; Pinned = (Setting 'HF_REVISION' ''); Size = '~20 GB' },
        @{ Key = 'draft';      Draft = $true;  Repo = $DRAFTER_REPO; Dir = $DRAFTER_DIR; Pinned = ''; Size = '~1 GB' }
    )
    $need = @()
    $unreachable = @()
    # An explicit HF_ENDPOINT (a mirror pinned for this machine) skips the latency probe for both repositories.
    $pinnedHub = Setting 'HF_ENDPOINT' ''
    $pinnedRev = Setting 'HF_REVISION' ''
    foreach ($t in $targets) {
        Write-Host ''
        Write-Host "  $B  Detect: $($t.Key)  $($t.Repo)$R"
        if ($pinnedHub) {
            $cands = @(@{ Name = "pinned HF_ENDPOINT"; Endpoint = $pinnedHub; Rev = ''; Ms = 0 })
            Write-Host "    probing    skipped - HF_ENDPOINT=$pinnedHub"
        } else {
            $cands = Get-HubCandidates $t.Repo
            Write-Host "    probing    huggingface.co, hf-mirror.com, modelscope.cn"
        }
        if ($cands.Count -eq 0) {
            Write-Host "    $Y none of the three hubs answered for $($t.Repo); this model is skipped$R"
            $unreachable += $t.Key
            continue
        }
        $summary = ($cands | ForEach-Object { "$($_.Name) $($_.Ms)ms" }) -join ', '
        $best = $cands[0]
        Write-Host "    latency    $summary"
        Write-Host "    source     $G$($best.Name)$R -> $($t.Dir)"
        $t.Endpoint = $best.Endpoint
        $t.RevUsed = if ($best.Rev) { $best.Rev } elseif ($pinnedRev) { $pinnedRev } elseif ($t.Pinned) { $t.Pinned } else { '' }
        # hashtable splat, never an array one: an array binds '-Rev' to $First positionally (same trap as
        # prepare.ps1's -EngineOnly before). Empty strings read as "not given" inside fetch.ps1.
        $splat = @{ Status = $true; Rev = $t.RevUsed; Endpoint = $t.Endpoint }
        if ($t.Draft) { $splat.First = 'drafter' }
        & $fetch @splat
        $stCode = $LASTEXITCODE
        if ($stCode -eq 0) { continue }
        if ($stCode -eq 10) { $t.Needs = $true; $need += $t; continue }
        Write-Host "    $Y detect failed for $($t.Key) (exit $stCode); it is skipped rather than guessed at$R"
        $unreachable += $t.Key
    }
    if ($need.Count -eq 0) {
        Write-Host ''
        if ($unreachable.Count) {
            Write-Host "  $Y  $($unreachable -join ', '): not reachable now; nothing was downloaded for them$R"
            Write-Host ''
            return 1
        }
        Write-Host "  $G  both models are complete against the hub; nothing to download$R"
        Write-Host ''
        return 0
    }
    $det = @()
    foreach ($t in $need) { $det += "$($t.Key): $($t.Repo) -> $($t.Dir) ($($t.Size)); complete files skip, partial files resume (curl -C -)" }
    $det += 'no build, no toolchain, no vision sources'
    if (-not (Confirm-Action "Download models: $(($need | ForEach-Object { $_.Key }) -join ' + ')" $det)) { return 3 }
    $worst = 0
    foreach ($t in $need) {
        Write-Host ''
        Write-Host "  $B  Fetch: $($t.Key)  $($t.Repo)$R"
        $fetchArgs = @()
        if ($t.Draft) { $fetchArgs += 'drafter' }
        if ($t.RevUsed) { $fetchArgs += @('-Rev', $t.RevUsed) }
        if ($t.Endpoint) { $fetchArgs += @('-Endpoint', $t.Endpoint) }
        $fetchSplat = @{ Rev = $t.RevUsed; Endpoint = $t.Endpoint }
        if ($t.Draft) { $fetchSplat.First = 'drafter' }
        & $fetch @fetchSplat
        if ($LASTEXITCODE -ne 0) { $worst = $LASTEXITCODE; Write-Host "`n  $Y $($t.Key) fetch failed (exit $LASTEXITCODE); re-run Download models to resume it$R" }
        else { Write-Host "`n  $G $($t.Key) fetch done$R" }
    }
    return $worst
}

# ---------------------------------------------------------------- TensorFold track

# Fetches the build tools' own installers into STATE_DIR\downloads. It downloads only: nothing is installed, and the
# engine build never calls this. Zig is skipped when the right version is already at ZIG; MS Build Tools when cl or
# vcvars is already found. The CUDA toolkit has no stable direct URL (the vendor page gates it), so it is pointed at.
function Invoke-DownloadTensorFold {
    $dest = Join-Path $STATE_DIR 'downloads'
    New-Item -ItemType Directory -Force -Path $dest | Out-Null

    $zigAlready = $false
    if ($ZIG -and (Test-Path -LiteralPath $ZIG)) {
        $v = ''
        try { $v = (& $ZIG version 2>$null) } catch { }
        $zigAlready = ($v -eq $ZIG_VERSION)
    }
    $cl = Get-Command cl.exe -ErrorAction SilentlyContinue
    $msvcAlready = [bool]$cl -or ($VCVARS -and (Test-Path -LiteralPath $VCVARS))

    $items = @()
    if (-not $zigAlready) {
        $items += @{ Name = "Zig $ZIG_VERSION (aarch64-windows)"; Url = $ZIG_URL; File = "zig-aarch64-windows-$ZIG_VERSION.zip";
                     After = "extract it (e.g. to D:\building\) and set ZIG in .env to its zig.exe" }
    }
    if (-not $msvcAlready) {
        $items += @{ Name = 'VS 2022 Build Tools'; Url = $VS_BUILD_TOOLS_URL; File = 'vs_BuildTools.exe';
                     After = 'run vs_BuildTools.exe and install "Desktop development with C++" with the ARM64 tools + Windows SDK' }
    }

    Write-Host ''
    if (-not $items.Count) {
        Write-Host "  $G  The TensorFold toolchain installers are already in place (Zig at $ZIG, MSVC found); nothing to download.$R"
        Write-Host "  $D  CUDA toolkit $CUDA_MIN+: $CUDA_URL (Windows, ARM64) - the vendor gates direct links, install by hand if Deps (TensorFold) reports nvcc missing.$R"
        Write-Host ''
        return 0
    }
    foreach ($it in $items) { Write-Host ("    {0,-28} {1}" -f $it.Name, $it.Url) }
    Write-Host "    into $dest"
    Write-Host "    CUDA toolkit: $CUDA_URL (Windows, ARM64) - vendor-gated, install by hand if missing"
    if (-not (Confirm-Action 'Download (TensorFold): toolchain installers only - nothing is installed, no build runs' @())) { return 3 }

    $code = 0
    foreach ($it in $items) {
        $out = Join-Path $dest $it.File
        if (Test-Path -LiteralPath $out) {
            Log "$($it.File) already in $dest (delete it to re-download)"
            continue
        }
        Write-Host "  downloading $($it.Name) ..."
        if ((Invoke-Native $CURL @('-fL', '--retry', '3', '-o', $out, $it.Url)) -ne 0) {
            Remove-Item -LiteralPath $out -Force -ErrorAction SilentlyContinue
            Write-Host "  $Y could not download $($it.Url)$R"
            $code = 1
            continue
        }
        $f = Get-Item -LiteralPath $out
        Write-Host "  $G$($it.File)$R $(Format-Size $f.Length)  ->  $($it.After)"
    }
    Write-Host ''
    return $code
}

function Invoke-BuildTensorFold {
    $rebuildNote = if ($Rebuild) { 'clean rebuild (fresh Zig cache)' } else { 'incremental (Zig cache kept when present)' }
    $ok = Confirm-Action 'Build (TensorFold): engine only' @(
        "checkout $TF_REPO at TF_REF into $TF_SRC, apply the patches, zig build, tfgrammar.dll",
        "$rebuildNote; no vision sources or DLLs are touched, no model is downloaded",
        "this replaces $SERVER_EXE - stop the server first if it answers (a running exe cannot be overwritten)"
    )
    if (-not $ok) { return 3 }
    # A hashtable splat: an array splat binds positionally, and '-EngineOnly' as a string would land on $Rebuild.
    $prepArgs = @{ EngineOnly = $true }
    if ($Rebuild) { $prepArgs['Rebuild'] = $true }
    & (Join-Path $PSScriptRoot 'scripts\prepare.ps1') @prepArgs
    return $LASTEXITCODE
}

# ---------------------------------------------------------------- Vision track

# The sources codecs.ps1 expects, in the place codecs.ps1 reads them from. Download only: Build (Vision) compiles.
function Invoke-DownloadVision {
    $codecsDir = Setting 'CODECS_DIR' (Join-Path $TF_WORK 'codecs')
    $items = @(
        @{ Name = "libwebp $LIBWEBP_VERSION"; Url = $WEBP_URL; Tar = "libwebp-$LIBWEBP_VERSION.tar.gz" },
        @{ Name = "libjpeg-turbo $LIBJPEG_TURBO_VERSION"; Url = $TURBOJPEG_URL; Tar = "libjpeg-turbo-$LIBJPEG_TURBO_VERSION.tar.gz" }
    )
    $todo = @($items | Where-Object { -not (Test-Path -LiteralPath (Join-Path $codecsDir $_.Tar)) })
    Write-Host ''
    if (-not $todo.Count) {
        Write-Host "  $G  Both source tarballs are already in $codecsDir; nothing to download.$R"
        Write-Host ''
        return 0
    }
    foreach ($it in $todo) { Write-Host ("    {0,-24} {1}" -f $it.Name, $it.Url) }
    Write-Host "    into $codecsDir"
    if (-not (Confirm-Action 'Download (Vision): source tarballs only - nothing is compiled' @())) { return 3 }

    New-Item -ItemType Directory -Force -Path $codecsDir | Out-Null
    $code = 0
    foreach ($it in $todo) {
        $tar = Join-Path $codecsDir $it.Tar
        Write-Host "  downloading $($it.Name) ..."
        if ((Invoke-Native $CURL @('-fsSL', '--retry', '3', '-o', $tar, $it.Url)) -ne 0) {
            Remove-Item -LiteralPath $tar -Force -ErrorAction SilentlyContinue
            Write-Host "  $Y could not download $($it.Url)$R"
            $code = 1
            continue
        }
        $f = Get-Item -LiteralPath $tar
        Write-Host "  $G$($it.Tar)$R $(Format-Size $f.Length)"
    }
    Write-Host ''
    Write-Host "  $D  next: Build (Vision) compiles them with zig cc (codecs.ps1 reuses these tarballs; it only downloads when one is absent).$R"
    Write-Host ''
    return $code
}

# codecs.ps1 is standalone: it needs Zig and the source tarballs, and writes turbojpeg.dll and webpdecoder.dll into
# SERVER_LIB. Nothing from the TensorFold track runs here. -NoDownload keeps this action compile-only: a missing
# tarball is Download (Vision)'s job, never an implicit fetch. prepare.lock keeps it off the engine build's tail.
function Invoke-BuildVision {
    $codecsDir = Setting 'CODECS_DIR' (Join-Path $TF_WORK 'codecs')
    $tars = @("libwebp-$LIBWEBP_VERSION.tar.gz", "libjpeg-turbo-$LIBJPEG_TURBO_VERSION.tar.gz")
    $absent = @($tars | Where-Object { -not (Test-Path -LiteralPath (Join-Path $codecsDir $_)) })
    if ($absent.Count) {
        Write-Host ''
        Write-Host "  $Y $($absent -join ', ') not in $codecsDir$R"
        Write-Host "  $D run Download (Vision) first: this action compiles, it never downloads$R"
        Write-Host ''
        return 1
    }
    $pid_ = Get-RunningPid
    $locked = @()
    foreach ($dll in @('turbojpeg.dll', 'webpdecoder.dll')) {
        $p = Join-Path $SERVER_LIB $dll
        if ((Test-Path -LiteralPath $p) -and (Test-FileLocked $p)) { $locked += $dll }
    }
    if ($locked.Count) {
        Write-Host ''
        Write-Host "  $Y the server (pid $pid_) has loaded $($locked -join ', '): stop the server first, then run Build (Vision) again$R"
        Write-Host ''
        return 4
    }
    $ok = Confirm-Action 'Build (Vision): JPEG/WebP decoders only' @(
        "zig cc builds turbojpeg.dll (libjpeg-turbo $LIBJPEG_TURBO_VERSION) and webpdecoder.dll (libwebp $LIBWEBP_VERSION)",
        "sources: $codecsDir (already there); output: $SERVER_LIB",
        'the engine build, the patches and the models are not touched'
    )
    if (-not $ok) { return 3 }

    $lock = $null
    try {
        New-Item -ItemType Directory -Force -Path $STATE_DIR | Out-Null
        $lock = [System.IO.File]::Open($PREPARE_LOCK, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
    } catch {
        if ($lock) { $lock.Close() }
        Write-Host "  $Y another prepare/build is already running (or the lock cannot be opened); wait for it$R"
        return 4
    }
    try {
        $codecsArgs = @{ NoDownload = $true }
        if ($Rebuild) { $codecsArgs['Rebuild'] = $true }
        & (Join-Path $PSScriptRoot 'scripts\codecs.ps1') @codecsArgs
        $code = $LASTEXITCODE
    } finally {
        $lock.Close()
    }
    if ($code -eq 0) {
        Write-Host ''
        Write-Host "  $G decoders in place$R  $D$(foreach ($dll in @('turbojpeg.dll', 'webpdecoder.dll')) { $dll })$R"
        Write-Host ''
    }
    return $code
}

# ---------------------------------------------------------------- actions

function Invoke-Action([string]$Name) {
    switch ($Name) {
        'start' {
            if (-not (Confirm-Action 'Start the server' @("binds port $PORT, loads the weights into the GPU", "log: $LOG_DIR"))) { return 3 }
            & (Join-Path $PSScriptRoot 'start.ps1'); return $LASTEXITCODE
        }
        'stop' {
            $pid_ = Get-RunningPid
            $who = if ($pid_ -gt 0) { "kills pid $pid_" } else { 'the server is not running' }
            if (-not (Confirm-Action 'Stop the server' @($who))) { return 3 }
            & (Join-Path $PSScriptRoot 'stop.ps1'); return $LASTEXITCODE
        }
        'restart' {
            $pid_ = Get-RunningPid
            $who = if ($pid_ -gt 0) { "kills pid $pid_, then starts fresh on port $PORT" } else { "no server running; starts one on port $PORT" }
            if (-not (Confirm-Action 'Restart the server' @($who))) { return 3 }
            & (Join-Path $PSScriptRoot 'start.ps1') restart; return $LASTEXITCODE
        }
        'status' { Show-Status; return 0 }
        'setup' { Show-Setup; return 0 }
        'deps-tf' { Show-DepsTensorFold; return 0 }
        'deps-vision' { Show-DepsVision; return 0 }
        'download-tf' { return (Invoke-DownloadTensorFold) }
        'build-tf' { return (Invoke-BuildTensorFold) }
        'download-vision' { return (Invoke-DownloadVision) }
        'build-vision' { return (Invoke-BuildVision) }
        'download-model' { return (Invoke-DownloadModel) }
        default {
            Write-Host "  unknown action '$Name'; one of start, stop, restart, status, setup, deps-tf, download-tf, build-tf, deps-vision, download-vision, build-vision, download-model"
            return 2
        }
    }
}

$ACTIONS = @('start', 'stop', 'restart', 'status', 'setup', 'deps-tf', 'download-tf', 'build-tf',
             'deps-vision', 'download-vision', 'build-vision', 'download-model')

if ($Action) {
    if ($ACTIONS -notcontains $Action) {
        Write-Host 'usage: .\menu.ps1 [-Action start|stop|restart|status|setup|deps-tf|download-tf|build-tf|deps-vision|download-vision|build-vision|download-model] [-Rebuild] [-Force]'
        exit 2
    }
    exit (Invoke-Action $Action)
}

# ---------------------------------------------------------------- interactive

# One line per action: a short English label, left-aligned, and its Chinese equivalent, right-aligned on a common
# right edge. Chinese glyphs are double-width in the console, so the padding counts them as two columns
# (Get-DisplayWidth); counting characters instead would leave the right column ragged.
$choices = @(
    @{ Key = '1';  Name = 'start';           Label = 'Start';                Cn = '启动' },
    @{ Key = '2';  Name = 'stop';            Label = 'Stop';                 Cn = '停止' },
    @{ Key = '3';  Name = 'restart';         Label = 'Restart';              Cn = '重启' },
    @{ Key = '4';  Name = 'status';          Label = 'Status';               Cn = '服务状态' },
    @{ Key = '5';  Name = 'setup';           Label = 'Setup';                Cn = '已装内容' },
    @{ Key = '6';  Name = 'deps-tf';         Label = 'Deps (TensorFold)';    Cn = '依赖 · TensorFold' },
    @{ Key = '7';  Name = 'download-tf';     Label = 'Download (TensorFold)'; Cn = '下载工具链' },
    @{ Key = '8';  Name = 'build-tf';        Label = 'Build (TensorFold)';   Cn = '构建引擎' },
    @{ Key = '9';  Name = 'deps-vision';     Label = 'Deps (Vision)';        Cn = '依赖 · Vision' },
    @{ Key = '10'; Name = 'download-vision'; Label = 'Download (Vision)';    Cn = '下载源码' },
    @{ Key = '11'; Name = 'build-vision';    Label = 'Build (Vision)';       Cn = '构建解码器' },
    @{ Key = '12'; Name = 'download-model';  Label = 'Download models';      Cn = '下载模型' },
    @{ Key = '0';  Name = 'quit';            Label = 'Quit';                 Cn = '退出' }
)

# Console display width: East Asian wide/fullwidth ranges count as two columns, everything else one.
function Get-DisplayWidth([string]$S) {
    $w = 0
    foreach ($ch in $S.ToCharArray()) {
        $c = [int]$ch
        if (($c -ge 0x1100 -and $c -le 0x115F) -or ($c -ge 0x2E80 -and $c -le 0x33FF) -or
            ($c -ge 0x3400 -and $c -le 0x4DBF) -or ($c -ge 0x4E00 -and $c -le 0x9FFF) -or
            ($c -ge 0xA000 -and $c -le 0xA4CF) -or ($c -ge 0xAC00 -and $c -le 0xD7A3) -or
            ($c -ge 0xF900 -and $c -le 0xFAFF) -or ($c -ge 0xFE30 -and $c -le 0xFE6F) -or
            ($c -ge 0xFF00 -and $c -le 0xFF60) -or ($c -ge 0xFFE0 -and $c -le 0xFFE6)) { $w += 2 }
        else { $w += 1 }
    }
    return $w
}

function Show-Choices {
    $maxEng = 0
    $maxCn = 0
    foreach ($c in $choices) {
        if ($c.Label.Length -gt $maxEng) { $maxEng = $c.Label.Length }
        $w = Get-DisplayWidth $c.Cn
        if ($w -gt $maxCn) { $maxCn = $w }
    }
    foreach ($c in $choices) {
        $keyCol = $c.Key
        while ($keyCol.Length -lt 2) { $keyCol = $keyCol + ' ' }
        $padEng = ' ' * ($maxEng - $c.Label.Length)
        $padCn = ' ' * ($maxCn - (Get-DisplayWidth $c.Cn))
        if ($c.Name -eq 'quit') {
            Write-Host "   $B$keyCol$R  $B$($c.Label)$padEng$R  $padCn$($c.Cn)"
        } else {
            Write-Host "   $B$keyCol$R  $($c.Label)$padEng  $padCn$($c.Cn)"
        }
    }
}

while ($true) {
    try { Clear-Host } catch { }
    Write-Host ''
    Write-Host "  $M  Inkling-2-Mini  -  TensorFold  -  Windows 11 ARM64$R"
    $pid_ = Get-RunningPid
    if ($pid_ -gt 0) {
        $api = Get-ApiState $pid_
        Write-Host "  $D  server pid $pid_ on port $PORT - $api$R"
    } else {
        Write-Host "  $D  server stopped$R"
    }
    Write-Host ''
    Show-Choices
    Write-Host ''
    $pick = Read-Host '  choose'

    if (-not $pick) { continue }
    $pick = $pick.Trim()
    $hit = $choices | Where-Object { $_.Key -eq $pick } | Select-Object -First 1
    if (-not $hit) { continue }
    if ($hit.Name -eq 'quit') { break }

    $code = $null
    try {
        $code = Invoke-Action $hit.Name
    } catch {
        # One action blowing up must never take the menu (or an SSH session) down with it: report it here and
        # return to the choice list. Uncaught errors on the scripted -Action path land in the script-level trap.
        Write-Host ''
        Write-Host "  $Y this action failed: $($_.Exception.Message)$R"
        Write-Host "  $D $($_.InvocationInfo.PositionMessage)$R"
        Write-Host "  $D the server was not touched by this action; check $LOG_DIR if it repeats$R"
        $code = 1
    }

    Write-Host ''
    if ($code -eq 0 -or $null -eq $code) { Write-Host "  $G done$R" } else { Write-Host "  $Y exit $code$R" }
    $null = Read-Host '  press Enter to return to the menu'
}
