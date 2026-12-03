# Serve Inkling-2-Mini with TensorFold's Zig engine on one RTX Spark, natively on Windows 11 ARM64: launches
# tensorfold-native serve on port 8888 with the DFlash2 draft
# model (incoai/Inkling-2-Mini-DFlash2; DRAFTER=dspark: the checkpoint's own DSpark head), waits until the OpenAI API
# answers, then runs a smoke test. Stop it with .\stop.ps1.
#
# This script only starts the server. It never builds, patches, fetches weights or reinstalls anything; those live in
# .\menu.ps1 (Build, Fetch, Deps). A start whose binary or checkpoint is missing says so and exits.
#
# Usage: .\start.ps1 [restart] [extra tensorfold-native serve flags]
#   .\start.ps1                         # up to 4 requests at once, a 262,144-token window, DFlash2 drafts
#   .\start.ps1 restart                 # stop, then start again; the new arguments are checked before stopping
#   .\start.ps1 restart --parallel 2 --context 131072
#   $env:CONTEXT=131072; .\start.ps1 restart  # a shorter window leaves memory for more streams or the prompt cache
#   $env:DRAFTS=0; .\start.ps1 restart        # no drafter (--no-drafts)
#   $env:DRAFTER='dspark'; .\start.ps1 restart # the checkpoint's own DSpark head instead of DFlash2
#   $env:VISION=0; .\start.ps1 restart        # text only: no vision tower (saves ~0.6 GiB)
#   $env:DRY_RUN=1; .\start.ps1               # print the command and exit
# Extra arguments go to tensorfold-native serve after the defaults, so they win.
# Settings, from the environment or .\.env (scripts/config.ps1):
#   serving  CONTEXT, PARALLEL, MAX_TOKENS, THINKING, REASONING_EFFORT, DRAFTS, DRAFTER, VISION, VISION_URLS,
#            VISION_MAX_IMAGES, VISION_IMAGE_TOKENS, TEMPERATURE, TOP_P, TOP_K, SERVED_NAME, HOST, PORT
#   files    MODEL_DIR, DRAFTER_DIR, KERNEL_CACHE, STATE_DIR
#   setup    FOREGROUND=1, WAIT_TIMEOUT, DRY_RUN=1, MEM_NEED_GIB, MEM_CHECK=0
#   engine   every TENSORFOLD_*, TF_INKLING2_*, TF_NVFP4_*, TF_REASONING_*, TF_TOOL_CALL_* and TF_KPROF* variable in the
#            environment reaches the server (the server is a child of this shell)
param(
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$ExtraArgs
)

$ErrorActionPreference = 'Stop'
Set-Location -LiteralPath $PSScriptRoot
. (Join-Path $PSScriptRoot 'scripts\config.ps1')
. (Join-Path $PSScriptRoot 'scripts\winproc.ps1')
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }

function Show-Usage {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -Skip 1 | ForEach-Object {
        if ($_ -notmatch '^#') { return }
        $_ -replace '^# ?', ''
    } | Out-String | Write-Host
}

$WAIT_TIMEOUT = [int](Setting 'WAIT_TIMEOUT' '1800')
$MODE = 'start'
$userArgs = @()
if ($ExtraArgs.Count -gt 0) {
    if ($ExtraArgs[0] -eq 'restart') { $MODE = 'restart'; $userArgs = @($ExtraArgs | Select-Object -Skip 1) }
    elseif ($ExtraArgs[0] -eq 'help') { Show-Usage; exit 0 }
    else { $userArgs = $ExtraArgs }
}
foreach ($a in $userArgs) { if ($a -eq '-h' -or $a -eq '--help') { Show-Usage; exit 0 } }

