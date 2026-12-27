"""端到端自检：要求 TTS 服务已启动（start_tts.bat）。

验证 /health、/speak 整段合成并保存 WAV、/speak/stream 首句延迟与多句帧数。
"""

import base64
import io
import json
import os
import sys
import time
import urllib.request
import wave
from http.client import HTTPConnection

URL = "http://127.0.0.1:8765"
HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
OUT = os.path.join(ROOT, "out")

SHORT = "好的，已经帮你查到了。"
LONG = "我看了你的配置。四零六零显卡跑这个本地语音很轻松，延迟应该很低！要不要现在试一句？"


def post(path, payload, timeout=120):
    c = HTTPConnection("127.0.0.1", 8765, timeout=timeout)
    body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
    c.request("POST", path, body=body, headers={"Content-Type": "application/json"})
    return c, c.getresponse()


def check_wav(data, label):
    assert data[:4] == b"RIFF" and data[8:12] == b"WAVE", f"{label}: not WAV"
    with wave.open(io.BytesIO(data), "rb") as w:
        assert w.getframerate() == 24000, f"{label}: bad rate {w.getframerate()}"
        assert w.getnchannels() == 1 and w.getsampwidth() == 2
        dur = w.getnframes() / w.getframerate()
    assert dur > 0.2, f"{label}: too short {dur}"
    return dur


def main():
    os.makedirs(OUT, exist_ok=True)
    with urllib.request.urlopen(URL + "/health", timeout=5) as r:
        health = json.loads(r.read().decode("utf-8"))
    assert health.get("ok") and health.get("model_loaded"), f"bad health: {health}"
    print(f"health: device={health['device']} voices={health['voices']} vram={health['gpu_mem_gb']}GB")

    # 1) 整段 /speak，保存 WAV
    t0 = time.perf_counter()
    c, r = post("/speak", {"text": SHORT, "voice": "zf_001", "speed": 1.0})
    data = r.read()
    c.close()
    wall = time.perf_counter() - t0
    assert r.status == 200, f"/speak HTTP {r.status}"
    dur = check_wav(data, "short")
    path = os.path.join(OUT, "e2e_short_zf_001.wav")
    with open(path, "wb") as f:
        f.write(data)
    print(
        f"speak short: chars={len(SHORT)} wall={wall:.3f}s audio={dur:.2f}s "
        f"synth={r.getheader('X-Synth-Ms')}ms first_sentence={r.getheader('X-First-Sentence-Ms')}ms -> {path}"
    )

    # 2) 流式 /speak/stream，多句逐帧到达与首音延迟
    t0 = time.perf_counter()
    c, r = post("/speak/stream", {"text": LONG, "voice": "zf_001", "speed": 1.0})
    assert r.status == 200, f"/speak/stream HTTP {r.status}"
    frames, first_s, audio_s = 0, None, 0.0
    while True:
        line = r.fp.readline()
        if not line:
            break
        obj = json.loads(line.decode("utf-8"))
        wav = base64.b64decode(obj["wav"])
        if first_s is None:
            first_s = time.perf_counter() - t0
        audio_s += check_wav(wav, "frame")
        frames += 1
    total = time.perf_counter() - t0
    c.close()
    assert frames >= 2, f"expected multi-sentence frames, got {frames}"
    print(
        f"stream long: chars={len(LONG)} frames={frames} first_frame={first_s:.3f}s "
        f"total={total:.3f}s audio={audio_s:.2f}s rtf={total / max(audio_s, 1e-3):.3f}"
    )

    # 3) 默认音色与校验错误
    c, r = post("/speak", {"text": SHORT})
    assert r.status == 200 and r.getheader("X-Voice") == "zf_001", "default voice not zf_001"
    r.read()
    c.close()
    c, r = post("/speak", {"text": SHORT, "voice": "no_such_voice"})
    assert r.status == 400, f"expected 400 for bad voice, got {r.status}"
    r.read()
    c.close()
    print("default voice=zf_001 ok; invalid voice -> 400 ok")
    print("ALL OK")


if __name__ == "__main__":
    try:
        main()
    except AssertionError as e:
        print("FAIL:", e)
        sys.exit(1)
