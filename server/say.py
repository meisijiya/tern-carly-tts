"""命令行客户端：把文字发给本地 TTS 服务并播放（Windows winsound）。

用法：
  python say.py "你好"                 流式逐句合成，边合成边播放（首音最快）
  python say.py "你好" --voice zm_010 --speed 1.1
  python say.py --stdin                从标准输入读取文字
  python say.py "你好" --save out.wav  整段合成，保存 WAV（默认同时播放，--no-play 只保存）
"""

import argparse
import base64
import hashlib
import http.client
import json
import os
import re
import sys
import time
import urllib.parse

DEFAULT_URL = "http://127.0.0.1:8765"
DEFAULT_VOICE = "zf_001"


def strip_markdown(text):
    """为朗读清洗：去代码/Markdown/链接/英文，保留中文、数字与标点。

    Kokoro 中文模型没有挂英文 G2P（misaki 会输出 ❓），英文单词和代码
    直读会变成杂音或吞字，所以在朗读前全部丢掉；Carly 保留为中文名。
    """
    text = text.replace("Carly", "卡莉")
    text = re.sub(r"```.*?```", " ", text, flags=re.S)
    text = re.sub(r"`[^`]*`", " ", text)          # 行内代码整段不念
    text = re.sub(r"!\[([^\]]*)\]\([^)]*\)", r"\1", text)
    text = re.sub(r"\[([^\]]*)\]\([^)]*\)", r"\1", text)
    text = re.sub(r"https?://\S+", " ", text)
    text = re.sub(r"<[^>]+>", " ", text)
    text = re.sub(r"^\s{0,3}#{1,6}\s*", "", text, flags=re.M)
    text = re.sub(r"^\s*[-*+]\s+", "", text, flags=re.M)
    text = re.sub(r"^\s*\d+\.\s+", "", text, flags=re.M)
    text = re.sub(r"[*_~>|#]", "", text)
    text = re.sub(r"[A-Za-z]+", " ", text)        # 剩余英文词直接去掉
    text = re.sub(r"[ \t\u3000]+", " ", text)
    text = re.sub(r" ?\n ?", "\n", text)
    return text.strip()


def _conn(url):
    u = urllib.parse.urlparse(url)
    if u.scheme not in ("http", "https"):
        raise SystemExit(f"bad url: {url}")
    cls = http.client.HTTPSConnection if u.scheme == "https" else http.client.HTTPConnection
    host = u.hostname or "127.0.0.1"
    port = u.port or (443 if u.scheme == "https" else 80)
    return cls(host, port, timeout=120)


def _play(wav_bytes):
    import winsound

    winsound.PlaySound(wav_bytes, winsound.SND_MEMORY | winsound.SND_NODEFAULT)


def synthesize(url, text, voice, speed):
    """POST /speak，返回 (wav_bytes, headers)。"""
    c = _conn(url)
    body = json.dumps({"text": text, "voice": voice, "speed": speed}).encode("utf-8")
    try:
        c.request("POST", "/speak", body=body, headers={"Content-Type": "application/json"})
        r = c.getresponse()
        data = r.read()
        if r.status != 200:
            raise SystemExit(f"TTS HTTP {r.status}: {data.decode('utf-8', 'replace')}")
        return data, dict(r.getheaders())
    finally:
        c.close()


def stream_and_play(url, text, voice, speed, play=True, ready_file=None):
    """POST /speak/stream，逐句收到就播放；返回统计 dict。"""
    c = _conn(url)
    body = json.dumps({"text": text, "voice": voice, "speed": speed}).encode("utf-8")
    t0 = time.perf_counter()
    stats = {"first_frame_s": None, "first_audio_at": None, "frames": 0, "bytes": 0, "total_s": None}
    ready_written = False
    try:
        c.request("POST", "/speak/stream", body=body, headers={"Content-Type": "application/json"})
        r = c.getresponse()
        if r.status != 200:
            err = r.read().decode("utf-8", "replace")
            raise SystemExit(f"TTS HTTP {r.status}: {err}")
        while True:
            line = r.fp.readline()
            if not line:
                break
            obj = json.loads(line.decode("utf-8"))
            wav = base64.b64decode(obj["wav"])
            if stats["first_frame_s"] is None:
                stats["first_frame_s"] = time.perf_counter() - t0
                stats["first_audio_at"] = time.time()
            if ready_file and not ready_written:
                # 在真正播放前落盘：Tern 插件借此在首帧到达后立即让 Carly 继续正文
                ready_written = True
                try:
                    tmp = ready_file + ".tmp"
                    with open(tmp, "w", encoding="utf-8") as rf:
                        json.dump({
                            "at": stats["first_audio_at"],
                            "first_frame_s": stats["first_frame_s"],
                            "process_to_first_s": stats["first_audio_at"] - PROC_WALL_T0,
                        }, rf)
                    os.replace(tmp, ready_file)
                except OSError:
                    pass
            stats["frames"] += 1
            stats["bytes"] += len(wav)
            if play:
                _play(wav)
        stats["total_s"] = time.perf_counter() - t0
    finally:
        c.close()
    if stats["frames"] == 0:
        raise SystemExit("TTS returned no audio")
    return stats


ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
RUN_DIR = os.path.join(ROOT, "run")
PROC_WALL_T0 = time.time()
PROC_PERF_T0 = time.perf_counter()
LAST_SAY_STATS = os.path.join(RUN_DIR, "say_last.json")
PLAY_LOCK = os.path.join(RUN_DIR, "say.lock")
LAST_SAY = os.path.join(RUN_DIR, "last_say.json")
DEDUPE_WINDOW_S = 60.0
LOCK_WAIT_S = 30.0


