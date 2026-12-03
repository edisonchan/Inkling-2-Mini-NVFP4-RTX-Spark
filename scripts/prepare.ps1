# Prepare this RTX Spark to serve Inkling-2-Mini with TensorFold's Zig engine (tensorfold-native, one GPU):
#   1. preflight: the toolchain (Zig, nvcc, MSVC ARM64), the GPU, memory, disk
#   2. the engine: TensorFold (TF_REPO at TF_REF, PR #4441's Inkling 2 Mini CUDA engine) checked out in TF_SRC with
#      patches/*.patch applied, built by Zig + nvcc into TF_PREFIX (native\bin\tensorfold-native.exe with the kernels
#      embedded), with tfgrammar.dll built from the same patched tree over xgrammar v0.2.8 (commit pinned), and the JPEG
#      and WebP decoders for image inputs (libjpeg-turbo 3.1.4.1, libwebp 1.6.0, built by scripts/codecs.ps1).
#   3. the checkpoint in MODEL_DIR: upstream thinkingmachines/Inkling-2-Mini (pinned revision) is fetched by
#      scripts/fetch.ps1 when incomplete. Its config must be
#      inkling2_loop, and the target shard and mtp.safetensors must match their pinned SHA-256. The hashes are taken
#      once and kept in STATE_DIR by size and mtime, so later runs skip them.
# .\start.ps1 runs this by itself when needed. Safe to re-run: every step skips work that is already done.
# Pass -Rebuild to rebuild from scratch, -Rehash to hash the weights again.
# Pass -EngineOnly for the TensorFold track alone: the engine and tfgrammar.dll, without the vision decoders
# (scripts/codecs.ps1 builds those on its own, from menu.ps1's Build (Vision)), and without clearing .build so the
# codec sources already downloaded there survive.
# The Linux recipe did steps 1-2 inside a container image (scripts/prepare.sh); Windows has no container here, so the
# same steps run on this machine and the "image" is TF_PREFIX.
param(
    [switch]$Rebuild,
    [switch]$Rehash,
    [switch]$EngineOnly,
    [switch]$Help
)

Set-Location -LiteralPath (Split-Path -Parent $PSScriptRoot)
$lock = $null
# An unexpected error reports one line and a way forward instead of a stack dump; Die's own exits bypass it.
# The prepare lock closes with the script either way, so a failed run never leaves the lock behind.
trap {
    if ($lock) { try { $lock.Close() } catch { } }
    [Console]::Error.WriteLine('[prepare] ERROR: ' + $_)
    [Console]::Error.WriteLine('[prepare] at ' + $_.InvocationInfo.PositionMessage)
    [Console]::Error.WriteLine('[prepare] the engine was left mid-step: re-run this script (every step skips what is already done), or check D:\llm\backup-20261202\prepare.ps1.bak if the script file itself is broken')
    exit 1
}
. (Join-Path (Split-Path -Parent $PSScriptRoot) 'scripts\config.ps1')

if ($Help) {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -Skip 1 | ForEach-Object {
        if ($_ -notmatch '^#') { return }
        $_ -replace '^# ?', ''
    } | ForEach-Object { $_ } | Out-String | Write-Host
    exit 0
}

$REBUILD_ON = if ($Rebuild) { 1 } else { 0 }
$REHASH_ON = if ($Rehash) { 1 } else { 0 }