if ($CONTEXT -notmatch '^[1-9][0-9]*$' -or [int64]$CONTEXT -gt 1048576) { Die "CONTEXT is a token count up to 1048576 (the model's window), not $CONTEXT" }
if ($PARALLEL -notmatch '^([1-9]|1[0-6])$') { Die "PARALLEL is 1 to 16, not $PARALLEL" }
if ($MAX_TOKENS -notmatch '^[1-9][0-9]*$') { Die "MAX_TOKENS is a token count, not $MAX_TOKENS" }
foreach ($v in @('THINKING', 'DRAFTS', 'VISION', 'VISION_URLS')) {
    $val = (Get-Variable -Name $v -ValueOnly)
    if ($val -notmatch '^[01]$') { Die "$v is 0 or 1, not $val" }
}
if ($REASONING_EFFORT -and $REASONING_EFFORT -notmatch '^(none|minimal|low|medium|high|xhigh|max|0(\.[0-9]+)?)$') {
    Die "REASONING_EFFORT is none, minimal, low, medium, high, xhigh, max or a number in [0, 0.99], not $REASONING_EFFORT"
}
$DRY = 0
if ((Setting 'DRY_RUN' '0') -eq '1') { $DRY = 1 }

$SERVE_ARGS = [System.Collections.Generic.List[string]]::new()
foreach ($pair in @(@('--context', $CONTEXT), @('--parallel', $PARALLEL), @('--max-tokens', $MAX_TOKENS),
        @('--temperature', $TEMPERATURE), @('--top-p', $TOP_P), @('--top-k', $TOP_K))) {
    $SERVE_ARGS.Add($pair[0]); $SERVE_ARGS.Add($pair[1])
}
if ($THINKING -eq '1') { $SERVE_ARGS.Add('--thinking') } else { $SERVE_ARGS.Add('--no-thinking') }
if ($REASONING_EFFORT) { $SERVE_ARGS.Add('--reasoning-effort'); $SERVE_ARGS.Add($REASONING_EFFORT) }
if ($DRAFTS -ne '1') { $SERVE_ARGS.Add('--no-drafts') }
elseif ($DRAFTER -eq 'dflash2') { $SERVE_ARGS.Add('--drafter'); $SERVE_ARGS.Add($DRAFTER_DIR) }
else { $SERVE_ARGS.Add('--drafter'); $SERVE_ARGS.Add($MODEL_DIR) }
if ($VISION -eq '1') {
    $SERVE_ARGS.Add('--vision')
    if ($VISION_URLS -eq '1') { $SERVE_ARGS.Add('--vision-urls') }
    if ($VISION_MAX_IMAGES) { $SERVE_ARGS.Add('--vision-max-images'); $SERVE_ARGS.Add($VISION_MAX_IMAGES) }
    if ($VISION_IMAGE_TOKENS) { $SERVE_ARGS.Add('--vision-image-tokens'); $SERVE_ARGS.Add($VISION_IMAGE_TOKENS) }
}
if ($KV_DTYPE -notmatch '^(bf16|fp8)$') { Die "KV_DTYPE is bf16 or fp8, not $KV_DTYPE" }
if ($KV_DTYPE -ne 'bf16') { $SERVE_ARGS.Add('--kv-cache'); $SERVE_ARGS.Add($KV_DTYPE) }

# The last value a flag carries: the defaults first, the user's arguments last (so they win), as bash's arg_value did.
function Get-ArgValue([string]$Flag) {
    $all = @($SERVE_ARGS) + @($userArgs)
    $value = ''
    for ($i = 0; $i -lt $all.Count; $i++) {
        if ($all[$i] -eq $Flag) { $value = if ($i + 1 -lt $all.Count) { $all[$i + 1] } else { '' } }
        elseif ($all[$i].StartsWith("$Flag=")) { $value = $all[$i].Substring($Flag.Length + 1) }
    }
    return $value
}

$API_HOST = $BIND_HOST
if ($BIND_HOST -eq '0.0.0.0' -or $BIND_HOST -eq '::') { $API_HOST = '127.0.0.1' }
if ($API_HOST -match ':') { $API_HOST = "[$API_HOST]" }
$URL = "http://${API_HOST}:$PORT"

