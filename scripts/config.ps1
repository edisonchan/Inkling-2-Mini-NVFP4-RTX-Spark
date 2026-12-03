# Shared settings for start.ps1, stop.ps1 and scripts/*.ps1 on Windows 11 ARM64. These scripts serve this project
# only, so the environment they run in is made clean before anything reads it: every name this recipe owns (plus every
# TENSORFOLD_*/TF_* engine variable) is dropped first, then .\.env is loaded as the settings' source of truth. A value
# left in the shell by another project's script - another MODEL_DIR, PORT or HF_ENDPOINT - cannot leak into a start.
# The escape hatch for a deliberate one-off override is TF_KEEP_ENV=1 (in the environment before the call, or in .env),
# which skips the wipe so `$env:PORT = 9000; .\start.ps1` still works as before.
# Windows has no Docker: what the Linux scripts built as an image, these scripts build natively (Zig + nvcc + MSVC) and
# run as a process, so the image settings (IMAGE, BASE_IMAGE, CONTAINER_NAME) become the build prefix's and the process's.
# The engine builds for this machine: aarch64-windows, sm_121 (GB10 / RTX Spark N1X).
#
# -KeepEnv is for callers that already loaded this file and want their values kept (start.ps1's restart runs
# stop.ps1 -KeepEnv, which dot-sources this file again); the real stop clears everything in its finally instead.
param([switch]$KeepEnv)
$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------------------------------------------------------------
# Helpers, before any setting reads the toolchain.
# ---------------------------------------------------------------------------------------------------------------------

# A setting's value, or a default when the environment does not set it (the Linux scripts' ${NAME:-default}).
function Setting([string]$Name, $Default) {
    $v = [Environment]::GetEnvironmentVariable($Name)
    if ([string]::IsNullOrEmpty($v)) { return $Default }
    return $v
}

function Log([string]$Message) {
    $name = Split-Path -Leaf $MyInvocation.ScriptName
    if (-not $name) { $name = 'tensorfold' }
    if ([Console]::IsOutputRedirected) { Write-Host "[$name] $Message" }
    else { Write-Host "[$name]" -ForegroundColor Cyan -NoNewline; Write-Host " $Message" }
}

function Warn([string]$Message) {
    $name = Split-Path -Leaf $MyInvocation.ScriptName
    if (-not $name) { $name = 'tensorfold' }
    [Console]::Error.WriteLine("[$name] WARN: $Message")
}

function Die([string]$Message) {
    $name = Split-Path -Leaf $MyInvocation.ScriptName
    if (-not $name) { $name = 'tensorfold' }
    [Console]::Error.WriteLine("[$name] ERROR: $Message")
    exit 1
}

# A configured folder can be on a drive that is not present on this machine (a .env copied from another box, a
# removable drive that was unplugged, a UNC share that is offline). Fail early with the fix, not with a later
# "file missing" that looks like a broken download. Callers pass the variable name so the error names the line to
# edit; paths default to folders beside the project, and .env can point them anywhere else the user chooses.
function Assert-StoragePath([string]$Name, [string]$Path) {
    if ([string]::IsNullOrWhiteSpace($Path)) { Die "$Name is empty: set $Name in .env in $PROJECT_DIR" }
    $pathRoot = [System.IO.Path]::GetPathRoot($Path)
    if (-not $pathRoot) { Die "$Name=$Path is not an absolute path: set $Name in .env in $PROJECT_DIR to an absolute folder (for example D:\llm\models\Inkling-2-Mini)" }
    if (-not (Test-Path -LiteralPath $pathRoot -PathType Container)) {
        Die "$Name=$Path needs drive or share $pathRoot, which is not available. Edit .env in $PROJECT_DIR and set $Name to a folder on a drive that exists (or attach the drive / restore the share)."
    }
}

