# Escape hatch: restart the production llama-server (prod config, with MTP).
#   powershell -NoProfile -ExecutionPolicy Bypass -File C:\workspace\playground\qwen4-strix-bench\scripts\restart-server.ps1
$ErrorActionPreference = "Stop"

$GGUF   = "D:\models\qwen4-35b-a3b\UD-Q6_K_XL\Qwen4-35B-A3B-UD-Q6_K_XL-00001-of-00002.gguf"
$Server = "C:\Users\Zakaria\llama\llama-server.exe"
$Logs   = "C:\workspace\playground\qwen4-strix-bench\results\logs"
New-Item -ItemType Directory -Force -Path $Logs | Out-Null

Get-Process llama-server -ErrorAction SilentlyContinue | Stop-Process -Force
Start-Sleep -Seconds 3

$a = @(
    "-m", $GGUF, "--alias", "qwen4-35b-a3b",
    "--load-mode", "mmap", "--lazy-mode", "on",
    "-ot", "per_layer_token_embd=CPU",
    "--spec-type", "draft-mtp", "--spec-draft-n-max", "2",
    "-ngl", "99", "-fa", "on", "--jinja",
    "-c", "131072", "-np", "1",
    "--temp", "1.0", "--top-p", "0.95", "--top-k", "20", "--min-p", "0.0",
    "--host", "127.0.0.1", "--port", "8085"
)
Remove-Item (Join-Path $Logs "server-out.log"), (Join-Path $Logs "server-err.log") -ErrorAction SilentlyContinue
Start-Process -FilePath $Server -ArgumentList $a -WindowStyle Hidden `
    -RedirectStandardOutput (Join-Path $Logs "server-out.log") `
    -RedirectStandardError  (Join-Path $Logs "server-err.log")

$deadline = (Get-Date).AddSeconds(600)
while ((Get-Date) -lt $deadline) {
    Start-Sleep -Seconds 3
    try {
        $h = Invoke-RestMethod "http://127.0.0.1:8085/health" -TimeoutSec 3
        if ($h.status -eq "ok") { Write-Host "Server is up on :8085." ; exit 0 }
    } catch { }
}
Write-Host "Server did not become healthy within 600s - check logs\server-err.log"
exit 1