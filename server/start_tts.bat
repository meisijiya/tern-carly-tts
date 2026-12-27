@echo off
cd /d "%~dp0"
set "PY=..\.venv\Scripts\python.exe"
if not exist "%PY%" set "PY=..\.venv-qwen\Scripts\python.exe"
if not exist "%PY%" (
  echo Python venv not found. Create it first: python -m venv .venv ^&^& .venv\Scripts\python.exe -m pip install -r requirements.txt
  exit /b 1
)
"%PY%" "tts_ctl.py" start %1