# One prepare at a time: the Linux scripts' flock, as an exclusively opened lock file (FileShare.None is Windows' LOCK_EX).
New-Item -ItemType Directory -Force -Path $KERNEL_CACHE, $STATE_DIR, $LOG_DIR, $TF_WORK | Out-Null
try {
    $lock = [System.IO.File]::Open($PREPARE_LOCK, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
} catch {
    Die "another prepare.ps1 is already running; wait for it or stop it"
}

# vcvars' environment (PATH, INCLUDE, LIB for cl.exe and the UCRT) into this session, so Zig and nvcc both find MSVC.
function Import-VcVars([string]$Bat) {
    $lines = & cmd.exe /c "call `"$Bat`" >nul 2>&1 && set"
    foreach ($line in $lines) {
        if ($line -match '^([^=][^=]*)=(.*)$') { Set-Item -Path "Env:$($Matches[1])" -Value $Matches[2] }
    }
    return ($LASTEXITCODE -eq 0)
}

function Get-FreeGb([string]$Path) {
    $root = [System.IO.Path]::GetPathRoot((Resolve-Path -LiteralPath $Path).Path)
    $d = Get-PSDrive -PSProvider FileSystem | Where-Object { $_.Root -eq $root } | Select-Object -First 1
    if (-not $d) { return 0 }
    return [int][math]::Floor($d.Free / 1GB)
}

Log "Preflight checks"
$mem_here = Get-AvailableGib
if ($mem_here -lt $MEM_FLOOR_GIB) {
    $msg = "only $mem_here GiB available (the floor is MEM_FLOOR_GIB=$MEM_FLOOR_GIB): stop other work first"
    if ((Setting 'MEM_CHECK' '1') -eq '0') { Warn $msg } else { Die "$msg (MEM_CHECK=0 continues anyway)" }
}
Log "Memory: $mem_here GiB available (floor $MEM_FLOOR_GIB)"

if (-not (Test-Path -LiteralPath $ZIG)) { Die "Zig is not at ZIG=${ZIG}: install Zig $ZIG_VERSION (aarch64-windows) or set ZIG to its zig.exe" }
$zig_version = (& $ZIG version 2>$null)
if ($zig_version -ne $ZIG_VERSION) { Die "ZIG=$ZIG is Zig $zig_version; this engine needs Zig $ZIG_VERSION (.zig-version)" }
Log "Zig: $zig_version at $ZIG"

if (-not (Test-Path -LiteralPath $NVCC)) { Die "nvcc is not at NVCC=${NVCC}: install the CUDA toolkit, or set NVCC to its nvcc.exe" }
# Through cmd.exe: nvcc prints its banner on both streams, and PowerShell 5.1 turns a native command's stderr into a
# terminating error while $ErrorActionPreference is Stop. cmd merges them into one stream first.
$nvcc_text = (& cmd.exe /c "`"$NVCC`" --version 2>&1") -join "`n"
# Two shapes, depending on the toolkit: "Cuda compilation tools, release 13.4, V13.4.100" and the trailing
# "Build cuda_13.4.r13.4/compiler.38855100_0" line, which is the last one here.
if ($nvcc_text -match 'release ([0-9]+)\.([0-9]+)' -or $nvcc_text -match 'cuda_([0-9]+)\.([0-9]+)') {
    $nv_major = [int]$Matches[1]; $nv_minor = [int]$Matches[2]
    $need = $CUDA_MIN.Split('.')
    if ($nv_major -lt [int]$need[0] -or ($nv_major -eq [int]$need[0] -and $nv_minor -lt [int]$need[1])) {
        Die "nvcc is $nv_major.$nv_minor; -Dnative-fp-decode needs $CUDA_MIN or later (PTX ISA 9.2's native FP4/FP8 cvt)"
    }
    Log "CUDA: nvcc $nv_major.$nv_minor"
} else {
    Warn "could not read nvcc's version from '$($nvcc_text.Trim())'"
}

if ($VCVARS -and (Test-Path -LiteralPath $VCVARS)) {
    if (-not (Import-VcVars $VCVARS)) { Die "could not run ${VCVARS}: is the MSVC C++ workload installed?" }
    if (-not (Get-Command cl.exe -ErrorAction SilentlyContinue)) { Die "$VCVARS ran but cl.exe is not on PATH: the ARM64 C++ tools are missing" }
    # cl.exe with no arguments prints its banner on stderr (and exits 1); the version is the only part worth logging, and
    # the banner is localised, so the number is what to read.
    $cl_text = (& cmd.exe /c 'cl.exe 2>&1') -join "`n"
    $cl_ver = if ($cl_text -match '([0-9]+\.[0-9]+\.[0-9]+)') { $Matches[1] } else { 'version not printed' }
    Log "MSVC: cl.exe $cl_ver (from $VCVARS)"
} elseif (Get-Command cl.exe -ErrorAction SilentlyContinue) {
    Log "MSVC: cl.exe is already on PATH"
} else {
    Die "cl.exe is not on PATH and no vcvars was found: install VS 2022 Build Tools with the ARM64 C++ tools, or set VCVARS to vcvarsarm64.bat"
}

if (-not (Get-Command nvidia-smi.exe -ErrorAction SilentlyContinue)) { Warn "nvidia-smi not found" }
else {
    $gpu = & nvidia-smi.exe --query-gpu=name,memory.total,driver_version --format=csv,noheader 2>$null
    if ($LASTEXITCODE -ne 0) { Warn "nvidia-smi failed: is the NVIDIA driver working?" } else { Log "GPU: $gpu" }
}

$free_gb = Get-FreeGb $PROJECT_DIR
if ($free_gb -lt $IMAGE_FREE_GB) { Die "only $free_gb GB free at $PROJECT_DIR; the build needs ~$IMAGE_FREE_GB GB" }
Log "Disk: $free_gb GB free at $PROJECT_DIR"

# ---------------------------------------------------------------------------------------------------------------------
# The engine: TF_REPO at TF_REF plus patches/*.patch in TF_SRC, built into TF_PREFIX
# ---------------------------------------------------------------------------------------------------------------------

function Invoke-Git([string[]]$GitArgs, [string]$What) {
    $code = Invoke-Native 'git' $GitArgs
    if ($code -ne 0) { Die "$What failed (git $($GitArgs -join ' '))" }
}

# The patched checkout: TF_REF, then every patches/*.patch in order. A tree already at TF_REF with the patches applied
# and the same digest is kept as it is (the image's "already built with patches ...").
function Sync-Source {
    if (-not (Test-Path -LiteralPath (Join-Path $TF_SRC '.git'))) {
        Log "Fetching TensorFold $($TF_REF.Substring(0,12)) from $TF_REPO into $TF_SRC"
        New-Item -ItemType Directory -Force -Path $TF_SRC | Out-Null
        Invoke-Git @('init','-q',$TF_SRC) 'git init'
        Invoke-Git @('-C',$TF_SRC,'remote','add','origin',$TF_REPO) 'git remote add'
        Invoke-Git @('-C',$TF_SRC,'config','core.autocrlf','false') 'git config'
        Invoke-Git @('-C',$TF_SRC,'fetch','-q','--depth','1','origin',$TF_REF) 'git fetch'
        Invoke-Git @('-C',$TF_SRC,'checkout','-q','--detach','FETCH_HEAD') 'git checkout'
    } else {
        $head = Get-NativeText 'git' @('-C', $TF_SRC, 'rev-parse', 'HEAD')
        if ($head -ne $TF_REF) {
            Log "TensorFold in $TF_SRC is at $($head.Substring(0,[Math]::Min(12,$head.Length))), not TF_REF: fetching $($TF_REF.Substring(0,12))"
            Invoke-Git @('-C',$TF_SRC,'fetch','-q','--depth','1','origin',$TF_REF) 'git fetch'
            Invoke-Git @('-C',$TF_SRC,'checkout','-q','--detach','FETCH_HEAD') 'git checkout'
        }
        # a clean base: the patches are applied below, so anything left from an earlier run goes (build outputs stay)
        Invoke-Git @('-C',$TF_SRC,'reset','-q','--hard','FETCH_HEAD') 'git reset'
        Invoke-Git @('-C',$TF_SRC,'clean','-qfd','-e','zig-out','-e','.zig-cache','-e','.zig-cache-local','-e','zig-cache') 'git clean'
    }
    $checkout_zig = (Get-Content -LiteralPath (Join-Path $TF_SRC '.zig-version') -Raw).Trim()
    if ($checkout_zig -ne $ZIG_VERSION) { Die "the checkout needs Zig $checkout_zig, not $ZIG_VERSION (.zig-version)" }

    # Every patch must apply. The patches in this repository are stored with CRLF (a Windows checkout); git's parser
    # matches context lines byte for byte, so each is normalized to LF on the way in, its content unchanged.
    $applied = 0
    foreach ($patch in (Get-RecipePatches)) {
        $text = ([System.IO.File]::ReadAllText($patch.FullName)) -replace "`r`n", "`n"
        $temp = Join-Path $env:TEMP ("tf-patch-" + [guid]::NewGuid().ToString('N') + '.patch')
        [System.IO.File]::WriteAllText($temp, $text, (New-Object System.Text.UTF8Encoding($false)))
        try {
            # The reverse check is the "already applied" test, so its failure is a normal answer: quiet, exit code only.
            if ((Invoke-Native 'git' @('-C', $TF_SRC, 'apply', '--reverse', '--check', $temp) -Quiet) -eq 0) { continue }
            if ((Invoke-Native 'git' @('-C', $TF_SRC, 'apply', '--check', $temp) -Quiet) -ne 0) {
                Die "patch $($patch.Name) does not apply to TensorFold $($TF_REF.Substring(0,12)); nothing was built"
            }
            if ((Invoke-Native 'git' @('-C', $TF_SRC, 'apply', $temp)) -ne 0) { Die "patch $($patch.Name) failed while applying" }
            $applied++
        } finally {
            Remove-Item -LiteralPath $temp -Force -ErrorAction SilentlyContinue
        }
    }
    Log "Patches: $applied applied now, $(((Get-RecipePatches).Count - $applied)) already in place (digest $(Get-BuildHash))"
}

function Build-Engine {
    # UTF-8 for nvcc's and cl.exe's output, so the MSVC code page warnings do not flood the log (C4819)
    $oldCp = $null
    try { $oldCp = (chcp) } catch { }
    & cmd.exe /c "chcp 65001 >nul" | Out-Null

    $fp = if ($NATIVE_FP_DECODE -eq '1') { 'true' } else { 'false' }
    Log "Building $TF_PREFIX (TensorFold $($TF_REF.Substring(0,12)), Zig $ZIG_VERSION, sm_$SM, native-fp-decode $fp, patches $(Get-BuildHash))"
    # Zig 0.17 reads -D as -Dname=value: `-Dsm 121` makes sm a flag and drops 121, which is what its configure step then
    # rejects with "expected -Dsm to be a string; received: flag".
    $zigArgs = @('build', "-Dsm=$SM", "-Dnative-fp-decode=$fp", "-Dnvcc=$NVCC", '-Dstrip=true', 'fatbins', 'native', '--prefix', $TF_PREFIX)
    if ($REBUILD_ON -eq 1) { $zigArgs += @('--cache-dir', (Join-Path $TF_WORK 'zig-cache')) }
    Push-Location $TF_SRC
    try {
        # zig reports progress on stderr, so it goes through Invoke-Native like the rest.
        if ((Invoke-Native $ZIG $zigArgs) -ne 0) {
            Die "zig build failed (TensorFold $($TF_REF.Substring(0,12)) with patches $(Get-BuildHash))"
        }
    } finally { Pop-Location }
    if (-not (Test-Path -LiteralPath $SERVER_EXE)) { Die "the build left no $SERVER_EXE" }
    Log "Server: $SERVER_EXE"
}

function Build-Grammar {
    if ((Test-Path -LiteralPath (Join-Path $SERVER_LIB 'tfgrammar.dll'))) {
        Log "tfgrammar.dll is in place: $SERVER_LIB"
        return
    }
    $xg = Join-Path $TF_WORK 'xgrammar'
    if (-not (Test-Path -LiteralPath (Join-Path $xg '.git'))) {
        Log "Cloning xgrammar $XGRAMMAR_TAG into $xg"
        Invoke-Git @('clone','-q','--depth','1','--branch',$XGRAMMAR_TAG,'--recurse-submodules','--shallow-submodules',$XGRAMMAR_REPO,$xg) 'git clone xgrammar'
    }
    $head = Get-NativeText 'git' @('-C', $xg, 'rev-parse', 'HEAD')
    if ($head -ne $XGRAMMAR_REF) { Die "xgrammar at $xg is $head, not the pinned $XGRAMMAR_REF" }
    Push-Location $TF_SRC
    try {
        if ((Invoke-Native $ZIG @('build', "-Dxgrammar=$xg", 'grammar', '--prefix', $TF_PREFIX)) -ne 0) {
            Die "zig build grammar failed (xgrammar $XGRAMMAR_TAG at $($XGRAMMAR_REF.Substring(0,12)))"
        }
    } finally { Pop-Location }
    if (-not (Test-Path -LiteralPath (Join-Path $SERVER_LIB 'tfgrammar.dll'))) { Die "the grammar build left no tfgrammar.dll in $SERVER_LIB" }
    Log "tfgrammar.dll: $SERVER_LIB (xgrammar $XGRAMMAR_TAG at $($XGRAMMAR_REF.Substring(0,12)))"
}

Sync-Source
Build-Engine
Build-Grammar

# The TensorFold track, alone: the engine and tfgrammar.dll, then the markers that record the prefix. The vision
# decoders and the models are another track's work (menu.ps1's Build (Vision), scripts/codecs.ps1), and .build stays
# so the codec sources Download (Vision) put there survive an engine rebuild.
if ($EngineOnly) {
    [System.IO.File]::WriteAllText($BUILD_STAMP, (Get-BuildHash), (New-Object System.Text.UTF8Encoding($false)))
    [System.IO.File]::WriteAllText($PREPARED_MARKER, (Get-PreparedState), (New-Object System.Text.UTF8Encoding($false)))
    Log "Done (engine only: vision decoders and the models untouched). Start the server with .\start.ps1 (port $PORT)."
    $lock.Close()
    exit 0
}

# The JPEG and WebP decoders (libjpeg-turbo 3.1.4.1, libwebp 1.6.0) beside the server, as the image's codecs stage put
# them in /opt/tensorfold/native/lib: PNG is built into the engine, these two are loaded at the first such image.
& (Join-Path $PSScriptRoot 'codecs.ps1')
if ($LASTEXITCODE -ne 0) { Die "scripts/codecs.ps1 failed: JPEG and WebP inputs would be refused" }

# ---------------------------------------------------------------------------------------------------------------------
# The checkpoint and the draft model
# ---------------------------------------------------------------------------------------------------------------------

if ($MODEL_FETCH -eq '1') {
    $ok = (Test-Path -LiteralPath (Join-Path $MODEL_DIR $SHARD_NAME)) -and (Test-Path -LiteralPath (Join-Path $MODEL_DIR $MTP_NAME)) -and (Test-Path -LiteralPath (Join-Path $MODEL_DIR 'config.json'))
    if ($ok) { $ok = (Get-Item -LiteralPath (Join-Path $MODEL_DIR $SHARD_NAME)).Length -gt 0 }
    if (-not $ok) {
        Log "$MODEL_LABEL is not complete in ${MODEL_DIR}: fetching it (about 20 GB, resumable)"
        & (Join-Path $PSScriptRoot 'fetch.ps1') $MODEL_DIR
        if ($LASTEXITCODE -ne 0) { Die "scripts/fetch.ps1 could not fetch $MODEL_LABEL into $MODEL_DIR" }
    }
}
if ($DFLASH2 -eq 1 -and $DRAFTER_FETCH -eq '1') {
    $ok = (Test-Path -LiteralPath (Join-Path $DRAFTER_DIR $DRAFTER_NAME)) -and (Test-Path -LiteralPath (Join-Path $DRAFTER_DIR 'config.json'))
    if (-not $ok) {
        Log "The DFlash2 draft model is not complete in ${DRAFTER_DIR}: fetching it (about 1 GB, resumable)"
        & (Join-Path $PSScriptRoot 'fetch.ps1') drafter $DRAFTER_DIR
        if ($LASTEXITCODE -ne 0) { Die "scripts/fetch.ps1 could not fetch the DFlash2 draft model into $DRAFTER_DIR" }
    }
}

Log "Verifying the checkpoint at $MODEL_DIR ($MODEL_LABEL)"
if (-not (Test-Path -LiteralPath $MODEL_DIR -PathType Container)) { Die "MODEL_DIR=$MODEL_DIR is not a directory: point it at the $MODEL_LABEL folder" }
$CHECK_PY = @'
import json, os, sys
d = sys.argv[1]
cfg = json.load(open(os.path.join(d, "config.json")))
if cfg.get("model_type") != "inkling2_loop":
    sys.exit("model_type is %r, not inkling2_loop" % cfg.get("model_type"))
q = cfg.get("quantization_config") or {}
if str(q.get("quant_method", "")).lower() != "modelopt":
    sys.exit("not a ModelOpt checkpoint (quant_method %r)" % q.get("quant_method"))
t = cfg.get("text_config") or {}
loop = t.get("loop_config") or {}
if not cfg.get("mtp_config"):
    sys.exit("config.json has no mtp_config: the DSpark drafter needs it")
idx = json.load(open(os.path.join(d, "model.safetensors.index.json")))
shards = sorted(set(idx["weight_map"].values()))
bad = [s for s in shards if not os.path.isfile(os.path.join(d, s)) or os.path.getsize(os.path.join(d, s)) == 0]
if bad:
    sys.exit("missing or empty shards: " + ", ".join(bad[:5]))
print("inkling2_loop, ModelOpt %s, %d layers, layers %s-%s looped %s times, %d tensors in %d shards" % (
    q.get("quant_algo"), t.get("num_hidden_layers", 0), loop.get("core_start"), loop.get("core_end", 0) - 1,
    loop.get("num_passes"), len(idx["weight_map"]), len(shards)))
'@
$PYTHON = Setting 'PYTHON' 'python'
$checkFile = Join-Path $env:TEMP ("tf-check-" + [guid]::NewGuid().ToString('N') + '.py')
[System.IO.File]::WriteAllText($checkFile, $CHECK_PY, (New-Object System.Text.UTF8Encoding($false)))
try {
    $info = & $PYTHON -I $checkFile $MODEL_DIR 2>&1
    if ($LASTEXITCODE -ne 0) { Die "the checkpoint at $MODEL_DIR is not ready: $info" }
} finally { Remove-Item -LiteralPath $checkFile -Force -ErrorAction SilentlyContinue }
Log "Checkpoint OK: $info"
foreach ($f in @($SHARD_NAME, $MTP_NAME)) {
    $p = Join-Path $MODEL_DIR $f
    if (-not (Test-Path -LiteralPath $p) -or (Get-Item -LiteralPath $p).Length -eq 0) { Die "$p is missing or empty" }
}
if ($DFLASH2 -eq 1) {
    $dcfg = Join-Path $DRAFTER_DIR 'config.json'
    $dfile = Join-Path $DRAFTER_DIR $DRAFTER_NAME
    if (-not (Test-Path -LiteralPath $dcfg) -or -not (Test-Path -LiteralPath $dfile) -or (Get-Item -LiteralPath $dfile).Length -eq 0) {
        Die "$DRAFTER_DIR holds no DFlash2 draft model (config.json, $DRAFTER_NAME): scripts/fetch.ps1 drafter, set DRAFTER_DIR, or DRAFTER=dspark"
    }
    $DFLASH_PY = 'import json,sys; c=json.load(open(sys.argv[1])); d=c.get("dflash_config") or sys.exit("no dflash_config");
sys.exit(0 if d.get("target_layer_ids")==[5,23,41,48] and d.get("block_size")==8 else "not the Inkling-2-Mini DFlash2 draft")'
    $dfile2 = Join-Path $env:TEMP ("tf-dflash-" + [guid]::NewGuid().ToString('N') + '.py')
    [System.IO.File]::WriteAllText($dfile2, $DFLASH_PY, (New-Object System.Text.UTF8Encoding($false)))
    try {
        & $PYTHON -I $dfile2 $dcfg
        if ($LASTEXITCODE -ne 0) { Die "$dcfg is not incoai/Inkling-2-Mini-DFlash2's" }
    } finally { Remove-Item -LiteralPath $dfile2 -Force -ErrorAction SilentlyContinue }
    Log "DFlash2 draft OK: $DRAFTER_DIR ($DRAFTER_REPO@$($DRAFTER_REV.Substring(0,12)))"
}

$stamp = Get-WeightsStamp
$verified = if (Test-Path -LiteralPath $VERIFIED_MARKER) { (Get-Content -LiteralPath $VERIFIED_MARKER -Raw) } else { '' }
if ($REHASH_ON -eq 0 -and $verified -eq $stamp) {
    Log "SHA-256 already verified for these files (same size and mtime; -Rehash checks again)"
} else {
    Log "Hashing $SHARD_NAME (~18 GiB) and $MTP_NAME; this takes a minute"
    $got = (Get-FileHash -LiteralPath (Join-Path $MODEL_DIR $SHARD_NAME) -Algorithm SHA256).Hash.ToLower()
    if ($got -ne $SHARD_SHA256) { Die "$SHARD_NAME SHA-256 is $got, not $SHARD_SHA256 (pinned for $MODEL_LABEL): not this checkpoint" }
    $got = (Get-FileHash -LiteralPath (Join-Path $MODEL_DIR $MTP_NAME) -Algorithm SHA256).Hash.ToLower()
    if ($got -ne $MTP_SHA256) { Die "$MTP_NAME SHA-256 is $got, not $MTP_SHA256 (the upstream MTP module's)" }
    if ($DFLASH2 -eq 1) {
        $got = (Get-FileHash -LiteralPath (Join-Path $DRAFTER_DIR $DRAFTER_NAME) -Algorithm SHA256).Hash.ToLower()
        if ($got -ne $DRAFTER_SHA256) { Die "$DRAFTER_DIR\$DRAFTER_NAME SHA-256 is $got, not $DRAFTER_SHA256 ($DRAFTER_REPO@$($DRAFTER_REV.Substring(0,12)))" }
    }
    [System.IO.File]::WriteAllText($VERIFIED_MARKER, $stamp, (New-Object System.Text.UTF8Encoding($false)))
    $also = if ($DFLASH2 -eq 1) { ", DFlash2 $($DRAFTER_SHA256.Substring(0,12))" } else { '' }
    Log "SHA-256 OK: target shard $($SHARD_SHA256.Substring(0,12)), MTP $($MTP_SHA256.Substring(0,12))$also"
}

[System.IO.File]::WriteAllText($BUILD_STAMP, (Get-BuildHash), (New-Object System.Text.UTF8Encoding($false)))
[System.IO.File]::WriteAllText($PREPARED_MARKER, (Get-PreparedState), (New-Object System.Text.UTF8Encoding($false)))

# The intermediate files go once the prefix is in place, so a finished build leaves dist\ and the patched checkout: the
# scratch the build needed (.build: the xgrammar clone, the codec sources and their tarballs), and Zig's cache and
# staging (tensorfold\.zig-cache, tensorfold\zig-out). KEEP_WORK=1 keeps the cache, so a later rebuild is incremental
# instead of a full one.
function Get-TreeGb([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return 0.0 }
    $sum = (Get-ChildItem -LiteralPath $Path -Recurse -Force -File -ErrorAction SilentlyContinue |
        Measure-Object -Property Length -Sum).Sum
    if (-not $sum) { return 0.0 }
    return [math]::Round($sum / 1GB, 2)
}
function Clear-Work {
    $targets = @($TF_WORK, (Join-Path $TF_SRC '.zig-cache'), (Join-Path $TF_SRC 'zig-out'), (Join-Path $TF_SRC '.zig-cache-local'))
    $gb = 0.0
    foreach ($t in $targets) { $gb += Get-TreeGb $t }
    if ((Setting 'KEEP_WORK' '0') -eq '1') {
        Log ("KEEP_WORK=1: kept {0:N2} GB of intermediates starting at {1}" -f $gb, $TF_WORK)
        return
    }
    foreach ($t in $targets) {
        if (-not (Test-Path -LiteralPath $t)) { continue }
        # This build's own scratch, which it made and nothing else reads: one Directory.Delete removes the tree, where
        # Remove-Item -Recurse is a cmdlet call per entry (thousands of them across .build and Zig's cache).
        try {
            [System.IO.Directory]::Delete($t, $true)
        } catch {
            Warn "could not remove $t ($($_.Exception.Message)); delete it by hand"
        }
    }
    Log ("Intermediates removed: {0:N2} GB freed ({1}, {2}, {3}; KEEP_WORK=1 keeps them)" -f $gb, $TF_WORK,
        (Join-Path $TF_SRC '.zig-cache'), (Join-Path $TF_SRC 'zig-out'))
}
Clear-Work

Log "Done. Start the server with .\start.ps1 (port $PORT)."

$lock.Close()
