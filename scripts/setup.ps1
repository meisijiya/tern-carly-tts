param(
    [string]$Python = "python"
)

$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
Set-Location $root

$venv = Join-Path $root ".venv-qwen"
if (-not (Test-Path $venv)) {
    & $Python -m venv $venv
}

$py = Join-Path $venv "Scripts\python.exe"
& $py -m pip install --upgrade pip
& $py -m pip install -r (Join-Path $root "requirements.txt")
& $py (Join-Path $PSScriptRoot "download_model.py")

Write-Host ""
Write-Host "Setup done."
Write-Host "Start service : $root\server\start_tts.bat"
Write-Host "Link plugin   : tern plugin link $root\plugins\tern-carly-tts"
Write-Host "Verify        : $py $root\server\verify_tts.py"
