#!/usr/bin/env python3
"""把 Kokoro-82M v1.1-zh 下载到 <repo>/models/Kokoro-82M-v1.1-zh。

用法：.venv-qwen\\Scripts\\python.exe scripts\\download_model.py
"""
import os
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
TARGET = os.path.join(ROOT, "models", "Kokoro-82M-v1.1-zh")
REPO_ID = "hexgrad/Kokoro-82M-v1.1-zh"


def looks_ready():
    weights = os.path.join(TARGET, "kokoro-v1_1-zh.pth")
    voices = os.path.join(TARGET, "voices")
    if not (os.path.exists(weights) and os.path.isdir(voices)):
        return False
    return any(n.endswith(".pt") for n in os.listdir(voices))


def main():
    if looks_ready():
        print(f"model already present: {TARGET}")
        return 0
    try:
        from huggingface_hub import snapshot_download
    except Exception as e:
        print("huggingface_hub is required (pip install -r requirements.txt):", e, file=sys.stderr)
        return 1
    os.makedirs(TARGET, exist_ok=True)
    print(f"downloading {REPO_ID} -> {TARGET} ...")
    snapshot_download(repo_id=REPO_ID, local_dir=TARGET)
    if not looks_ready():
        print("download finished but expected files are missing; check network / mirror")
        return 1
    print("model ready:", TARGET)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
