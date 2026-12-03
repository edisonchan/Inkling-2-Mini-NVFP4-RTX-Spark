# Download the upstream Inkling-2-Mini checkpoint (thinkingmachines/Inkling-2-Mini, a pinned revision) into MODEL_DIR,
# or with `drafter` the DFlash2 draft model (incoai/Inkling-2-Mini-DFlash2, a pinned revision) into DRAFTER_DIR.
# Resumable (curl -C -); the weights are checked against the hub's SHA-256 by scripts/prepare.ps1.
# -Status only reports what the folder already holds against the hub (ok / partial / stale / missing, with sizes) and
# sets the exit code: 0 everything present with the hub's size, 10 something still needs a transfer. No download,
# no directory creation. In transfer mode complete files are skipped, partial ones resumed with curl -C -, and a
# local file larger than the hub's is refetched from zero (resuming one would keep the garbage). A hub that refuses
# HEAD leaves the size unknown and the plain resumable transfer runs, which is safe either way.
# Failure handling: unexpected errors print one ERROR line (no stack dumps) and exit 1; curl missing up front is
# reported once instead of per file; a resume the server refuses (exit 33) or a transfer that dies mid-file drops
# the local copy and takes the whole file again; every finished file is re-measured against the hub size first.
# -Endpoint/-Rev let menu.ps1 pass its hub choice explicitly; with neither set the script uses HF_ENDPOINT /
# HF_REVISION from the environment (advanced use: pin a mirror plus its branch) and falls back to huggingface.co.
# Usage: scripts/fetch.ps1 [-Drafter] [DIR] [-Status] [-Rev REV] [-Endpoint URL]  |  scripts/fetch.ps1 drafter [DIR]
# Windows ships curl.exe (C:\Windows\System32\curl.exe) and it takes the same flags as Linux's, so the transfer is the
# same transfer: -C - resumes a partial file, --retry 5 rides out a dropped connection, -f fails on HTTP errors.
# Runs on Windows PowerShell 5.1 and PowerShell 7: only cmdlets and .NET calls present in both.
param(
    [Parameter(Position = 0)][string]$First,
    [Parameter(Position = 1)][string]$Second,
    [switch]$Status,
    [string]$Rev = '',
    [string]$Endpoint = ''
)

Set-Location -LiteralPath (Split-Path -Parent $PSScriptRoot)
$ErrorActionPreference = 'Stop'
trap {
    [Console]::Error.WriteLine("[fetch] ERROR: $_")
    [Console]::Error.WriteLine("[fetch] at $($_.InvocationInfo.PositionMessage)")
    exit 1
}
. (Join-Path (Split-Path -Parent $PSScriptRoot) 'scripts\config.ps1')

$curl = Join-Path $env:SystemRoot 'System32\curl.exe'
if (-not (Test-Path -LiteralPath $curl)) { $curl = 'curl.exe' }
if (-not (Get-Command $curl -ErrorAction SilentlyContinue)) {
    [Console]::Error.WriteLine('[fetch] ERROR: no curl.exe found (expected C:\Windows\System32\curl.exe or on PATH): Windows 10 and 11 ship it; check the PATH or restore the file')
    exit 1
}

