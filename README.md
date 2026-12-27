# tern-carly-tts

Tern 的 **Carly 本地语音** 插件 + 本地常驻 TTS 服务（默认模型 **Kokoro-82M v1.1-zh**）。

- Carly 每轮回复正文前，用口语摘要调用本地 TTS 朗读；长任务可在阶段节点插入进度播报。
- Tern 插件提供控制面板、独立底部组件、101 个音色浏览与标签、语速滑块（0.5–2.0×，步长 0.05）以及关闭语音二次确认。
- 插件**不写死模型**：模型信息、音色列表与音色标签全部由服务 `/health` 上报；更换模型时保持接口即可继续使用插件。

> 模型权重不提交到本仓库（327 MB 超过 GitHub 单文件限制），用脚本下载即可。

---

## 1. 模型选型

| 候选 | 实测 RTF | 首音延迟 | 显存 | 结论 |
| --- | --- | --- | --- | --- |
| **Kokoro-82M v1.1-zh（PyTorch GPU）** | **0.035–0.14** | **0.12–0.3 s** | **~0.59 GB** | **选用**：实时对话够快、显存小、101 个中文/英文音色 |
| sherpa-onnx Kokoro int8（CPU） | ~0.93 | 11 字需 1.6–2.0 s | CPU | 太慢，不适合实时口播 |
| Qwen3-TTS 0.6B | ~3.5 | 11 字需 9–12 s | 数 GB | Windows/CUDA 环境下过慢，放弃 |

选型说明：

- 模型：`hexgrad/Kokoro-82M-v1.1-zh`（82M 参数，24 kHz，101 个音色 `.pt`，权重 327.2 MB，含 voices 共 ~380 MB）。
- 实测硬件：RTX 4060 Laptop 8GB、Windows 11、Python 3.13.9、PyTorch 2.12.1+cu130。
- 模型加载 2.7–3.5 s，CUDA 预热 ~1.8 s，服务冷启动到 `/health` 就绪约 11–12 s；常驻显存 0.576 GB。
- 生成 11 字短句首音 0.25 s 左右，RTF 0.09–0.14；41 字长句首帧低至 0.12 s，RTF 0.04 左右。
- 这是中文模型，未挂英文 G2P；`say.py --strip-md` 会先去掉 Markdown/代码/英文单词，只朗读中文、数字与标点。
- 模型权重许可证以上游 `hexgrad/Kokoro-82M-v1.1-zh` 模型卡为准，本仓库不包含权重。

---

## 2. 环境要求

| 项目 | 要求 / 实测版本 |
| --- | --- |
| 系统 | Windows 10/11 x64（`say.py` 用 `winsound` 播放，`tts_ctl.py` 用 Windows 进程/端口管理） |
| GPU | NVIDIA CUDA 显卡；实测 RTX 4060 Laptop 8GB，占用 ~0.6 GB |
| Python | 3.13.9，虚拟环境目录名固定为 `.venv-qwen` |
| PyTorch | 2.12.1+cu130（CUDA 13.0），torchaudio 2.11.0+cu130 |
| 关键依赖 | `kokoro==0.9.4`、`misaki[zh]==0.9.4`、`numpy`、`huggingface_hub` |
| Tern | 1.0.4+（需要 `tern.carly.context`、`tern.carly.export`、plugin widget 等 API） |
| 端口 | `127.0.0.1:8765`（仅监听本机） |
| 磁盘 | 模型 ~380 MB + Python 环境（torch 等约数 GB） |

---

## 3. 快速配置（换机器）

```powershell
# 1) 克隆到任意英文路径（下面以 D:\26code\voice-lab 为例，目录名可换）
git clone https://github.com/meisijiya/tern-carly-tts.git D:\26code\voice-lab
cd D:\26code\voice-lab

# 2) 创建虚拟环境并安装依赖（必须叫 .venv-qwen）
python -m venv .venv-qwen
.\.venv-qwen\Scripts\python.exe -m pip install --upgrade pip
.\.venv-qwen\Scripts\python.exe -m pip install -r requirements.txt

# 3) 下载模型权重到 models\Kokoro-82M-v1.1-zh（约 380 MB）
.\.venv-qwen\Scripts\python.exe scripts\download_model.py

# 4) 安装 Tern 插件（创建 .path 链接，无需复制代码）
tern plugin link D:\26code\voice-lab\plugins\tern-carly-tts

# 5) 启动服务（约 11–12 秒就绪）并自检
server\start_tts.bat
.\.venv-qwen\Scripts\python.exe server\verify_tts.py
```