# One native command (git, zig, tar, curl), its output streamed, its exit code returned for the caller to judge.
# PowerShell 5.1 turns a native command's stderr into an error record, and with $ErrorActionPreference = 'Stop' (which
# these scripts set so a failed cmdlet stops the work) that record is terminating: `git checkout`'s "Note: switching to",
# zig's build progress and git's own error text would all end the script. This relaxes the preference for the one call;
# the tool's exit code is the contract, not PowerShell's view of its stderr.
function Invoke-Native([string]$Exe, [string[]]$NativeArgs, [switch]$Quiet) {
    $old = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    # nvcc's cl.exe repeats the same C4819 for every fatbin it compiles (CUDA's headers against a non-UTF-8 code page),
    # which buries a 141-kernel build in megabytes of identical text. The first one is shown, the rest counted.
    $c4819 = 0
    $last = ''
    $repeat = 0
    try {
        & $Exe @NativeArgs 2>&1 | ForEach-Object {
            if ($Quiet) { return }
            $line = "$_"
            if (-not $line.Trim()) { return }
            if ($line -match 'warning C4819') {
                if ($c4819 -eq 0) { Write-Host "  $line" }
                $c4819++
                return
            }
            if ($line -ceq $last) { $repeat++; return }
            if ($repeat -gt 0) { Write-Host ("  ... ({0} more like the line above)" -f $repeat); $repeat = 0 }
            Write-Host "  $line"
            $last = $line
        }
        if (-not $Quiet -and $repeat -gt 0) { Write-Host ("  ... ({0} more like the line above)" -f $repeat) }
        if (-not $Quiet -and $c4819 -gt 1) {
            Write-Host ("  ... and {0} more warning C4819 lines (CUDA's headers in this code page): suppressed" -f ($c4819 - 1))
        }
    } finally {
        $ErrorActionPreference = $old
    }
    return $LASTEXITCODE
}

# The same call when its output is what is wanted (a revision, a version line): its text, both streams merged and
# trimmed, with the preference relaxed for the one call as above.
function Get-NativeText([string]$Exe, [string[]]$NativeArgs) {
    $old = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = & $Exe @NativeArgs 2>&1 | ForEach-Object { "$_" }
    } finally {
        $ErrorActionPreference = $old
    }
    return (($out -join "`n").Trim())
}

# The Zig 0.17.0 aarch64-windows build: this machine's own path first, then PATH (docs/WINDOWS.md's setup).
function Find-Zig {
    foreach ($p in @('D:\building\zig-aarch64-windows-0.17.0\zig.exe')) {
        if (Test-Path -LiteralPath $p) { return $p }
    }
    $cmd = Get-Command zig.exe -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    return 'zig'
}

# The CUDA toolkit's nvcc: CUDA_PATH first, then PATH.
function Find-Nvcc {
    $cudaPath = [Environment]::GetEnvironmentVariable('CUDA_PATH')
    if ($cudaPath) {
        $p = Join-Path $cudaPath 'bin\nvcc.exe'
        if (Test-Path -LiteralPath $p) { return $p }
    }
    $cmd = Get-Command nvcc.exe -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    return 'nvcc.exe'
}

# vcvarsarm64.bat (native ARM64 tools) or vcvarsall.bat: nvcc's cl.exe and Zig's MSVC libc and linker. $null when VS has
# no ARM64 C++ workload, which prepare.ps1 reports before building.
function Find-Vcvars {
    $vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
    if (Test-Path -LiteralPath $vswhere) {
        $root = & $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.ARM64 -property installationPath 2>$null
        if ($root) {
            $candidate = Join-Path $root.Trim() 'VC\Auxiliary\Build\vcvarsarm64.bat'
            if (Test-Path -LiteralPath $candidate) { return $candidate }
        }
        $root = & $vswhere -latest -products * -property installationPath 2>$null
        if ($root) {
            $candidate = Join-Path $root.Trim() 'VC\Auxiliary\Build\vcvarsall.bat'
            if (Test-Path -LiteralPath $candidate) { return $candidate }
        }
    }
    return $null
}

# Every patch in application order: the base patches in patches/ first, then the Windows-specific overrides in
# patches/windows_patch/. Anchored at the repository root (scripts\config.ps1's parent).
function Get-RecipePatches {
    $root = Split-Path -Parent $PSScriptRoot
    $base = @(Get-ChildItem -LiteralPath (Join-Path $root 'patches') -Filter '*.patch' -File | Sort-Object Name)
    $win = @()
    $winDir = Join-Path (Join-Path $root 'patches') 'windows_patch'
    if (Test-Path -LiteralPath $winDir) {
        $win = @(Get-ChildItem -LiteralPath $winDir -Filter '*.patch' -File | Sort-Object Name)
    }
    return @($base + $win)
}