$drafter = ($First -eq 'drafter')
if ($drafter) {
    $DIR = if ($Second) { $Second } else { $DRAFTER_DIR }
    $REPO = $DRAFTER_REPO
    # explicit -Rev (menu.ps1 passes the probe winner's revision; modelscope wants a branch name), else the
    # environment for advanced pinning, else this repo's own pinned commit.
    $REV = if ($Rev) { $Rev } elseif ($env:HF_REVISION) { $env:HF_REVISION } else { $DRAFTER_REV }
    $FILES = @('config.json', 'README.md', $DRAFTER_NAME)
} else {
    $DIR = if ($First) { $First } else { $MODEL_DIR }
    $REPO = Setting 'HF_REPO' 'thinkingmachines/Inkling-2-Mini'
    $REV = if ($Rev) { $Rev } elseif ($env:HF_REVISION) { $env:HF_REVISION } else { '7a67ae2314b44ef05c87fd1d4d311c58aaeb18f6' }
    $FILES = @('config.json', 'generation_config.json', 'hf_quant_config.json', 'chat_template.jinja',
        'processor_config.json', 'special_tokens_map.json', 'tokenizer.json', 'tokenizer_config.json',
        'tiktoken/tokenizer.model', 'model.safetensors.index.json', 'README.md', 'mtp.safetensors',
        'model-00001-of-00001.safetensors')
}
if (-not $REV) { [Console]::Error.WriteLine('[fetch] ERROR: empty revision for $REPO'); exit 1 }
# A .env copied from another machine can name a drive that is not here. Say so by name before curl starts writing.
$dirName = if ($drafter) { 'DRAFTER_DIR' } else { 'MODEL_DIR' }
Assert-StoragePath $dirName $DIR
$rev12 = $REV.Substring(0, [Math]::Min(12, $REV.Length))

$AUTH = @()
if ($env:HF_TOKEN) { $AUTH = @('-H', "Authorization: Bearer $($env:HF_TOKEN)") }
# The hub the files come from. .\menu.ps1 measures huggingface.co, hf-mirror.com and modelscope.cn and passes the
# winner through -Endpoint. ModelScope lays a repository out as huggingface.co does behind a models/ prefix, so the
# same URL shape works; its revision is a branch name (master).
$HUB = if ($Endpoint) { $Endpoint } else { Setting 'HF_ENDPOINT' 'https://huggingface.co' }
$HUB = $HUB.TrimEnd('/')

function Format-Bytes([long]$N) {
    if ($N -lt 0) { return '?' }
    if ($N -ge 1GB) { return ('{0:N1} GiB' -f ($N / 1GB)) }
    if ($N -ge 1MB) { return ('{0:N1} MiB' -f ($N / 1MB)) }
    if ($N -ge 1KB) { return ('{0:N1} KiB' -f ($N / 1KB)) }
    return "$N B"
}

function Get-RemoteFile([string]$Url) {
    # A HEAD through the redirects. HTTP hubs answer with status lines (the last one decides); a status-less
    # transport that still reports Content-Length (file://) counts as present. Size -1 means "no size given".
    $hdr = Get-NativeText $curl @('-sI', '-L', '-m', '20', $Url)
    if ($LASTEXITCODE -ne 0 -or -not $hdr) { return @{ State = 'unknown'; Size = -1 } }
    $status = 0
    $size = -1
    foreach ($l in ($hdr -split "`n")) {
        $l = $l.Trim()
        if ($l -match '^HTTP/\S+\s+(\d{3})') { $status = [int]$Matches[1]; $size = -1 }
        elseif ($l -match '(?i)^content-length:\s*(\d+)') { $size = [int64]$Matches[1] }
    }
    if ($status -eq 0) {
        if ($size -ge 0) { return @{ State = 'ok'; Size = $size } }
        return @{ State = 'unknown'; Size = -1 }
    }
    if ($status -lt 200 -or $status -ge 300) { return @{ State = 'missing'; Size = -1 } }
    return @{ State = 'ok'; Size = $size }
}