# The running server, by the PID file the launch writes and the process behind it. The process counts as this
# project's server only when it runs this project's executable: a pid reused by another project's
# tensorfold-native.exe (every TensorFold recipe's server has the same name) must not read as "already running".
function Get-ServerProcess {
    if (-not (Test-Path -LiteralPath $PID_FILE)) { return $null }
    $text = ''
    try { $text = (Get-Content -LiteralPath $PID_FILE -Raw).Trim() } catch { return $null }
    if ($text -notmatch '^[0-9]+$') { return $null }
    $proc = Get-Process -Id ([int]$text) -ErrorAction SilentlyContinue
    if (-not $proc) { return $null }
    if ($proc.ProcessName -ne [System.IO.Path]::GetFileNameWithoutExtension($SERVER_EXE)) { return $null }
    $exeFull = $null
    try { if (Test-Path -LiteralPath $SERVER_EXE) { $exeFull = (Get-Item -LiteralPath $SERVER_EXE).FullName } } catch { }
    if ($exeFull) {
        $p = $null
        try { $p = $proc.Path } catch { $p = $null }
        if ($p -and ($p -ine $exeFull)) { return $null }
    }
    return $proc
}
function Test-Running { return ($null -ne (Get-ServerProcess)) }

function Get-ServedName {
    try {
        $r = Invoke-RestMethod -Uri "$URL/v1/models" -TimeoutSec 5 -ErrorAction Stop
        return $r.data[0].id
    } catch { return $null }
}

# Windows' quoting for CreateProcess lives in scripts/winproc.ps1 (Join-Args), whose CreateProcess launch also sidesteps
# Start-Process's refusal of an environment holding both HTTPS_PROXY and https_proxy.

$ESC = [char]27
$B = ''; $M = ''; $G = ''; $D = ''; $R = ''
if (-not [Console]::IsOutputRedirected) {
    $B = "$ESC[1m"; $M = "$ESC[1;35m"; $G = "$ESC[1;32m"; $D = "$ESC[2m"; $R = "$ESC[0m"
}
. (Join-Path $PSScriptRoot 'scripts\banner.ps1')
Write-Host ''
Banner
Write-Host "`n$M  Mia's TensorFold Start Script$R"
Write-Host "$D  $MODEL_LABEL · $(Get-ArgValue '--parallel') at once · $(Get-ArgValue '--context')-token window · $KV_DTYPE KV · drafts $(Get-DraftsLabel) · port $PORT$R`n"
$STEPS = 5
function Step([int]$N, [string]$Text) { Write-Host "$M[$N/$STEPS]$R $B$Text$R" }