也可以直接运行 `scripts\setup.ps1` 自动完成第 2、3 步（需先装好 Python 与 CUDA 版 PyTorch 对应的 pip 源）。

### 模型目录结构

```text
models/
└─ Kokoro-82M-v1.1-zh/
   ├─ config.json
   ├─ kokoro-v1_1-zh.pth      # 327.2 MB 权重
   └─ voices/                 # 101 个 .pt 音色文件
```

如果 `scripts/download_model.py` 访问 HuggingFace 慢，可从 ModelScope 搜索同名模型 `Kokoro-82M-v1.1-zh` 下载后，把文件放到上面同样的目录结构。

### 运行时目录（不提交）

```text
logs\tts.log     服务日志
run\tts.pid      服务 PID
run\say.lock     播放互斥锁
out\             测试 WAV 输出
```

---

## 4. 启动 / 停止 / 自检

```powershell
server\start_tts.bat                 # 后台启动（约 11–12 秒，已在运行则直接提示）
server\stop_tts.bat                  # 停止服务并等待端口关闭
.\.venv-qwen\Scripts\python.exe server\tts_ctl.py status
.\.venv-qwen\Scripts\python.exe server\verify_tts.py
.\.venv-qwen\Scripts\python.exe server\say.py "你好，我是本地语音助手。"
.\.venv-qwen\Scripts\python.exe server\say.py --voice zm_010 --speed 1.2 "换个男声，稍微快一点。"
```

> Tern 插件面板里点击「开启语音」也会自动拉起服务；关闭语音会停止服务并写入 kv。

---

## 5. HTTP 接口（127.0.0.1:8765）

- `GET /health`：返回服务、模型、设备与音色信息（插件面板/组件栏全部读取它）：

```json
{
  "ok": true, "model_loaded": true,
  "model_name": "Kokoro-82M-v1.1-zh",
  "model_dir": "D:\\...\\models\\Kokoro-82M-v1.1-zh",
  "weights_file": "D:\\...\\kokoro-v1_1-zh.pth",
  "weights_mb": 327.2, "model_size_mb": 380.1,
  "voices_dir": "D:\\...\\voices",
  "voice_list": ["af_maple", "af_sol", "bf_vale", "zf_001", "..."],
  "voice_tags": {"zf_001": ["自然"], "zf_079": ["低沉女声"], "...": ["..."]},
  "voices": 101, "sample_rate": 24000,
  "device": "cuda", "gpu_name": "NVIDIA GeForce RTX 4060 Laptop GPU",
  "gpu_mem_gb": 0.576, "gpu_reserved_gb": 0.7, "gpu_total_gb": 8.0,
  "load_s": 2.8, "warmup_s": 1.8, "uptime_s": 120.5,
  "pid": 20560, "port": 8765,
  "python": "D:\\...\\.venv-qwen\\Scripts\\python.exe", "python_version": "3.13.9",
  "torch": "2.12.1+cu130", "cuda": "13.0"
}
```

- `POST /speak`：`{"text": "...", "voice": "zf_001", "speed": 1.0}` → `audio/wav`（整段）。
- `POST /speak/stream`：同上，返回 `application/x-ndjson`，每句一行 `{index, sr, wav(base64)}`，供播放器边合成边播。
- `voice` 必须在 `voice_list` 中；`speed` 范围 `0.3–3.0`；出错返回 HTTP 400 JSON。

---

## 6. Tern 插件

### 安装与数据

