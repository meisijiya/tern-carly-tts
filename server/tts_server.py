"""本地常驻 TTS 服务：Kokoro-82M v1.1-zh，PyTorch CUDA，仅用标准库 HTTP。

接口：
  GET  /health          -> JSON 状态
  POST /speak           -> JSON {text, voice?, speed?} -> audio/wav（整段）
  POST /speak/stream    -> 同上 -> application/x-ndjson，每句一行 {index, sr, wav: base64}
日志写到 stdout（start_tts.bat 重定向到 logs/tts.log）。
"""

import argparse
import base64
import io
import json
import logging
import os
import platform
import sys
import threading
import time
import wave
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
VOICE_TAGS_FILE = os.path.join(ROOT, "voice_tags.json")
MODEL_DIR = os.path.join(ROOT, "models", "Kokoro-82M-v1.1-zh")
VOICES_DIR = os.path.join(MODEL_DIR, "voices")
DEFAULT_VOICE = "zf_001"
DEFAULT_SPEED = 1.0
DEFAULT_PORT = 8765
SR = 24000

log = logging.getLogger("tts")


def _local_hf(repo_id=None, filename=None, **kw):
    path = os.path.join(MODEL_DIR, filename)
    if not os.path.exists(path):
        raise FileNotFoundError(path)
    return path


class Engine:
    def __init__(self):
        import torch
        import kokoro.model as kmod
        import kokoro.pipeline as kpipe

        kmod.hf_hub_download = _local_hf
        kpipe.hf_hub_download = _local_hf
        self.torch = torch
        self.lock = threading.Lock()
        t0 = time.perf_counter()
        from kokoro import KPipeline

        self.pipe = KPipeline(lang_code="z", repo_id="hexgrad/Kokoro-82M-v1.1-zh", device="cuda")
        self.load_s = time.perf_counter() - t0
        self.loaded_at = time.time()
        self.voices = sorted(
            f[:-3] for f in os.listdir(VOICES_DIR) if f.endswith(".pt")
        )
        self.voice_tags = {}
        try:
            with open(VOICE_TAGS_FILE, "r", encoding="utf-8") as f:
                raw_tags = json.load(f)
            if isinstance(raw_tags, dict):
                for vid, tags in raw_tags.items():
                    if isinstance(tags, list):
                        self.voice_tags[str(vid)] = [str(t) for t in tags if str(t).strip()]
                    elif isinstance(tags, str) and tags.strip():
                        self.voice_tags[str(vid)] = [tags.strip()]
        except FileNotFoundError:
            pass
        except Exception:
            log.warning("voice_tags.json could not be read", exc_info=True)
        self.gpu_name = None
        self.gpu_total_gb = None
        try:
            self.gpu_name = torch.cuda.get_device_name(0)
            self.gpu_total_gb = round(torch.cuda.get_device_properties(0).total_memory / 1e9, 2)
        except Exception:
            pass
        self.torch_version = getattr(torch, "__version__", None)
        self.cuda_version = getattr(torch.version, "cuda", None)
        self.weights_file = None
        self.weights_mb = None
        self.model_size_mb = None
        try:
            names = sorted(os.listdir(MODEL_DIR))
            for fn in names:
                if fn.endswith(".pth"):
                    self.weights_file = os.path.join(MODEL_DIR, fn)
                    self.weights_mb = round(os.path.getsize(self.weights_file) / 1e6, 1)
                    break
            total = 0
            for dp, _dn, fns in os.walk(MODEL_DIR):
                for fn in fns:
                    try:
                        total += os.path.getsize(os.path.join(dp, fn))
                    except OSError:
                        pass
            self.model_size_mb = round(total / 1e6, 1)
        except OSError:
            pass
        log.info(
            "model loaded in %.2fs device=cuda voices=%d vram=%.2fGB",
            self.load_s,
            len(self.voices),
            torch.cuda.memory_allocated() / 1e9,
        )
        # 预热 CUDA 内核，避免第一句带编译开销
        t1 = time.perf_counter()
        self._synth_one("你好。", DEFAULT_VOICE, DEFAULT_SPEED)
        self.warmup_s = round(time.perf_counter() - t1, 3)
        log.info("warmup %.3fs", self.warmup_s)

    def _audio_np(self, audio):
        if hasattr(audio, "detach"):
            audio = audio.detach().cpu().numpy()
        return np.asarray(audio, dtype=np.float32).reshape(-1)

    def _synth_one(self, text, voice, speed):
        chunks = []
        for _gs, _ps, audio in self.pipe(text, voice=voice, speed=speed):
            chunks.append(self._audio_np(audio))
        if not chunks:
            return np.zeros(0, dtype=np.float32)
        return np.concatenate(chunks)

    def synth_sentences(self, text, voice, speed):
        """逐句合成，生成 (句子, float32 PCM)。调用方负责消费生成器。"""
        from tts_text import split_sentences

        sentences = split_sentences(text)
        if not sentences:
            return
        with self.lock:
            for i, sent in enumerate(sentences):
                try:
                    pcm = self._synth_one(sent, voice, speed)
                except Exception as exc:
                    # 单句 G2P/合成失败（如 misaki tone_sandhi 的空韵母 IndexError）不应拖垮整段
                    log.warning("sentence %d failed (%s: %s), skipped: %r", i, type(exc).__name__, exc, sent[:60])
                    continue
                yield i, sent, pcm


