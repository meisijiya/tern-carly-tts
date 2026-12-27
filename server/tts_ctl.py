"""启动/停止/查看本地 TTS 服务。由 start_tts.bat / stop_tts.bat / Tern 插件调用。

并发安全：start/stop 用 run/ctl.lock 串行化，健康检查 + run/tts.pid 为唯一状态来源，
因此插件多窗口/热重载反复调用不会重复拉起第二个服务进程。
"""

import json
import os
import subprocess
import sys
import time
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))          # voice-lab/server
ROOT = os.path.dirname(HERE)                               # voice-lab
def _pick_python():
    for name in (".venv", ".venv-qwen"):
        candidate = os.path.join(ROOT, name, "Scripts", "python.exe")
        if os.path.exists(candidate):
            return candidate
    return sys.executable


PYTHON = _pick_python()
SERVER = os.path.join(HERE, "tts_server.py")
RUN_DIR = os.path.join(ROOT, "run")
LOG_DIR = os.path.join(ROOT, "logs")
PID_FILE = os.path.join(RUN_DIR, "tts.pid")
LOCK_FILE = os.path.join(RUN_DIR, "ctl.lock")
LOG_FILE = os.path.join(LOG_DIR, "tts.log")
DEFAULT_PORT = 8765
LOCK_STALE_S = 180


def health(port, timeout=1.0):
    try:
        with urllib.request.urlopen(f"http://127.0.0.1:{port}/health", timeout=timeout) as r:
            data = json.loads(r.read().decode("utf-8"))
            return data if data.get("ok") else None
    except Exception:
        return None


def _read_pid():
    try:
        with open(PID_FILE, "r", encoding="utf-8") as f:
            return int(f.read().strip())
    except (OSError, ValueError):
        return None


def _pid_alive(pid):
    if not pid:
        return False
    out = subprocess.run(["tasklist", "/FI", f"PID eq {pid}", "/NH"], capture_output=True)
    return str(pid).encode() in out.stdout


def _port_pids(port):
    """监听该端口的本地 PID（netstat），用于 PID 文件丢失或陈旧时兜底。"""
    pids = []
    try:
        out = subprocess.run(["netstat", "-ano", "-p", "tcp"], capture_output=True).stdout.decode("gbk", "replace")
        for line in out.splitlines():
            parts = line.split()
            if len(parts) >= 5 and parts[0].upper() == "TCP" and parts[3].upper() == "LISTENING":
                if parts[1].endswith(f":{port}"):
                    try:
                        pids.append(int(parts[4]))
                    except ValueError:
                        pass
    except OSError:
        pass
    return pids


def _acquire_lock(timeout_s=150):
    os.makedirs(RUN_DIR, exist_ok=True)
    t0 = time.time()
    while True:
        try:
            fd = os.open(LOCK_FILE, os.O_CREAT | os.O_EXCL | os.O_WRONLY)
            os.write(fd, str(os.getpid()).encode())
            os.close(fd)
            return True
        except FileExistsError:
            try:
                if time.time() - os.stat(LOCK_FILE).st_mtime > LOCK_STALE_S:
                    os.remove(LOCK_FILE)
                    continue
            except FileNotFoundError:
                continue
            if time.time() - t0 > timeout_s:
                return False
            time.sleep(0.1)


def _release_lock():
    try:
        os.remove(LOCK_FILE)
    except FileNotFoundError:
        pass


def _kill(pid):
    subprocess.run(["taskkill", "/PID", str(pid), "/T", "/F"], capture_output=True)


def _wait_port_down(port, timeout_s=10.0):
    t0 = time.time()
    while time.time() - t0 < timeout_s:
        if not health(port, timeout=0.3) and not _port_pids(port):
            return True
        time.sleep(0.1)
    return False


def start(port):
    os.makedirs(RUN_DIR, exist_ok=True)
    os.makedirs(LOG_DIR, exist_ok=True)
    if not _acquire_lock():
        print("another tts_ctl start/stop is still running (lock timeout)")
        return 1
    try:
        if health(port):
            print(f"TTS already running: http://127.0.0.1:{port} (pid {_read_pid() or '?'})")
            return 0
        pid = _read_pid()
        if pid and _pid_alive(pid):
            print(f"stale TTS process pid {pid} without /health; stopping it first")
            _kill(pid)
            _wait_port_down(port, 5)
        for stray in _port_pids(port):
            if stray != os.getpid():
                _kill(stray)
        if not _wait_port_down(port, 5):
            print(f"port {port} is still occupied; cannot start")
            return 1
        if not os.path.exists(PYTHON):
            print(f"missing python: {PYTHON}")
            return 1
        logf = open(LOG_FILE, "ab")
        flags = 0
        if sys.platform == "win32":
            flags = subprocess.DETACHED_PROCESS | subprocess.CREATE_NEW_PROCESS_GROUP | subprocess.CREATE_NO_WINDOW
        t0 = time.perf_counter()
        p = subprocess.Popen(
            [PYTHON, SERVER, "--port", str(port)],
            cwd=HERE,
            stdin=subprocess.DEVNULL,
            stdout=logf,
            stderr=subprocess.STDOUT,
            creationflags=flags,
            close_fds=True,
        )
        logf.close()
        with open(PID_FILE, "w", encoding="utf-8") as f:
            f.write(str(p.pid))
        print(f"starting TTS pid={p.pid}, waiting for /health ...", flush=True)
        for _ in range(900):
            h = health(port)
            if h:
                print(
                    f"TTS ready in {time.perf_counter() - t0:.2f}s: http://127.0.0.1:{port} "
                    f"voices={h.get('voices')} vram={h.get('gpu_mem_gb')}GB log={LOG_FILE}"
                )
                return 0
            if p.poll() is not None:
                try:
                    os.remove(PID_FILE)
                except OSError:
                    pass
                print(f"TTS exited early with code {p.returncode}; see {LOG_FILE}")
                return 1
            time.sleep(0.1)
        print(f"TTS did not become healthy in time; see {LOG_FILE}")
        return 1
    finally:
        _release_lock()


def stop(port):
    if not _acquire_lock():
        print("another tts_ctl start/stop is still running (lock timeout)")
        return 1
    try:
        pids = []
        pid = _read_pid()
        if pid:
            pids.append(pid)
        for p in _port_pids(port):
            if p not in pids:
                pids.append(p)
        killed = False
        for p in pids:
            if p != os.getpid() and _pid_alive(p):
                _kill(p)
                print(f"stopped TTS pid {p}")
                killed = True
        if not killed:
            print("no running TTS pid recorded")
        try:
            os.remove(PID_FILE)
        except OSError:
            pass
        if _wait_port_down(port, 10):
            if not health(port, timeout=0.3):
                return 0
        print(f"warning: port {port} still answers /health (stop it manually)")
        return 1
    finally:
        _release_lock()


def status(port):
    h = health(port)
    if h:
        print(f"running pid={_read_pid() or '?'} {json.dumps(h, ensure_ascii=False)}")
        return 0
    print(f"not running (no /health on 127.0.0.1:{port})")
    return 1


def main():
    cmd = sys.argv[1] if len(sys.argv) > 1 else "status"
    port = int(sys.argv[2]) if len(sys.argv) > 2 else DEFAULT_PORT
    if cmd == "start":
        return start(port)
    if cmd == "stop":
        return stop(port)
    if cmd == "status":
        return status(port)
    print("usage: tts_ctl.py start|stop|status [port]")
    return 2


if __name__ == "__main__":
    sys.exit(main())
