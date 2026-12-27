@echo off
cd /d "%~dp0"
"..\.venv-qwen\Scripts\python.exe" "tts_ctl.py" stop %1