# The lock: one start.ps1 at a time (bash's flock -n on start.lock).
New-Item -ItemType Directory -Force -Path $KERNEL_CACHE, $STATE_DIR, $LOG_DIR | Out-Null
try {
    $startLock = [System.IO.File]::Open($START_LOCK, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
} catch {
    Die "another ./start.ps1 is already running; wait for it to finish"
}
if ($DRY -eq 1) { Log "DRY_RUN=1: printing the command; nothing is stopped or started" }

if ($DRY -eq 0 -and $MODE -eq 'start' -and (Test-Running)) {
    $served = Get-ServedName
    if (-not $served) { $served = 'not answering yet' }
    Log "$CONTAINER_NAME is already running (model: $served, port $PORT): nothing to do."
    Log "Use .\start.ps1 restart to restart it, or .\stop.ps1 to stop it."
    exit 0
}

Step 1 "Files: server and checkpoint"
# Check the storage roots before the file tests below: a D: that no longer exists is a config problem, not a
# missing checkpoint. The error names the .env line to change and accepts any drive or folder the user picks.
Assert-StoragePath 'MODEL_DIR' $MODEL_DIR
Assert-StoragePath 'DRAFTER_DIR' $DRAFTER_DIR
Assert-StoragePath 'STATE_DIR' $STATE_DIR
Assert-StoragePath 'LOG_DIR' $LOG_DIR
Assert-StoragePath 'KERNEL_CACHE' $KERNEL_CACHE
# Nothing here builds, patches or rewrites the tree. prepare.ps1 used to run from this step whenever the patch digest
# moved, and it resets the working tree with git checkout -- which silently erased whatever was being worked on. A
# start now assumes .\menu.ps1 has already built and fetched, and just says what is missing.
function Missing([string]$What) { if ($DRY -eq 1) { Warn $What } else { Die $What } }

$haveServer = 1
if (-not (Test-Path -LiteralPath $SERVER_EXE)) {
    $haveServer = 0
    Missing "server $SERVER_EXE missing: run .\menu.ps1 and pick Build"
}
if ($haveServer -eq 1) {
    if (-not (Test-Path -LiteralPath (Join-Path $SERVER_LIB 'tfgrammar.dll'))) {
        Warn "no tfgrammar.dll in ${SERVER_LIB}: structured output and required tool calls answer HTTP 400 (.\menu.ps1, Build)"
    }
}
if (-not (Test-Path -LiteralPath (Join-Path $MODEL_DIR 'config.json')) -or -not (Test-Path -LiteralPath (Join-Path $MODEL_DIR $MTP_NAME))) {
    Missing "$MODEL_DIR holds no Inkling-2-Mini checkpoint (config.json, $MTP_NAME): set MODEL_DIR, or fetch it from .\menu.ps1"
}
if ($DFLASH2 -eq 1) {
    if (-not (Test-Path -LiteralPath (Join-Path $DRAFTER_DIR 'config.json')) -or -not (Test-Path -LiteralPath (Join-Path $DRAFTER_DIR $DRAFTER_NAME))) {
        Missing "$DRAFTER_DIR holds no DFlash2 draft model (config.json, $DRAFTER_NAME): set DRAFTER_DIR, DRAFTER=dspark, or fetch it from .\menu.ps1"
    }
}
if ($haveServer -eq 1) { Log "Server: $SERVER_EXE" }
Log "Checkpoint: $MODEL_DIR"

Step 2 "Checks: arguments, previous server, port, memory"
if ($haveServer -eq 1) {
    $errFile = Join-Path $STATE_DIR 'args.err'
    $outFile = Join-Path $STATE_DIR 'args.out'
    $checkArgs = @('serve', (Join-Path $STATE_DIR 'nonexistent-argument-check'), '--name', $SERVED_NAME, '--host', $BIND_HOST, '--port', $PORT) + @($SERVE_ARGS) + @($userArgs)
    $code = [TfWinProc]::Run($SERVER_EXE, (Join-Args $checkArgs), $SERVER_LIB, $outFile, $errFile)
    $errText = if (Test-Path -LiteralPath $errFile) { Get-Content -LiteralPath $errFile -Raw } else { '' }
    if ($code -eq 2 -or $errText -notmatch 'neither a directory') {
        if ($DRY -eq 1) {
            $last = ($errText -split "`n" | Where-Object { $_ -notmatch '^usage:' } | Select-Object -Last 1)
            Warn "DRY_RUN: tensorfold-native rejects these arguments: $last"
        } else {
            [Console]::Error.Write($errText)
            Die "tensorfold-native serve rejects these arguments; nothing was changed"
        }
    }
}
if ($DRY -eq 1) {
    if (Test-Running) { Log "DRY_RUN: $CONTAINER_NAME is running; a real start would stop it first" }
} elseif ($MODE -eq 'restart' -and (Test-Running)) {
    & (Join-Path $PSScriptRoot 'stop.ps1') -KeepEnv
} elseif ($MODE -eq 'start' -and (Test-Running)) {
    Log "A server was left running: stopping it, then starting"
    & (Join-Path $PSScriptRoot 'stop.ps1') -KeepEnv
}
# A PID file whose process is gone is a crash's leftover: keep its log, then drop it.
if ($DRY -eq 0 -and (Test-Path -LiteralPath $PID_FILE) -and -not (Test-Running)) {
    Log "Removing the previous server's record ($PID_FILE)"
    New-Item -ItemType Directory -Force -Path $LOG_DIR | Out-Null
    Remove-Item -LiteralPath $PID_FILE -Force -ErrorAction SilentlyContinue
}
$listener = Get-NetTCPConnection -State Listen -LocalPort $PORT -ErrorAction SilentlyContinue
if ($listener) {
    $who = ($listener | Select-Object -First 1).OwningProcess
    $whoName = (Get-Process -Id $who -ErrorAction SilentlyContinue).ProcessName
    if ($DRY -eq 1) { Log "DRY_RUN: port $PORT is in use" }
    else { Die "port $PORT is already in use: $whoName (pid $who)" }
}
$need_gib = if ($MEM_NEED_GIB) { [int]$MEM_NEED_GIB } else { Get-MemNeedGib (Get-ArgValue '--context') }
$avail_gb = Get-AvailableGib
if ($avail_gb -ge $need_gib) {
    Log "Arguments OK, port $PORT free, $avail_gb GiB memory available (this window needs ~$need_gib at start)"
} else {
    $msg = "only $avail_gb GiB memory available; $(Get-ArgValue '--parallel') windows of $(Get-ArgValue '--context') tokens need ~$need_gib"
    if ($DRY -eq 1 -or (Setting 'MEM_CHECK' '1') -eq '0') { Warn $msg } else { Die "$msg (MEM_CHECK=0 starts anyway)" }
}

# The engine's own variables reach the server: it is a child of this shell, which config.ps1 has already set. Only the
# API key is worth naming in the log, and never its value.
# PowerShell's Env: provider is a case-insensitive dictionary, so an environment holding both HTTPS_PROXY and https_proxy
# (Git for Windows, most CI images) cannot be enumerated at all. cmd.exe reads the block as it is, so fall back to it.
function Get-EngineEnvNames {
    $pattern = '^(TENSORFOLD|TF_INKLING2|TF_NVFP4|TF_REASONING|TF_TOOL_CALL)_[A-Z0-9_]+$'
    $kprof = '^TF_KPROF(_[A-Z0-9_]+)?$'
    $names = @()
    try {
        $names = @(Get-ChildItem Env: -ErrorAction Stop | Where-Object { $_.Name -match $pattern -or $_.Name -match $kprof } |
            ForEach-Object { $_.Name })
    } catch {
        foreach ($line in (& cmd.exe /c set)) {
            $i = ([string]$line).IndexOf('=')
            if ($i -le 0) { continue }
            $n = ([string]$line).Substring(0, $i)
            if ($n -match $pattern -or $n -match $kprof) { $names += $n }
        }
    }
    return @($names | Sort-Object -Unique)
}
$engineVars = Get-EngineEnvNames

Step 3 "Launch: server $CONTAINER_NAME"
$launchArgs = @('serve', $MODEL_DIR, '--name', $SERVED_NAME, '--host', $BIND_HOST, '--port', $PORT) + @($SERVE_ARGS) + @($userArgs)
$cmdline = "$SERVER_EXE $(Join-Args $launchArgs)"
Log "tensorfold-native $($cmdline.Substring($SERVER_EXE.Length + 1))"
if ($engineVars.Count -gt 0) { Log "Environment: $($engineVars -join ', ') (TENSORFOLD_API_KEY by name only)" }

if ($DRY -eq 1) {
    Write-Host "[dry-run]"
    Write-Host "  $cmdline"
    exit 0
}

$outLog = Join-Path $STATE_DIR 'server.out.log'
$errLog = Join-Path $STATE_DIR 'server.err.log'
# The previous run's output, kept the way `docker logs` was kept before a container was removed: one file holding both
# streams, as docker's own log did.
if ((Test-Path -LiteralPath $outLog) -or (Test-Path -LiteralPath $errLog)) {
    New-Item -ItemType Directory -Force -Path $LOG_DIR | Out-Null
    $saved = Join-Path $LOG_DIR ("{0}.log" -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
    $parts = @()
    foreach ($f in @($outLog, $errLog)) { if (Test-Path -LiteralPath $f) { $parts += (Get-Content -LiteralPath $f -Raw) } }
    [System.IO.File]::WriteAllText($saved, ($parts -join "`n"), (New-Object System.Text.UTF8Encoding($false)))
    Log "Kept the previous server's output: $saved"
}
Remove-Item -LiteralPath $outLog, $errLog -Force -ErrorAction SilentlyContinue

$NOISE = '^\s*$|^=+$|^== PyTorch ==|^NVIDIA Release|Copyright|All rights reserved|PyTorch Version|Various files include|NOTE: CUDA Forward|Using CUDA|cuda-compatibility|Container image|^\[tensorfold\] [^ ]+ "GET /(health|v1/models|models|metrics|stats|slots)[ ?]'
# The server's output as it arrives: the log file followed from where the last read left off, noise dropped, each line
# prefixed as the container's log stream was. Defined before the launch and the FOREGROUND block, which follow it.
$script:logPos = 0
function Show-NewLog {
    if (-not (Test-Path -LiteralPath $outLog)) { return }
    $fs = $null
    try {
        $fs = [System.IO.File]::Open($outLog, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        if ($fs.Length -le $script:logPos) { return }
        $fs.Position = $script:logPos
        $reader = New-Object System.IO.StreamReader($fs)
        $text = $reader.ReadToEnd()
        $script:logPos = $fs.Position
        $reader.Dispose()
    } catch { return } finally { if ($fs) { $fs.Dispose() } }
    foreach ($line in ($text -split "`r?`n")) {
        if ($line -eq '') { continue }
        if ($line -match $NOISE) { continue }
        Write-Host "  ${D}│${R} $line"
    }
}

# scripts/winproc.ps1 gives it its own console (hidden): stop.ps1 can then send it the Ctrl+C it handles, and closing the
# window this script ran in does not stop the server. Output goes to the log files the wait loop follows.
$serverPid = [TfWinProc]::Start($SERVER_EXE, (Join-Args $launchArgs), $SERVER_LIB, $outLog, $errLog)
if ($serverPid -lt 0) { Die "could not start $SERVER_EXE (CreateProcess failed: $([ComponentModel.Win32Exception]::new([Runtime.InteropServices.Marshal]::GetLastWin32Error()).Message))" }
[System.IO.File]::WriteAllText($PID_FILE, "$serverPid", (New-Object System.Text.UTF8Encoding($false)))

if ((Setting 'FOREGROUND' '0') -eq '1') {
    # FOREGROUND=1 kept the container's log on this terminal, followed by docker logs -f; here the log is followed in
    # this window, and a Ctrl+C on this script stops the server the way start.sh's trap did (stop.ps1 sends the Ctrl+C
    # tensorfold-native handles).
    try {
        $gone = $false
        while (-not $gone) {
            Show-NewLog
            $gone = [TfWinProc]::WaitForExit($serverPid, 1000)
        }
        Show-NewLog
    } finally {
        if (Test-Running) { & (Join-Path $PSScriptRoot 'stop.ps1') -KeepEnv }
    }
    exit ([TfWinProc]::ExitCode($serverPid))
}

Step 4 "Loading: ~$WEIGHTS_GIB GiB of weights and the $(Get-DraftsLabel) drafter"

function Get-LoadedGib {
    # A WDDM driver cannot attribute memory to a process (its rows read "pid, [N/A]"), so the GPU's total in use is
    # the loading signal instead; this appliance runs one engine, and it owns the GPU pool.
    $used = & nvidia-smi.exe --query-gpu=memory.used --format=csv,noheader,nounits 2>$null | Select-Object -First 1
    if ($used -and $used.Trim() -match '^[0-9]+$') { return ('{0:N1}' -f ([int]$used.Trim() / 1024)) }
    return '0.0'
}

function Fail([string]$Message) {
    Show-NewLog
    Write-Host "`n${D}── last server log lines ──$R"
    $tail = @()
    if (Test-Path -LiteralPath $errLog) { $tail += (Get-Content -LiteralPath $errLog -Tail 40) }
    if (Test-Path -LiteralPath $outLog) { $tail += (Get-Content -LiteralPath $outLog -Tail 40) }
    foreach ($line in ($tail | Select-Object -Last 40)) { Write-Host "  │ $line" }
    Die $Message
}

$start = Get-Date
$nextBeat = 15
$ready = $false
while (-not $ready) {
    try {
        $h = Invoke-RestMethod -Uri "$URL/health" -TimeoutSec 5 -ErrorAction Stop
        if ($h.status -eq 'ok') { $ready = $true; break }
    } catch { }
    Show-NewLog
    if (-not (Test-Running)) {
        Fail "the server exited (code $([TfWinProc]::ExitCode($serverPid))) before it was ready"
    }
    $elapsed = [int]((Get-Date) - $start).TotalSeconds
    if ($elapsed -ge $WAIT_TIMEOUT) { Fail "not ready after ${WAIT_TIMEOUT}s; it is still running: see $outLog" }
    $a = Get-AvailableGib
    if ($a -lt $MEM_FLOOR_GIB) {
        try { Stop-Process -Id $serverPid -Force -ErrorAction SilentlyContinue } catch { }
        Fail "only $a GiB memory left while loading (MEM_FLOOR_GIB $MEM_FLOOR_GIB): stopped"
    }
    if ($elapsed -ge $nextBeat) {
        Write-Host "  ${D}⋯ ${elapsed}s elapsed, $(Get-LoadedGib) GiB on the GPU ($a GiB free)$R"
        $nextBeat += 15
    }
    Start-Sleep -Milliseconds 3000
}
Show-NewLog
$LOADED_S = [int]((Get-Date) - $start).TotalSeconds
Log "Server answered after ${LOADED_S}s"

Step 5 "Smoke test: one chat completion"
$SERVED = Get-ServedName
if (-not $SERVED) { $SERVED = $SERVED_NAME }
# The body goes through a file: PowerShell 5.1 passes an argument's embedded quotes to a native command unescaped
# (curl then reads broken JSON), and a file carries the body the way bash's -d "$body" did.
function Send-Json([string]$Json, [int]$Seconds) {
    $file = Join-Path $env:TEMP ("tf-body-" + [guid]::NewGuid().ToString('N') + '.json')
    try {
        [System.IO.File]::WriteAllText($file, $Json, (New-Object System.Text.UTF8Encoding($false)))
        return (& curl.exe -s --max-time $Seconds "$URL/v1/chat/completions" -H 'Content-Type: application/json' --data-binary "@$file")
    } finally { Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue }
}
# The check runs from a file too, for the same quoting reason: `python -c` would take this session's embedded quotes
# mangled, where bash's single-quoted heredoc-style one-liner arrived intact.
function Format-Reply([string[]]$ReplyLines, [string]$Code) {
    $py = Join-Path $env:TEMP ("tf-check-" + [guid]::NewGuid().ToString('N') + '.py')
    try {
        [System.IO.File]::WriteAllText($py, $Code, (New-Object System.Text.UTF8Encoding($false)))
        $out = ($ReplyLines | & (Setting 'PYTHON' 'python') $py 2>$null)
        if ($LASTEXITCODE -ne 0) { return '' }
        return (@($out) -join ' ')
    } finally { Remove-Item -LiteralPath $py -Force -ErrorAction SilentlyContinue }
}
# the model reasons first even at its lowest effort, so the smoke test gives it room and accepts reasoning or content
$body = (@{ model = $SERVED; max_tokens = 256; temperature = 0; chat_template_kwargs = @{ reasoning_effort = 'none' };
        messages = @(@{ role = 'user'; content = 'Reply with OK.' }) } | ConvertTo-Json -Depth 6 -Compress)
$SMOKE_PY = 'import json,sys; r = json.load(sys.stdin); m = r["choices"][0]["message"]; c = (m.get("content") or m.get("reasoning") or m.get("reasoning_content") or "").strip(); assert c; print(repr(c[:40]) + ",", r["usage"]["completion_tokens"], "tokens")'
$smoke = ''
try {
    $reply = Send-Json $body 180
    $smoke = Format-Reply $reply $SMOKE_PY
    if (-not $smoke) { throw 'no text' }
} catch {
    Fail "the smoke test request failed; the server is still running"
}
Log "OK: $smoke"

$IP = ''
if ($BIND_HOST -eq '0.0.0.0' -or $BIND_HOST -eq '::') {
    $IP = (Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Where-Object { $_.IPAddress -notmatch '^127\.' -and $_.IPAddress -notmatch '^169\.254\.' } |
        Sort-Object -Property InterfaceMetric | Select-Object -First 1).IPAddress
} else { $IP = $BIND_HOST }
if (-not $IP) { $IP = '<spark-address>' }
Write-Host "`n$G  ✔ $SERVED is now LIVE! on port $PORT$R`n"
Write-Host @"
    API      http://${IP}:$PORT/v1   (model: $SERVED)
    Loaded   in ${LOADED_S}s · ${avail_gb} GiB was free
    Model    $MODEL_DIR ($QUANT_LABEL)
    Window   $(Get-ArgValue '--context') tokens · $(Get-ArgValue '--parallel') at once · $KV_DTYPE KV · drafts $(Get-DraftsLabel)
    Logs     $outLog
    Restart  .\start.ps1 restart
    Stop     .\stop.ps1
"@

$startLock.Close()