def pcm_to_wav_bytes(pcm, sr=SR):
    pcm16 = (np.clip(pcm, -1.0, 1.0) * 32767.0).astype("<i2")
    buf = io.BytesIO()
    with wave.open(buf, "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(sr)
        w.writeframes(pcm16.tobytes())
    return buf.getvalue()


class Handler(BaseHTTPRequestHandler):
    engine = None  # type: Engine
    server_version = "KokoroTTS/1.0"

    def log_message(self, fmt, *args):
        log.info("%s %s", self.address_string(), fmt % args)

    def _json(self, code, obj, extra_headers=None):
        body = json.dumps(obj, ensure_ascii=False).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        for k, v in (extra_headers or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(body)

    def _read_payload(self):
        length = int(self.headers.get("Content-Length") or 0)
        if length <= 0:
            raise ValueError("empty body")
        if length > 2 * 1024 * 1024:
            raise ValueError("body too large")
        try:
            data = json.loads(self.rfile.read(length).decode("utf-8"))
        except (UnicodeDecodeError, json.JSONDecodeError) as e:
            raise ValueError(f"invalid json: {e}")
        if not isinstance(data, dict):
            raise ValueError("json object expected")
        text = data.get("text")
        if not isinstance(text, str) or not text.strip():
            raise ValueError("text is required")
        voice = data.get("voice") or DEFAULT_VOICE
        speed = data.get("speed", DEFAULT_SPEED)
        if not isinstance(voice, str) or voice not in self.engine.voices:
            raise ValueError(f"unknown voice: {voice}")
        try:
            speed = float(speed)
        except (TypeError, ValueError):
            raise ValueError("speed must be a number")
        if not 0.3 <= speed <= 3.0:
            raise ValueError("speed must be in [0.3, 3.0]")
        return text, voice, speed

    def do_GET(self):
        if self.path.split("?")[0] != "/health":
            self._json(404, {"error": "not found"})
            return
        e = self.engine
        gpu_mem = None
        gpu_reserved = None
        try:
            gpu_mem = round(e.torch.cuda.memory_allocated() / 1e9, 3)
            gpu_reserved = round(e.torch.cuda.memory_reserved() / 1e9, 3)
        except Exception:
            pass
        try:
            port = self.server.server_address[1]
        except Exception:
            port = DEFAULT_PORT
        self._json(
            200,
            {
                "ok": True,
                "model_loaded": True,
                "model_name": os.path.basename(MODEL_DIR),
                "model_dir": MODEL_DIR,
                "weights_file": e.weights_file,
                "weights_mb": e.weights_mb,
                "model_size_mb": e.model_size_mb,
                "voices_dir": VOICES_DIR,
                "voice_list": e.voices,
                "voice_tags": getattr(e, "voice_tags", {}),
                "device": "cuda",
                "gpu_name": e.gpu_name,
                "gpu_total_gb": e.gpu_total_gb,
                "default_voice": DEFAULT_VOICE,
                "default_speed": DEFAULT_SPEED,
                "voices": len(e.voices),
                "sample_rate": SR,
                "gpu_mem_gb": gpu_mem,
                "gpu_reserved_gb": gpu_reserved,
                "load_s": round(e.load_s, 2),
                "warmup_s": getattr(e, "warmup_s", None),
                "uptime_s": round(time.time() - e.loaded_at, 1),
                "pid": os.getpid(),
                "port": port,
                "python": sys.executable,
                "python_version": platform.python_version(),
                "torch": e.torch_version,
                "cuda": e.cuda_version,
            },
        )

    def do_POST(self):
        path = self.path.split("?")[0]
        if path not in ("/speak", "/speak/stream"):
            self._json(404, {"error": "not found"})
            return
        try:
            text, voice, speed = self._read_payload()
        except ValueError as e:
            self._json(400, {"error": str(e)})
            return

        t0 = time.perf_counter()
        n_chars = len(text.strip())
        if path == "/speak":
            chunks = []
            first_ms = None
            for _i, _sent, pcm in self.engine.synth_sentences(text, voice, speed):
                if first_ms is None:
                    first_ms = (time.perf_counter() - t0) * 1000
                chunks.append(pcm)
            pcm = np.concatenate(chunks) if chunks else np.zeros(0, dtype=np.float32)
            wav = pcm_to_wav_bytes(pcm)
            synth_ms = (time.perf_counter() - t0) * 1000
            dur = len(pcm) / SR
            log.info(
                "speak voice=%s chars=%d wav_bytes=%d audio=%.2fs synth=%.0fms first=%.0fms rtf=%.3f",
                voice, n_chars, len(wav), dur, synth_ms, first_ms or 0, (synth_ms / 1000) / max(dur, 1e-3),
            )
            self.send_response(200)
            self.send_header("Content-Type", "audio/wav")
            self.send_header("Content-Length", str(len(wav)))
            self.send_header("X-Voice", voice)
            self.send_header("X-Sample-Rate", str(SR))
            self.send_header("X-Audio-Seconds", f"{dur:.3f}")
            self.send_header("X-Synth-Ms", f"{synth_ms:.1f}")
            self.send_header("X-First-Sentence-Ms", f"{first_ms or 0:.1f}")
            self.end_headers()
            self.wfile.write(wav)
            return

        # 流式：每合成完一句立刻写一行 NDJSON
        self.protocol_version = "HTTP/1.0"
        self.send_response(200)
        self.send_header("Content-Type", "application/x-ndjson; charset=utf-8")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("X-Voice", voice)
        self.send_header("X-Sample-Rate", str(SR))
        self.end_headers()
        n_frames = 0
        audio_samples = 0
        first_ms = None
        try:
            for i, _sent, pcm in self.engine.synth_sentences(text, voice, speed):
                if first_ms is None:
                    first_ms = (time.perf_counter() - t0) * 1000
                wav = pcm_to_wav_bytes(pcm)
                line = json.dumps(
                    {"index": i, "sr": SR, "wav": base64.b64encode(wav).decode("ascii")},
                    separators=(",", ":"),
                )
                self.wfile.write(line.encode("utf-8") + b"\n")
                self.wfile.flush()
                n_frames += 1
                audio_samples += len(pcm)
            total_ms = (time.perf_counter() - t0) * 1000
            dur = audio_samples / SR
            log.info(
                "stream voice=%s chars=%d frames=%d audio=%.2fs synth=%.0fms first=%.0fms rtf=%.3f",
                voice, n_chars, n_frames, dur, total_ms, first_ms or 0, (total_ms / 1000) / max(dur, 1e-3),
            )
        except BrokenPipeError:
            log.warning("stream client disconnected")
        except Exception:
            log.exception("stream failed")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--port", type=int, default=DEFAULT_PORT)
    args = ap.parse_args()

    logging.basicConfig(
        level=logging.INFO,
        format="%(asctime)s %(levelname)s %(message)s",
        handlers=[logging.StreamHandler(sys.stdout)],
    )
    log.info("starting Kokoro TTS server model=%s", MODEL_DIR)
    Handler.engine = Engine()
    httpd = ThreadingHTTPServer((args.host, args.port), Handler)
    httpd.daemon_threads = True
    log.info("listening on http://%s:%d", args.host, args.port)
    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        log.info("shutting down")
    finally:
        httpd.server_close()


if __name__ == "__main__":
    sys.path.insert(0, HERE)
    main()
