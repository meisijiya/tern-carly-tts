@echo off
cd /d "%~dp0"
"..\.venv-qwen\Scripts\python.exe" "tts_ctl.py" start %1
