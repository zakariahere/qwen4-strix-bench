# Qwen4-35B-A3B on Strix Halo - full bench orchestrator.
# Stops llama-server, runs the whole suite, restarts the server at the end.
#
#   powershell -NoProfile -ExecutionPolicy Bypass -File C:\workspace\playground\qwen4-strix-bench\scripts\run-bench.ps1
#
param(
    [switch]$SkipSpeed,
    [switch]$SkipMtp,
    [switch]$SkipReasoning,
    [switch]$SkipNeedle,
    [switch]$NoRestart
)

$ErrorActionPreference = "Stop"
$ProgressPreference    = "SilentlyContinue"

$Root    = "C:\workspace\playground\qwen4-strix-bench"
$Results = Join-Path $Root "results"
$Logs    = Join-Path $Results "logs"
$Scripts = Join-Path $Root "scripts"
New-Item -ItemType Directory -Force -Path $Results, $Logs | Out-Null

$stamp = Get-Date -Format "yyyyMMdd-HHmmss"
$trans = Join-Path $Logs ("run-" + $stamp + ".log")
try { Start-Transcript -Path $trans | Out-Null } catch { Write-Host "transcript unavailable: $_" }

$GGUF   = "D:\models\qwen4-35b-a3b\UD-Q6_K_XL\Qwen4-35B-A3B-UD-Q6_K_XL-00001-of-00002.gguf"
$Bench  = "C:\Users\Zakaria\llama\llama-bench.exe"
$Server = "C:\Users\Zakaria\llama\llama-server.exe"
$ApiPy  = Join-Path $Scripts "api_tests.py"

function Log([string]$msg, [string]$color = "Cyan") {
    Write-Host ("[{0}] {1}" -f (Get-Date -Format "HH:mm:ss"), $msg) -ForegroundColor $color
}

function Stop-LlamaServer {
    $procs = Get-Process llama-server -ErrorAction SilentlyContinue
    if ($procs) {
        $pids = ($procs | ForEach-Object { $_.Id }) -join ","
        Log "Stopping llama-server (PID $pids) ..."
        $procs | Stop-Process -Force
        Start-Sleep -Seconds 5
    } else {
        Log "No llama-server process found."
    }
}

function Start-LlamaServer([switch]$WithMtp) {
    $mtpLabel = "without"
    if ($WithMtp) { $mtpLabel = "with" }
    Log "Starting llama-server $mtpLabel MTP ..."
    $a = @(
        "-m", $GGUF, "--alias", "qwen4-35b-a3b",
        "--load-mode", "mmap", "--lazy-mode", "on",
        "-ot", "per_layer_token_embd=CPU",
        "-ngl", "99", "-fa", "on", "--jinja",
        "-c", "131072", "-np", "1",
        "--temp", "1.0", "--top-p", "0.95", "--top-k", "20", "--min-p", "0.0",
        "--host", "127.0.0.1", "--port", "8085"
    )
    if ($WithMtp) { $a += @("--spec-type", "draft-mtp", "--spec-draft-n-max", "2") }
    Remove-Item (Join-Path $Logs "server-out.log"), (Join-Path $Logs "server-err.log") -ErrorAction SilentlyContinue
    Start-Process -FilePath $Server -ArgumentList $a -WindowStyle Hidden `
        -RedirectStandardOutput (Join-Path $Logs "server-out.log") `
        -RedirectStandardError  (Join-Path $Logs "server-err.log")
    $deadline = (Get-Date).AddSeconds(600)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 3
        try {
            $h = Invoke-RestMethod "http://127.0.0.1:8085/health" -TimeoutSec 3
            if ($h.status -eq "ok") { Log "Server healthy."; return }
        } catch { }
    }
    throw "Server did not become healthy within 600s. See logs\server-err.log"
}

# ---- Preflight ----
Log "=== PREFLIGHT ==="
if (-not (Test-Path $GGUF))  { throw "Model not found: $GGUF" }
if (-not (Test-Path $Bench)) { throw "llama-bench not found: $Bench" }
if (-not (Get-Command python -ErrorAction SilentlyContinue)) { throw "python not on PATH" }
$os = Get-CimInstance Win32_OperatingSystem
$freeGB  = [math]::Round($os.FreePhysicalMemory / 1MB, 1)
$totalGB = [math]::Round($os.TotalVisibleMemorySize / 1MB, 1)
Log "RAM visible to Windows: $freeGB GB free / $totalGB GB total"
Log "Estimated runtime: 45-90 min. Do NOT chat with Qwen while this runs."

# ---- Phase 1: stop server ----
Log "=== PHASE 1/5: stop llama-server (clean machine) ==="
Stop-LlamaServer

# ---- Phase 2: speed ----
if (-not $SkipSpeed) {
    Log "=== PHASE 2/5: llama-bench speed matrix ==="
    $common = @(
        "-m", $GGUF,
        "-ot", "per_layer_token_embd=CPU", "-lzm", "on",
        "-ngl", "99", "-fa", "on",
        "-r", "3", "-o", "json"
    )
    Log "A) prefill sweep 512..32K + tg128 (one model load) ..."
    & $Bench @common -p "512,2048,8192,32768" -n 128 | Out-File -Encoding utf8 (Join-Path $Results "bench-main.json")
    if ($LASTEXITCODE -ne 0) { Log "WARNING: bench-main failed (exit $LASTEXITCODE) - continuing." "Yellow" }

    Log "B) pure decode tg512 ..."
    & $Bench @common -p 0 -n 512 | Out-File -Encoding utf8 (Join-Path $Results "bench-tg512.json")
    if ($LASTEXITCODE -ne 0) { Log "WARNING: bench-tg512 failed (exit $LASTEXITCODE) - continuing." "Yellow" }
} else { Log "=== PHASE 2/5: SKIPPED (speed) ===" }

# ---- Phase 3: MTP A/B ----
if (-not $SkipMtp) {
    Log "=== PHASE 3/5: MTP speculation A/B ==="
    Start-LlamaServer -WithMtp
    & python $ApiPy mtp --runs 3 --n-predict 256 --out (Join-Path $Results "mtp-on.json")
    Stop-LlamaServer
    Start-LlamaServer
    & python $ApiPy mtp --runs 3 --n-predict 256 --out (Join-Path $Results "mtp-off.json")
    Stop-LlamaServer
} else { Log "=== PHASE 3/5: SKIPPED (MTP) ===" }

# ---- Phase 4: reasoning + needle (on prod server) ----
Log "=== PHASE 4/5: reasoning-effort matrix + needle-in-haystack ==="
Start-LlamaServer -WithMtp
if (-not $SkipReasoning) {
    & python $ApiPy reasoning --max-tokens 2000 --out (Join-Path $Results "reasoning.json")
} else { Log "reasoning SKIPPED" }
if (-not $SkipNeedle) {
    & python $ApiPy needle --sizes "8192,32768,100000" --out (Join-Path $Results "needle.json")
} else { Log "needle SKIPPED" }

# ---- Phase 5: leave server running (prod config) ----
if ($NoRestart) {
    Log "=== PHASE 5/5: -NoRestart given, leaving server stopped ==="
    Stop-LlamaServer
} else {
    Log "=== PHASE 5/5: production server left running (with MTP) on :8085 ==="
}

Log "ALL DONE. Results in $Results" "Green"
try { Stop-Transcript | Out-Null } catch { }