# The patches' digest and the toolchain's: a changed patch, patched file or toolchain rebuilds the prefix (the image's
# tf.patches label, which prepared_state and start.ps1 compare).
function Get-BuildHash {
    $root = Split-Path -Parent $PSScriptRoot
    $parts = [System.Collections.Generic.List[string]]::new()
    Get-RecipePatches | ForEach-Object {
        $parts.Add($_.Name)
        $parts.Add((Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash)
    }
    $zigHash = if (Test-Path -LiteralPath $ZIG) { (Get-FileHash -LiteralPath $ZIG -Algorithm SHA256).Hash } else { 'no-zig' }
    $nvccText = ''
    try { $nvccText = (& $NVCC --version 2>$null | Select-Object -Last 1) } catch { $nvccText = 'no-nvcc' }
    $parts.Add("$TF_REPO $TF_REF zig-$ZIG_VERSION $zigHash")
    $parts.Add("nvcc-$nvccText aarch64-windows sm-$SM xgrammar-$XGRAMMAR_TAG-$XGRAMMAR_REF native-fp-$NATIVE_FP_DECODE")
    $text = [string]::Join("`n", $parts)
    $sha = [System.Security.Cryptography.SHA256]::Create().ComputeHash([Text.Encoding]::UTF8.GetBytes($text))
    return (-join ($sha | ForEach-Object { $_.ToString('x2') })).Substring(0, 12)
}

# One stream's cache at a CONTEXT-token window. Per token: the 8 full visits' K and V (bf16: 8 x 1024 x 2 x 2 = 32,768
# bytes; fp8: 8 x 2 x (1024 + 8 scales x 4) = 16,896 bytes); the 40 sliding visits keep fixed 1,536-row rings and 48
# visits keep conv states (~0.24 GiB together a stream). The engine reported 1.24 GiB a stream at 32,768 tokens, which
# this reproduces. The DSpark head's global layer adds 4,096 bytes a token; DFlash2 a fixed 40 MiB ring a stream (5
# layers' K and V over its 2,048-position window), inside the rounding. PROVISIONAL.
function Get-KvGib([string]$ContextTokens) {
    $ctx = if ($ContextTokens) { $ContextTokens } else { $CONTEXT }
    $per = 32768
    if ($KV_DTYPE -eq 'fp8') { $per = 16896 }
    if ($ctx -notmatch '^[0-9]+$') { $ctx = $CONTEXT }
    if ($DRAFTS -eq '1' -and $DRAFTER -eq 'dspark') { $per += 4096 }
    return [int][math]::Floor(([int64]$per * [int64]$ctx + 268435456 + 1073741823) / 1073741824)
}

# Available memory (GiB) a start needs: weights, every stream's window, scratch slack and the floor. PROVISIONAL.
# Windows keeps no /proc/meminfo: this is Win32_OperatingSystem's FreePhysicalMemory, the host's share. On a unified
# GB10 the engine's own admission takes the CUDA pool (cuMemGetInfo_v2); MEM_CHECK only gates the start.
function Get-MemNeedGib([string]$ContextTokens) {
    # [int] on PARALLEL: the settings arrive as strings, and "8" * 5 is "88888" in PowerShell, not 40.
    return [int]($WEIGHTS_GIB + [int]$PARALLEL * (Get-KvGib $ContextTokens) + 4 + $MEM_FLOOR_GIB)
}

# size and last write time of the weight files (and the DFlash2 draft's): a change makes prepare.ps1 hash them again
function Get-WeightsStamp {
    $files = @((Join-Path $MODEL_DIR $SHARD_NAME), (Join-Path $MODEL_DIR $MTP_NAME))
    if ($DFLASH2 -eq 1) { $files += (Join-Path $DRAFTER_DIR $DRAFTER_NAME) }
    $out = ''
    foreach ($f in $files) {
        if (Test-Path -LiteralPath $f) {
            $i = Get-Item -LiteralPath $f
            $out += "$($i.Length) $([int64](($i.LastWriteTimeUtc - [datetime]'1970-01-01').TotalSeconds)) "
        } else { $out += 'missing ' }
    }
    return $out.TrimEnd()
}

# What the prefix holds against what it should: the executable's stamp, the weights' and the patches' (prepared_state).
function Get-PreparedState {
    $label = 'missing'
    if (Test-Path -LiteralPath $SERVER_EXE) {
        $exe = Get-Item -LiteralPath $SERVER_EXE
        $label = "$($exe.Length)-$([int64](($exe.LastWriteTimeUtc - [datetime]'1970-01-01').TotalSeconds))"
    }
    return "model=$MODEL_DIR $(Get-WeightsStamp)image=$label patches=$(Get-BuildHash)"
}

# Free memory in GiB, as MemAvailable was on Linux: the pool the engine allocates from. A unified GB10 splits its 128 GB,
# and Win32_OperatingSystem sees only Windows' share (30 GiB of it here) while the weights, the caches and the CUDA
# context all come out of the GPU pool cuMemGetInfo_v2 reports (96 GiB here). So the GPU's free memory is what to compare
# against; the host's is the fallback for a machine whose driver does not answer.
function Get-AvailableGib {
    $free = & nvidia-smi.exe --query-gpu=memory.free --format=csv,noheader,nounits 2>$null | Select-Object -First 1
    if ($free -and ([string]$free).Trim() -match '^[0-9]+$') { return [int][math]::Floor([int]([string]$free).Trim() / 1024) }
    $os = Get-CimInstance -ClassName Win32_OperatingSystem
    return [int][math]::Floor($os.FreePhysicalMemory / 1MB)
}

# This recipe's directory, whatever the caller's working directory: tensorfold\, dist\ and .build\ live inside it, and so
# does this .env.
$PROJECT_DIR = Split-Path -Parent $PSScriptRoot

# Drop every environment variable this recipe owns, so a value left in the shell by another project's script (a
# different MODEL_DIR, PORT, HF_ENDPOINT, ...) cannot be picked up here. It clears only names on this recipe's list
# plus the engine's own prefixes (TENSORFOLD_*, TF_INKLING2_*, ...); system variables (PATH's own entries, TEMP,
# LOCALAPPDATA, SystemRoot, ...) are never touched, only the dist\native\lib PATH entry this file prepends is unwound.
# stop.ps1 calls it in its finally (a real stop leaves nothing behind); the session setup below calls it before .env
# is read, so every script starts from a clean environment.
function Clear-TfEnvironment {
    $names = @(
        'CODECS_DIR','CONTAINER_NAME','CONTEXT','CUDA_URL','DRAFTER','DRAFTER_DIR','DRAFTER_FETCH',
        'DRAFTER_REPO','DRAFTER_REV','DRAFTER_SHA256','DRAFTS','DRY_RUN','FOREGROUND','HF_ENDPOINT','HF_REPO',
        'HF_REVISION','HF_TOKEN','HOST','IMAGE_FREE_GB','KEEP_WORK','KERNEL_CACHE','KV_DTYPE','LIBJPEG_TURBO_VERSION',
        'LIBWEBP_VERSION','LOG_DIR','MAX_TOKENS','MEM_CHECK','MEM_FLOOR_GIB','MEM_NEED_GIB','MODEL_DIR',
        'MODEL_FETCH','MODEL_LABEL','MTP_SHA256','NATIVE_FP_DECODE','NVCC','PARALLEL','PORT','PREPARE','PYTHON',
        'REASONING_EFFORT','SERVED_NAME','SHARD_SHA256','SM','STATE_DIR','STOP_TIMEOUT','TEMPERATURE',
        'TF_PREFIX','TF_REF','TF_REPO','TF_SRC','TF_WORK','THINKING','TOP_K','TOP_P','VCVARS','VISION',
        'VISION_IMAGE_TOKENS','VISION_MAX_IMAGES','VISION_TURBOJPEG_URL','VISION_URLS','VISION_WEBP_URL',
        'VS_BUILD_TOOLS_URL','WAIT_TIMEOUT','WEIGHTS_GIB','XGRAMMAR_REPO','ZIG','ZIG_URL','ZIG_VERSION',
        'CUDA_CACHE_PATH','TENSORFOLD_MEMORY_RESERVE_GIB','TF_INKLING2_ATTN_FP8','TF_INKLING2_ATTN_FP8_TC',
        'TF_INKLING2_PREFILL_TC','TF_REASONING_FIELD'
    )
    # The engine forwards these by prefix (start.ps1's Get-EngineEnvNames): drop them all, not just today's names.
    $enginePattern = '^(TENSORFOLD|TF_INKLING2|TF_NVFP4|TF_REASONING|TF_TOOL_CALL)_[A-Z0-9_]+$|^TF_KPROF(_[A-Z0-9_]+)?$'
    $extra = @()
    try {
        $extra = @(Get-ChildItem Env: -ErrorAction Stop | Where-Object { $_.Name -match $enginePattern } |
            ForEach-Object { $_.Name })
    } catch {
        # PowerShell's Env: provider is case-insensitive and refuses a block holding both HTTPS_PROXY and https_proxy;
        # cmd.exe reads the same block as it is, as start.ps1's Get-EngineEnvNames does.
        foreach ($line in (& cmd.exe /c set)) {
            $i = ([string]$line).IndexOf('=')
            if ($i -le 0) { continue }
            $n = ([string]$line).Substring(0, $i)
            if ($n -match $enginePattern) { $extra += $n }
        }
    }
    foreach ($name in @($names + $extra | Sort-Object -Unique)) {
        if ($name -eq 'TF_KEEP_ENV') { continue }   # the escape hatch is read before the wipe; keep it readable
        Remove-Item -Path "Env:$name" -ErrorAction SilentlyContinue
    }
    # config.ps1 prepends the prefix's lib dir to PATH (the DLLs load through PATH); unwind that prefix, both the one
    # the environment names and the project default (at wipe time TF_PREFIX may or may not be set yet).
    $prefixes = @()
    $tfp = [Environment]::GetEnvironmentVariable('TF_PREFIX')
    if ($tfp) { $prefixes += $tfp }
    $prefixes += (Join-Path $PROJECT_DIR 'dist')
    foreach ($p in ($prefixes | Sort-Object -Unique)) {
        $lib = (Join-Path $p 'native\lib').TrimEnd('\')
        $parts = @($env:Path -split ';' | Where-Object { $_.TrimEnd('\') -ne $lib })
        $env:Path = ($parts -join ';')
    }
}

# The session setup: wipe first, then read .env (below) as the settings' source of truth. -KeepEnv is passed by
# start.ps1's restart when it calls stop.ps1 -KeepEnv: that stop reuses the settings the start already loaded.
# TF_KEEP_ENV=1 (environment or .env) is the deliberate override hatch: it skips the wipe so
# `$env:PORT = 9000; .\start.ps1` behaves the way it always did.
$keepSession = [bool]$KeepEnv
if (-not $keepSession -and ([Environment]::GetEnvironmentVariable('TF_KEEP_ENV')) -eq '1') { $keepSession = $true }
$envFile = Join-Path $PROJECT_DIR '.env'
if (-not $keepSession -and (Test-Path -LiteralPath $envFile)) {
    foreach ($line in (Get-Content -LiteralPath $envFile)) {
        if ($line -match '^\s*(?:export\s+)?TF_KEEP_ENV\s*=\s*"1"\s*(#.*)?$') { $keepSession = $true; break }
        if ($line -match "^\s*(?:export\s+)?TF_KEEP_ENV\s*=\s*'1'\s*(#.*)?$") { $keepSession = $true; break }
        if ($line -match '^\s*(?:export\s+)?TF_KEEP_ENV\s*=\s*1\s*(#.*)?$') { $keepSession = $true; break }
    }
}
if (-not $KeepEnv) {
    if ($keepSession) { Log 'TF_KEEP_ENV=1: keeping this shell environment instead of starting clean' }
    else { Clear-TfEnvironment }
}

# .env: KEY=value lines, quotes optional, `#` comments, exported only when the environment does not already set the name
if (Test-Path -LiteralPath $envFile) {
    foreach ($line in (Get-Content -LiteralPath $envFile)) {
        if ($line -notmatch '^\s*(export\s+)?([A-Za-z_][A-Za-z0-9_]*)=(.*)$') { continue }
        $key = $Matches[2]
        $value = $Matches[3]
        if ($value -match '^"([^"]*)"\s*(#.*)?$' -or $value -match "^'([^']*)'\s*(#.*)?$") {
            $value = $Matches[1]
        } else {
            $value = ($value -split '#', 2)[0].TrimEnd()
        }
        if (-not (Test-Path "Env:$key")) { Set-Item -Path "Env:$key" -Value $value }
    }
}

# ---------------------------------------------------------------------------------------------------------------------
# The checkpoint
# ---------------------------------------------------------------------------------------------------------------------

# The checkpoint, read in place (the Linux recipe mounted it read-only at /models/ink). Default: a models\ folder
# beside this project directory (D:\llm\models on a standard install), never inside the user profile. Upstream
# thinkingmachines/Inkling-2-Mini at a pinned revision, fetched into MODEL_DIR by scripts/fetch.ps1 when missing.
# SHARD_SHA256 is the target shard's (the hub's LFS SHA-256); the MTP module shares it byte-identically.
$MODEL_DIR = Setting 'MODEL_DIR' (Join-Path (Split-Path -Parent $PROJECT_DIR) 'models\Inkling-2-Mini')
$MODEL_LABEL = Setting 'MODEL_LABEL' 'Inkling-2-Mini'
$SHARD_SHA256 = Setting 'SHARD_SHA256' '65e60f51aa1284d4fb022584908c315270334d991828bb774af60584523539d1'
# scripts/prepare.ps1 runs scripts/fetch.ps1 when the folder is incomplete
$MODEL_FETCH = Setting 'MODEL_FETCH' '1'
$SHARD_NAME = 'model-00001-of-00001.safetensors'
$MTP_NAME = 'mtp.safetensors'
$MTP_SHA256 = Setting 'MTP_SHA256' '7c3b651317f01f73bcf4e1dceba66ef8b7e1a1eac6bc171e882e690a4b10a1d2'
$QUANT_LABEL = 'ModelOpt NVFP4 experts, MXFP8 layers 20-23, bf16 MTP'
$CKPT_GIB = 20

# ---------------------------------------------------------------------------------------------------------------------
# The engine and its toolchain
# ---------------------------------------------------------------------------------------------------------------------

# The engine: TensorFold's Zig engine at Jurgen Schmied's Inkling 2 Mini CUDA head (TensorFold PR #4441, "C4"), plus this
# recipe's patches/*.patch. The commit is reachable as refs/pull/4441/head on ashhart/TensorFold and as the branch
# inkling2-mini-c4 on jschmied/TensorFold; the fork is fetched because a PR ref is not a branch.
$TF_REPO = Setting 'TF_REPO' 'https://github.com/jschmied/TensorFold.git'
# PR #4441 head (C4), on main 1587c8caee
$TF_REF = Setting 'TF_REF' 'dc2ca8a1785df6ee5c8489ee7cd18e29cf7b4568'
$ZIG_VERSION = Setting 'ZIG_VERSION' '0.17.0'
# -Dnative-fp-decode needs PTX ISA 9.2's native FP4/FP8 cvt: nvcc 13.2 or later (13.4 is this machine's).
$CUDA_MIN = '13.2'
# libtfgrammar.dll (xgrammar: structured output, required tool calls) is built from the patched tree over xgrammar at
# TensorFold's pinned release, checked by commit. Patch 0013 turns xgrammar's own compile cache off (a v0.2.8 bug).
$XGRAMMAR_REPO = Setting 'XGRAMMAR_REPO' 'https://github.com/mlc-ai/xgrammar'
$XGRAMMAR_TAG = 'v0.2.8'
$XGRAMMAR_REF = '97787376faee5ed8466cfad57c99855e4ce2f6aa'
# -Dnative-fp-decode: the FP4/FP8 expert and projection kernels (qmmf, prompt16, fp8_experts) decode their codes
# with PTX ISA 9.2's native cvt instructions on sm_121a (nvcc 13.2+). NATIVE_FP_DECODE=0 builds the generic decode.
$NATIVE_FP_DECODE = Setting 'NATIVE_FP_DECODE' '1'
$TF_TAG = "c4-$($TF_REF.Substring(0,7))"

# The Windows toolchain, in place: the Linux image downloaded Zig and the CUDA toolkit inside the container, Windows
# uses the machine's (docs/WINDOWS.md). ZIG is version-checked against .zig-version before any build.
$ZIG = Setting 'ZIG' (Find-Zig)
$NVCC = Setting 'NVCC' (Find-Nvcc)
# vcvarsarm64.bat or vcvarsall.bat: nvcc's cl.exe and Zig's MSVC libc and linker. '' means "already in this shell".
$VCVARS = Setting 'VCVARS' (Find-Vcvars)
# The GPU's compute capability, as -Dsm spells it: 121 is this machine (GB10 / RTX Spark N1X).
$SM = Setting 'SM' '121'

# The build tree, in place of the image, all of it inside this project: the patched TensorFold checkout in tensorfold\,
# the installed prefix in dist\ (native\bin\tensorfold-native.exe, native\lib\tfgrammar.dll, as the Linux image's
# /opt/tensorfold held them), and the scratch the build needs in .build\ (xgrammar, the codec sources), which
# scripts/prepare.ps1 removes once the build is done (KEEP_WORK=1 keeps it).
$TF_SRC = Setting 'TF_SRC' (Join-Path $PROJECT_DIR 'tensorfold')
$TF_PREFIX = Setting 'TF_PREFIX' (Join-Path $PROJECT_DIR 'dist')
$TF_WORK = Setting 'TF_WORK' (Join-Path $PROJECT_DIR '.build')
$SERVER_EXE = Join-Path $TF_PREFIX 'native\bin\tensorfold-native.exe'
$SERVER_LIB = Join-Path $TF_PREFIX 'native\lib'
# The digest the prefix was built with, so a changed patches/ rebuilds it (the image's tf.patches label).
$BUILD_STAMP = Join-Path $TF_PREFIX 'native\build-stamp.txt'

# ---------------------------------------------------------------------------------------------------------------------
# The process that replaces the container, and what it serves
# ---------------------------------------------------------------------------------------------------------------------

$CONTAINER_NAME = Setting 'CONTAINER_NAME' 'inkling2-mini-tf'
$SERVED_NAME = Setting 'SERVED_NAME' $MODEL_LABEL
$BIND_HOST = Setting 'HOST' '0.0.0.0'
$PORT = Setting 'PORT' '8888'
$CONTEXT = Setting 'CONTEXT' '262144'
# 4 full windows at fp8 KV. (The upstream kit's vLLM command leaves its KV cache at "auto", bf16:
# KV_DTYPE=bf16 PARALLEL=2 serves that; fp8 is this deployment's choice.)
$PARALLEL = Setting 'PARALLEL' '4'
$MAX_TOKENS = Setting 'MAX_TOKENS' '32768'
# DRAFTS=1 drafts with DRAFTER; 0 passes --no-drafts.
$DRAFTS = Setting 'DRAFTS' '1'
# DRAFTER=dflash2 (default): incoai/Inkling-2-Mini-DFlash2 (Apache-2.0), a block-diffusion draft model at a pinned
# revision, fetched into DRAFTER_DIR by scripts/fetch.ps1 and SHA-256 checked, read in place.
# DRAFTER=dspark: the checkpoint's own DSpark head (mtp.safetensors), as before.
$DRAFTER = Setting 'DRAFTER' 'dflash2'
if ($DRAFTER -notmatch '^(dflash2|dspark)$') { Die "DRAFTER is dflash2 or dspark, not $DRAFTER" }
$DRAFTER_DIR = Setting 'DRAFTER_DIR' (Join-Path (Split-Path -Parent $PROJECT_DIR) 'models\Inkling-2-Mini-DFlash2')
$DRAFTER_REPO = Setting 'DRAFTER_REPO' 'incoai/Inkling-2-Mini-DFlash2'
$DRAFTER_REV = Setting 'DRAFTER_REV' '4f9088ea66c21f2b99ed657d1941c306b03e84d2'
$DRAFTER_NAME = 'model.safetensors'
$DRAFTER_SHA256 = Setting 'DRAFTER_SHA256' '217980ab00d116693fa5946df7bbfd967caf5fac1f529afd541fbd470ddb54ee'
# scripts/prepare.ps1 runs scripts/fetch.ps1 drafter when the folder is incomplete
$DRAFTER_FETCH = Setting 'DRAFTER_FETCH' '1'
$DFLASH2 = 0
if ($DRAFTS -eq '1' -and $DRAFTER -eq 'dflash2') { $DFLASH2 = 1 }
# What loading takes of available memory: the engine reported "model 22.82 GiB" with no drafter (2026-11-22). The DSpark
# drafter adds its 0.6 GiB of weights, a 0.1 GiB folded head and its scratch; DFlash2 1.67 GiB (FP8 layers, an NVFP4
# target head copy, the selector's codebooks and scratch; "model 26.18 GiB" with 4 streams of 32k and an FP8 head,
# 2026-11-24); the vision tower (VISION=1) 0.6 GiB. PROVISIONAL.
if ($DFLASH2 -eq 1) { $WEIGHTS_GIB = [int](Setting 'WEIGHTS_GIB' '27') } else { $WEIGHTS_GIB = [int](Setting 'WEIGHTS_GIB' '25') }

function Get-DraftsLabel {
    if ($DRAFTS -ne '1') { return 'off' }
    if ($DRAFTER -eq 'dflash2') { return 'DFlash2' }
    return 'DSpark'
}

# VISION=1 loads the checkpoint's inkling2_vision tower (--vision, ~0.6 GiB of bf16 weights) for image inputs (PNG,
# JPEG, WebP). VISION_URLS=1 also lets image_url fetch http(s) URLs (data: URLs always work). VISION_MAX_IMAGES and
# VISION_IMAGE_TOKENS (an image's token budget, engine default 4096) are passed when set.
$VISION = Setting 'VISION' '1'
$VISION_URLS = Setting 'VISION_URLS' '0'
$VISION_MAX_IMAGES = Setting 'VISION_MAX_IMAGES' ''
$VISION_IMAGE_TOKENS = Setting 'VISION_IMAGE_TOKENS' ''
# The chat template's reasoning_effort: none, minimal, low, medium, high (its default, 0.9), xhigh, max, or a number in
# [0, 0.99]. "none" still reasons a little (the model card: minimum effort does not fully disable reasoning).
$THINKING = Setting 'THINKING' '1'
$REASONING_EFFORT = Setting 'REASONING_EFFORT' ''
# generation_config.json: do_sample, temperature 1.0; the card names no top_p or top_k.
$TEMPERATURE = Setting 'TEMPERATURE' '1.0'
$TOP_P = Setting 'TOP_P' '1.0'
$TOP_K = Setting 'TOP_K' '0'
if (-not (Test-Path Env:TENSORFOLD_MEMORY_RESERVE_GIB)) { $env:TENSORFOLD_MEMORY_RESERVE_GIB = '9' }

# The target's attention caches: bf16 (exact) or fp8 (`--kv-cache fp8`: e4m3 codes with a scale a position and key head,
# about half the bytes; lossy, so a reply can differ from the bf16 one). The drafter's own caches stay bf16.
$KV_DTYPE = Setting 'KV_DTYPE' 'fp8'
# FP8 attention projections (patch 0012; lossy, the engine's default is off): half the attention weight bytes, decode
# about +22% at one stream. Teacher-forced top-1 agreement with bf16 98.26% (fp8 KV alone 98.52%).
# TF_INKLING2_ATTN_FP8=0 serves the exact bf16 projections.
if (-not (Test-Path Env:TF_INKLING2_ATTN_FP8)) { $env:TF_INKLING2_ATTN_FP8 = '1' }
# Tensor-core prefill experts (patch 0015; lossy, the engine's default is off): prompt rows are quantized once a layer
# to NVFP4 (layers 0-19) or MXFP8 (20-23) for block-scaled MMA. Prefill +5% at 8k to +41% at 120k tokens; a 734-problem
# accuracy set scored 732 either way, teacher-forced top-1 agreement with the exact path 96.3%.
# TF_INKLING2_PREFILL_TC=0 serves the exact bf16 prefill.
if (-not (Test-Path Env:TF_INKLING2_PREFILL_TC)) { $env:TF_INKLING2_PREFILL_TC = '1' }
# FP8 tensor-core prompt attention projections (patch 0023; lossy, the engine's default is off): prompt activations
# are quantized per-row to e4m3 for native FP8 MMA (decode stays BF16). Adds +5-8% prefill; teacher-forced top-1
# agreement with exact bf16 96.18%, qeval easy 240/240 & hard 239/240 parity, 200k needle 3/3 pass.
# TF_INKLING2_ATTN_FP8_TC=0 serves exact BF16-activation prompt attention projections.
if (-not (Test-Path Env:TF_INKLING2_ATTN_FP8_TC)) { $env:TF_INKLING2_ATTN_FP8_TC = '1' }
# The upstream kit's vLLM serves reasoning in a `reasoning` field (its inkling reasoning parser); TensorFold names it
# reasoning_content. TF_REASONING_FIELD (reasoning_content, reasoning or both) overrides the engine's default.

$MEM_NEED_GIB = Setting 'MEM_NEED_GIB' ''
$MEM_FLOOR_GIB = [int](Setting 'MEM_FLOOR_GIB' $env:TENSORFOLD_MEMORY_RESERVE_GIB)

# Runtime state, archived logs and the JIT/cubin cache all live in work\ inside this project -- the whole install
# is portable and no part of it writes into the user profile.
$KERNEL_CACHE = Setting 'KERNEL_CACHE' (Join-Path $PROJECT_DIR 'work\cache')
$STATE_DIR = Setting 'STATE_DIR' (Join-Path $PROJECT_DIR 'work\state')
$LOG_DIR = Setting 'LOG_DIR' (Join-Path $PROJECT_DIR 'work\logs')
$IMAGE_FREE_GB = [int](Setting 'IMAGE_FREE_GB' '40')
$PREPARED_MARKER = Join-Path $STATE_DIR 'prepared'
$VERIFIED_MARKER = Join-Path $STATE_DIR 'verified'
$PID_FILE = Join-Path $STATE_DIR 'server.pid'
$START_LOCK = Join-Path $STATE_DIR 'start.lock'
$PREPARE_LOCK = Join-Path $STATE_DIR 'prepare.lock'

# The engine's JIT and cubin cache, one directory a patch digest, as the image mounted "$KERNEL_CACHE/$KCACHE" at /cache:
# a rebuild against other patches starts its own cache instead of mixing cubins.
if (-not (Test-Path Env:CUDA_CACHE_PATH)) { $env:CUDA_CACHE_PATH = (Join-Path $KERNEL_CACHE (Get-BuildHash)) }

# The prefix's lib held what the Linux loader found through rpath ($ORIGIN/../lib); Windows' loader searches PATH, so the
# prefix's lib joins it in this shell and reaches the server as its child (tfgrammar.dll, turbojpeg.dll, webpdecoder.dll).
if (Test-Path -LiteralPath $SERVER_LIB) {
    $lib = (Get-Item -LiteralPath $SERVER_LIB).FullName
    if (($env:Path -split ';' -replace '\\+$', '') -notcontains $lib) { $env:Path = "$lib;$env:Path" }
    # The codec decoders load through the restricted loader (LOAD_LIBRARY_SEARCH_APPLICATION_DIR | SYSTEM32), which does
    # not read PATH; their env vars name the files, as the sonames beside the server were found through rpath.
    foreach ($pair in @(@('TENSORFOLD_LIBTURBOJPEG', 'turbojpeg.dll'), @('TENSORFOLD_LIBWEBP', 'webpdecoder.dll'))) {
        $dll = Join-Path $SERVER_LIB $pair[1]
        if ((-not (Test-Path "Env:$($pair[0])")) -and (Test-Path -LiteralPath $dll)) {
            Set-Item -Path "Env:$($pair[0])" -Value (Get-Item -LiteralPath $dll).FullName
        }
    }
}

# (Session hygiene, Clear-TfEnvironment and the wipe-then-read-.env setup live above, right after $PROJECT_DIR:
# the wipe has to run before any Setting() or .env read, and before Find-Zig/Find-Nvcc consult the environment.)