if ($Status) {
    $need = 0
    Log "$REPO@$rev12  ->  $DIR  [$HUB]"
    foreach ($f in $FILES) {
        $target = Join-Path $DIR ($f -replace '/', '\')
        $local = -1
        if (Test-Path -LiteralPath $target) { $local = (Get-Item -LiteralPath $target).Length }
        $remote = Get-RemoteFile "$HUB/$REPO/resolve/$REV/$f"
        if ($remote.State -eq 'unknown') {
            if ($local -ge 0) { Log ("present   {0}  {1} (hub gave no size; a transfer would verify it)" -f $f, (Format-Bytes $local)) }
            else { Log "missing   $f  (hub gave no size)"; $need++ }
            continue
        }
        if ($remote.State -eq 'missing') { Log "gone      $f  (the hub has no such file)"; $need++; continue }
        if ($local -ge 0 -and $local -eq $remote.Size) { Log ("ok        {0}  {1}" -f $f, (Format-Bytes $local)); continue }
        if ($local -gt $remote.Size) { Log ("stale     {0}  local {1} > hub {2}: would refetch" -f $f, (Format-Bytes $local), (Format-Bytes $remote.Size)) }
        elseif ($local -ge 0) { Log ("partial   {0}  {1} of {2}: would resume" -f $f, (Format-Bytes $local), (Format-Bytes $remote.Size)) }
        else { Log ("missing   {0}  {1}" -f $f, (Format-Bytes $remote.Size)) }
        $need++
    }
    if ($need -eq 0) { Log 'every file is present with the hub size'; exit 0 }
    Log "$need file(s) still need a transfer"
    exit 10
}

New-Item -ItemType Directory -Force -Path $DIR | Out-Null
$skipped = 0
foreach ($f in $FILES) {
    $target = Join-Path $DIR ($f -replace '/', '\')
    # $parent, never $dir: PowerShell names are case-insensitive, and $dir would silently become $DIR the first
    # time a file lives in a subfolder (tiktoken/tokenizer.model), dumping every later file into that subfolder.
    $parent = Split-Path -Parent $target
    if ($parent) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
    $local = -1
    if (Test-Path -LiteralPath $target) { $local = (Get-Item -LiteralPath $target).Length }
    $remote = Get-RemoteFile "$HUB/$REPO/resolve/$REV/$f"
    if ($remote.State -eq 'ok' -and $remote.Size -ge 0 -and $local -eq $remote.Size) {
        Log "$f is complete ($(Format-Bytes $local)), skipping"
        $skipped++
        continue
    }
    if ($remote.State -eq 'missing' -and $local -lt 0) { Die "could not fetch $f from $REPO@${rev12}: the hub has no such file (check the repo name, the revision and the endpoint $HUB)" }
    if ($remote.State -eq 'ok' -and $remote.Size -ge 0 -and $local -gt $remote.Size) {
        Log "$f is larger than the hub's $(Format-Bytes $remote.Size): refetching from zero"
        Remove-Item -LiteralPath $target -Force
        $local = -1
    }
    Log "fetching $f$(if ($local -ge 0) { ' (resuming from ' + (Format-Bytes $local) + ')' })"
    $url = "$HUB/$REPO/resolve/$REV/$f"
    $curlArgs = @('-fL', '--retry', '5', '--retry-delay', '5', '-C', '-') + $AUTH + @('-o', $target, $url)
    $code = Invoke-Native $curl $curlArgs
    if ($code -ne 0 -and $local -ge 0) {
        # The server refused the resume (range unsupported, exit 33) or the tail died again: the leftover bytes
        # are worthless now, so drop them and take the whole file in one go rather than give up on a partial.
        Log "${f}: resume failed (exit $code), refetching from zero"
        Remove-Item -LiteralPath $target -Force -ErrorAction SilentlyContinue
        $curlArgs = @('-fL', '--retry', '5', '--retry-delay', '5') + $AUTH + @('-o', $target, $url)
        $code = Invoke-Native $curl $curlArgs
    }
    if ($code -ne 0) { Die "could not fetch $f from $REPO@${rev12} into $target (exit $code): re-run to resume where it stopped; check free disk on $(Split-Path -Qualifier $DIR) and the network to $HUB" }
    if ($remote.State -eq 'ok' -and $remote.Size -ge 0) {
        $final = -1
        if (Test-Path -LiteralPath $target) { $final = (Get-Item -LiteralPath $target).Length }
        if ($final -ne $remote.Size) { Die "$f ended at $final bytes, the hub says $($remote.Size): re-run this script to resume the rest" }
    }
}
Log "$REPO@$rev12 is in $DIR ($skipped file(s) already complete)"