def _digest(text, voice, speed):
    return hashlib.sha1(f"{voice}|{speed}|{text}".encode("utf-8")).hexdigest()


def _is_recent_dup(digest):
    try:
        with open(LAST_SAY, encoding="utf-8") as f:
            d = json.load(f)
        return d.get("hash") == digest and time.time() - float(d.get("at", 0)) < DEDUPE_WINDOW_S
    except Exception:
        return False


def _mark_said(digest):
    os.makedirs(RUN_DIR, exist_ok=True)
    tmp = LAST_SAY + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump({"hash": digest, "at": time.time()}, f)
    os.replace(tmp, LAST_SAY)


def _acquire_play_lock():
    """串行化播放：旧插件实例/多个窗口同时触发时排队，避免多路语音叠在一起。"""
    os.makedirs(RUN_DIR, exist_ok=True)
    t0 = time.time()
    while True:
        try:
            fd = os.open(PLAY_LOCK, os.O_CREAT | os.O_EXCL | os.O_WRONLY)
            os.write(fd, str(os.getpid()).encode())
            os.close(fd)
            return True
        except FileExistsError:
            try:
                if time.time() - os.stat(PLAY_LOCK).st_mtime > 180:
                    os.remove(PLAY_LOCK)
                    continue
            except FileNotFoundError:
                continue
            if time.time() - t0 > LOCK_WAIT_S:
                return False
            time.sleep(0.1)


def _release_play_lock():
    try:
        os.remove(PLAY_LOCK)
    except FileNotFoundError:
        pass


def main():
    ap = argparse.ArgumentParser(description="Local Kokoro TTS client")
    ap.add_argument("text", nargs="*", help="要朗读的文字")
    ap.add_argument("--stdin", action="store_true", help="从标准输入读文字")
    ap.add_argument("--voice", default=DEFAULT_VOICE)
    ap.add_argument("--speed", type=float, default=1.0)
    ap.add_argument("--url", default=DEFAULT_URL)
    ap.add_argument("--save", metavar="PATH", help="保存为 WAV（走整段 /speak）")
    ap.add_argument("--no-play", action="store_true", help="不播放")
    ap.add_argument("--quiet", action="store_true", help="不打印计时")
    ap.add_argument("--strip-md", action="store_true", help="朗读前去掉 Markdown 标记和代码块")
    ap.add_argument("--ready-file", metavar="PATH", help="首帧到达时写入就绪标记文件")
    ap.add_argument("--force", action="store_true", help="跳过 60 秒同句去重（试听按钮用）")
    args = ap.parse_args()

    if args.stdin:
        # Tern 插件经管道传入的始终是 UTF-8 字节；非控制台环境的 sys.stdin
        # 默认按 GBK 解码，直接 read() 会得到乱码/代理字符。按原始字节读。
        raw = sys.stdin.buffer.read()
        text = raw.decode("utf-8", "replace")
    else:
        text = " ".join(args.text)
    if args.strip_md:
        text = strip_markdown(text)
    if not text.strip():
        raise SystemExit("text is required (positional or --stdin)")

    play = not args.no_play
    if args.save:
        t0 = time.perf_counter()
        wav, headers = synthesize(args.url, text, args.voice, args.speed)
        wall = time.perf_counter() - t0
        with open(args.save, "wb") as f:
            f.write(wav)
        if not args.quiet:
            print(
                f"[tts] saved {args.save} bytes={len(wav)} wall={wall:.3f}s "
                f"synth={headers.get('X-Synth-Ms', '?')}ms first_sentence={headers.get('X-First-Sentence-Ms', '?')}ms "
                f"audio={headers.get('X-Audio-Seconds', '?')}s",
                flush=True,
            )
        if play:
            _play(wav)
        return

    digest = _digest(text, args.voice, args.speed)
    if play and not args.force and _is_recent_dup(digest):
        return  # 同一句 15 秒内已播报（多个插件实例/多个 Carly 块触发）
    if play:
        if not _acquire_play_lock():
            raise SystemExit("another speech is still playing")
        try:
            if not args.force and _is_recent_dup(digest):
                return
            _mark_said(digest)
            stats = stream_and_play(args.url, text, args.voice, args.speed, play=True, ready_file=args.ready_file)
        finally:
            _release_play_lock()
    else:
        stats = stream_and_play(args.url, text, args.voice, args.speed, play=False, ready_file=args.ready_file)
    try:
        os.makedirs(RUN_DIR, exist_ok=True)
        with open(LAST_SAY_STATS, "w", encoding="utf-8") as f:
            json.dump({
                "at": time.time(),
                "voice": args.voice,
                "speed": args.speed,
                "chars": len(text),
                "frames": stats["frames"],
                "first_frame_s": stats["first_frame_s"],
                "first_audio_at": stats["first_audio_at"],
                "process_to_first_s": (stats["first_audio_at"] - PROC_WALL_T0) if stats["first_audio_at"] else None,
                "total_s": stats["total_s"],
                "total_wall_s": time.perf_counter() - PROC_PERF_T0,
            }, f, ensure_ascii=False)
    except OSError:
        pass
    if not args.quiet:
        print(
            f"[tts] frames={stats['frames']} first_frame={stats['first_frame_s']:.3f}s "
            f"total={stats['total_s']:.3f}s bytes={stats['bytes']}",
            flush=True,
        )


if __name__ == "__main__":
    main()