- 插件目录：`plugins\tern-carly-tts\`（`plugin.toml`、`window.luau`、`host.luau`、`shared.luau`）。
- 安装：`tern plugin link <仓库路径>\plugins\tern-carly-tts`；卸载：`tern plugin unlink carly-tts`。
- 插件 kv 数据：`%LOCALAPPDATA%\Tern\plugin-data\carly-tts\kv.json`。
- 日志：`%LOCALAPPDATA%\Tern\Logs\tern.log` / `tern-daemon.log`。

### 面板（Tab 内 plugin block）

- 顶部：开关（开启/关闭语音，关闭会弹二次确认）、当前音色试听。
- 概览：服务状态、当前音色、语速、显存、已运行时长、音色库数量。
- 音色：只显示当前默认音色（id + `#标签`）与「浏览全部音色（101）→」。
- 二级面板：全部 101 个音色（来自 `/health.voice_list`），每行 `id + #标签 + 设为默认 / 试听`，顶部可返回。
- 语速：0.5–2.0× 滑块（步长 0.05），松开生效。
- 服务状态：PID、设备、显存、加载/预热、/health 地址、接口说明、日志/脚本路径等。
- 模型信息：模型名、目录、权重文件、模型文件清单、采样率、推理框架、Python 环境等，全部来自 `/health`。

### 底部组件（widget）

- 组件栏里独立的 `carly-tts/voice` 卡片；悬停显示状态、服务、运行时长、显存、采样率、音色（试听/换一个/全部）、语速滑块、模型与模型位置。
- 点击卡片/卡片命令打开控制面板；关闭服务有 5 秒内二次确认（再次点击「确认关闭」）。

### 命令与配置

- 命令：`plugin.carly-tts.panel`（打开面板）、`toggle`（开/关）、`preview`（试听当前音色）、`next_voice`（换下一个音色）、`add_widget`（把语音放进组件栏）。
- kv 键（多窗口共享）：
  - `carly_tts_enabled`：总开关（默认 `true`）
  - `carly_tts_voice`：当前默认音色 id（默认 `zf_001`，需在 `voice_list` 内）
  - `carly_tts_speed`：默认语速（默认 `1.0`，UI 0.5–2.0，服务端 0.3–3.0）
  - `carly_tts_voice_list`：缓存的服务音色列表
  - `carly_tts_voice_tags`：缓存的音色标签

### Carly 调用方式

- `window.luau` 通过 `tern.carly.export("speak", ...)` 导出 `plugins["carly-tts"].speak(text)`：
  - 返回 `true`：首帧开始播放（最多等 1.5 s）；`false`：语音关闭或服务未就绪（服务未就绪时会后台拉起）。
  - 一轮对话可多次调用（进度 + 最终摘要）；播放由 `say.py` 锁串行，**每段请控制在 30 秒以内**，同文本 60 秒内去重。
- 同时通过 `tern.carly.context` 注入指令：回复正文前调用 `speak()` 播 1–2 句口语摘要；长任务阶段节点可先播 ≤20 字进度。

---

## 7. 音色标签

`voice_tags.json` 给部分有特点的音色打标签（非全部），服务启动时读取并通过 `/health.voice_tags` 返回：

```json
{
  "zf_001": ["自然"], "zf_002": ["清亮"], "zf_003": ["柔和"],
  "zf_005": ["明快"], "zm_010": ["沉稳"],
  "zf_079": ["低沉女声"], "zf_074": ["高音女声"],
  "zm_014": ["低沉男声"], "zm_020": ["高音男声"],
  "zf_048": ["慢节奏"], "zf_021": ["快节奏"],
  "af_maple": ["英文"], "af_sol": ["英文"], "bf_vale": ["英文"]
}
```

- 标签由批量合成 98 个中文音色的中位 F0 / 时长挑选，3 个英文音色显式标「英文」。
- 新增/修改标签后重启服务即可生效；插件会自动从 `/health` 缓存。

---

## 8. 换模型适配

插件只读接口，不写死模型：新后端只需提供相同的 `GET /health`、`POST /speak`、`POST /speak/stream` 字段，并继续使用 `.venv-qwen` 和 `server/` 的启动脚本约定；面板/组件会自动显示新模型信息与音色。
