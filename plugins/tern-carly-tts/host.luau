--!strict
-- 控制面板块（host 半边）：服务状态、模型信息、音色列表全部来自服务 /health 上报；
-- 开关/音色/语速/自动念首句读写 tern.kv（与 window.luau 共享）。

local shared = require("./shared")
local ui = tern.ui

local TICK_MS = 1000

local function log(msg: string)
	tern.log.warn("carly-tts: " .. msg)
end

local function syncKv(state: any)
	state.enabled = shared.isEnabled()
	state.voice = shared.voice()
	state.speed = shared.speed()
end

local function scanDir(path: any): any
	local out: any = { dir = path, files = {}, weights = nil, exists = false }
	if type(path) ~= "string" or path == "" then
		return out
	end
	local ok, entries = pcall(tern.fs.list, path)
	if ok and type(entries) == "table" then
		out.exists = true
		for _, name in ipairs(entries) do
			local n = tostring(name)
			table.insert(out.files, n)
			if n:match("%.pth$") then
				out.weights = path .. "/" .. n
			end
		end
	end
	return out
end

local function consumeOpenSignal(state: any, cx: any)
	local ok, v = pcall(tern.kv.get, shared.OPEN_VOICES_KEY)
	if not ok or v == nil or v == false or v == "" then
		return
	end
	local ts = tonumber(v) or 0
	if state.lastOpenSignal ~= nil and ts <= state.lastOpenSignal then
		return
	end
	state.lastOpenSignal = ts
	state.showAllVoices = true
	state.message = nil
	pcall(tern.kv.set, shared.OPEN_VOICES_KEY, false)
	if state.alive and cx then
		cx:render()
	end
end

local function probeOnce(state: any, cx: any)
	if state.probing then
		return
	end
	state.probing = true
	local ok, err = pcall(function()
		tern.fetch(shared.URL .. "/health", { timeout_ms = 800 }, function(res: any, _freshCx: any)
			state.probing = false
			if not state.alive then
				return
			end
			local hok, info = shared.parseHealth(res)
			state.healthOk = hok
			state.healthInfo = info
			state.healthSummary = shared.healthSummary(info)
			if hok and type(info) == "table" then
				if info.voice_list ~= nil then
					shared.storeVoiceList(info.voice_list)
				end
				if info.voice_tags ~= nil then
					shared.storeVoiceTags(info.voice_tags)
				end
				if type(info.model_dir) == "string" and info.model_dir ~= "" and info.model_dir ~= state.scanDir then
					state.scanDir = info.model_dir
					state.modelScan = scanDir(info.model_dir)
				end
			end
			syncKv(state)
			if hok and state.busy == "starting" then
				state.busy = nil
			end
			cx:render()
		end)
	end)
	if not ok then
		state.probing = false
		state.healthOk = false
		state.healthInfo = nil
		state.healthSummary = "服务未运行"
		log("health fetch failed: " .. tostring(err))
		if state.alive then
			cx:render()
		end
	end
end

local function spawnPreview(state: any, cx: any, voice: string)
	local argv = shared.sayArgv(voice, shared.speed(), nil, true)
	state.message = "试听：" .. shared.voiceDisplay(voice)
	cx:render()
	local ok, err = pcall(function()
		tern.process.run(argv, { stdin = shared.previewSentence(voice), timeout_ms = 180000 }, function(res: any)
			if not state.alive then
				return
			end
			if res.status ~= 0 then
				state.message = "试听失败：" .. tostring(res.stderr):sub(1, 120)
				log("preview exit=" .. tostring(res.status) .. " " .. tostring(res.stderr):sub(1, 200))
				cx:render()
			end
		end)
	end)
	if not ok then
		log("preview spawn failed: " .. tostring(err))
	end
end

local function doPreview(state: any, cx: any, voice: string)
	if state.busy ~= nil then
		return
	end
	if not state.enabled then
		state.message = "语音已关闭，先开启语音再试听"
		cx:render()
		return
	end
	if state.healthOk then
		spawnPreview(state, cx, voice)
		return
	end
	state.busy = "starting"
	state.message = "服务未运行，正在启动后试听…"
	cx:render()
	local ok = pcall(function()
		tern.process.run(shared.ctlArgv("start"), { timeout_ms = 150000 }, function(res: any)
			if not state.alive then
				return
			end
			state.busy = nil
			if res.status == 0 then
				spawnPreview(state, cx, voice)
			else
				state.message = "启动失败，无法试听：" .. tostring(res.stderr):sub(1, 120)
			end
			probeOnce(state, cx)
		end)
	end)
	if not ok then
		state.busy = nil
		state.message = "无法启动服务"
		cx:render()
	end
end

local function doStop(state: any, cx: any)
	if state.busy ~= nil then
		return
	end
	shared.setEnabled(false)
	state.enabled = false
	state.busy = "stopping"
	state.message = "正在停止服务…"
	cx:render()
	pcall(function()
		tern.process.run(shared.ctlArgv("stop"), { timeout_ms = 40000 }, function(res: any)
			if not state.alive then
				return
			end
			state.busy = nil
			state.message = if res.status == 0 then "服务已停止" else "停止失败：" .. tostring(res.stderr):sub(1, 120)
			probeOnce(state, cx)
		end)
	end)
end

local function doStart(state: any, cx: any)
	if state.busy ~= nil then
		return
	end
	shared.setEnabled(true)
	state.enabled = true
	state.busy = "starting"
	state.message = "正在后台启动服务（约 11 秒）…"
	cx:render()
	pcall(function()
		tern.process.run(shared.ctlArgv("start"), { timeout_ms = 150000 }, function(res: any)
			if not state.alive then
				return
			end
			state.busy = nil
			state.message = if res.status == 0 then "服务已启动" else "启动失败：" .. tostring(res.stderr):sub(1, 120)
			probeOnce(state, cx)
		end)
	end)
end

local function doPower(state: any, cx: any)
	if state.busy ~= nil then
		return
	end
	if state.enabled and state.healthOk then
		doStop(state, cx)
	else
		doStart(state, cx)
	end
end

local function confirmLayer(state: any): any?
	local c = state.confirm
	if type(c) ~= "table" then
		return nil
	end
	local children: { any } = {
		ui.text(ui.span(tostring(c.message or ""), "muted")),
		ui.node("row", { key = "foot", gap = "sm", justify = "end", wrap = true }, {
			ui.button("取消", {
				key = "confirm-cancel",
				variant = "quiet",
				title = "取消操作，保持语音运行",
				actions = { click = "confirm_cancel" },
			}),
			ui.button(tostring(c.confirmLabel or "确认"), {
				key = "confirm-ok",
				variant = "danger",
				title = "确认" .. tostring(c.confirmLabel or "操作") .. "（不可撤销，可稍后重新开启）",
				actions = { click = "confirm_ok" },
			}),
		}),
	}
	local overlayNode = ui.node("overlay", {
		key = "ov",
		head = tostring(c.title or "确认"),
		size = "sm",
		modal = true,
		foot = "layer.ov.foot",
		actions = { outside = "close" },
	}, children)
	return ui.col({ overlayNode })
end

local function buildVoiceRow(state: any, id: string, keyPrefix: string): any
	local selected = state.voice == id
	local nameSpans: { any } = { ui.span(id, "code") }
	local tags = shared.voiceTags(id)
	for _, tag in ipairs(tags) do
		table.insert(nameSpans, ui.span("  #" .. tostring(tag), "warning"))
	end
	if selected then
		table.insert(nameSpans, ui.span("    当前默认", "accent"))
	end
	local nice = id
	return ui.node("row", { key = keyPrefix .. "-row-" .. id, gap = "sm", wrap = true }, {
		ui.text(nameSpans),
		ui.button("设为默认", {
			key = keyPrefix .. "-pick-" .. id,
			size = "sm",
			variant = if selected then "primary" else "default",
			disabled = if selected then "已是当前默认音色" else false,
			title = "把 " .. nice .. " 设为默认音色，之后所有 Carly 口播都用它",
			actions = { click = "voice=" .. id },
		}),
		ui.button("试听", {
			key = keyPrefix .. "-prev-" .. id,
			size = "sm",
			icon = "mic",
			disabled = if state.busy ~= nil then "操作进行中，请稍候" elseif not state.enabled then "先开启语音" else false,
			title = "用 " .. nice .. " 试听一句；只试听，不改变默认音色",
			actions = { click = "preview=" .. id },
		}),
	})
end

local function viewAllVoices(state: any): any
	local allVoices = shared.availableVoices()
	local rows: { any } = {}
	local countText = if #allVoices == 0 then "暂无音色缓存" else "共 " .. tostring(#allVoices) .. " 个音色"
	table.insert(rows, ui.node("row", { key = "all-head", gap = "sm", wrap = true, align = "center" }, {
		ui.button("返回主面板", {
			key = "back-main",
			size = "sm",
			icon = "arrow-left",
			title = "返回 Carly 语音主面板",
			actions = { click = "close_voices" },
		}),
		ui.text({
			ui.span("当前默认：", "muted"),
			ui.span(shared.voiceDisplay(state.voice), "strong"),
			ui.span("  " .. countText, "muted"),
		}),
	}))
	if state.message and state.message ~= "" then
		table.insert(rows, ui.text(ui.span(state.message, "accent")))
	end
	if #allVoices == 0 then
		table.insert(rows, ui.text(ui.span("服务未运行，暂无音色缓存；请先开启语音或启动本地 TTS 服务后再试。", "warning")))
	else
		for _, id in ipairs(allVoices) do
			table.insert(rows, buildVoiceRow(state, id, "allv"))
		end
	end
	local card = ui.card({
		ui.span("全部音色", "strong"),
		ui.span("  来自服务 /health 的 voice_list 与 voice_tags；点击「设为默认」或「试听」", "muted"),
	}, rows)
	return { main = ui.node("scroll", { key = "panel-scroll", report = true }, { ui.col({ card }) }) }
end

local function view(state: any, cx: any)
	if state.showAllVoices then
		local out: any = viewAllVoices(state)
		local layer = confirmLayer(state)
		if layer then
			out.layer = layer
		end
		return out
	end

	local enabled = state.enabled
	local healthOk = state.healthOk
	local busy = state.busy
	local on = enabled and healthOk
	local info = if healthOk and type(state.healthInfo) == "table" then state.healthInfo else nil
	local scan = state.modelScan or { exists = false, files = {}, weights = nil }

	local powerText = if busy == "starting" then "启动中…"
		elseif busy == "stopping" then "关闭中…"
		elseif on then "关闭语音"
		elseif enabled then "启动服务"
		elseif healthOk then "恢复口播"
		else "开启语音"
	local powerTitle = if busy == "starting" then "正在后台启动本地 TTS 服务（约 10–15 秒），请稍候"
		elseif busy == "stopping" then "正在停止本地 TTS 服务，请稍候"
		elseif on then "停止本地 TTS 服务并关闭 Carly 口播摘要（会先弹出二次确认）"
		elseif enabled then "本地语音已开启但服务尚未就绪：点击启动本地 TTS 服务"
		elseif healthOk then "本地 TTS 服务仍在运行：点击重新开启 Carly 口播摘要"
		else "启用 Carly 本地语音并启动本地 TTS 服务（约 10–15 秒）"
	local statusText = if busy == "stopping" then "正在停止…"
		elseif busy == "starting" then "正在启动"
		elseif on then "运行中 · 开"
		elseif enabled then "已开启，服务未就绪"
		elseif healthOk then "口播已关闭（服务仍在运行）"
		else "已关闭"
	local statusTone = if on then "success" elseif enabled or healthOk or busy ~= nil then "warning" else "muted"

	local allVoices = shared.availableVoices()
	local voiceTotal = #allVoices
	if info and info.voices ~= nil then
		voiceTotal = math.max(voiceTotal, tonumber(info.voices) or 0)
	end
	-- 一级页面只展示当前默认音色（完整列表去二级面板）
	local curTags = shared.voiceTags(state.voice)
	local curTagText = if #curTags > 0 then "#" .. table.concat(curTags, " #") else ""
	local curVoiceSpans: { any } = {
		ui.span("当前默认：", "muted"),
		ui.span(state.voice, "code"),
	}
	for _, tag in ipairs(curTags) do
		table.insert(curVoiceSpans, ui.span("  #" .. tostring(tag), "warning"))
	end

	local serviceText = "已停止"
	if healthOk then
		serviceText = "健康 · " .. shared.URL
	elseif enabled then
		serviceText = "未就绪（等待自动启动或点击启动）"
	elseif state.busy == "stopping" then
		serviceText = "正在停止服务…"
	end
	local messageNode = ui.text(ui.span("Carly 在正文前调用 speak() 口播 1-2 句摘要；默认不自动朗读全文。", "muted"))
	if state.message and state.message ~= "" then
		messageNode = ui.text(ui.span(state.message, "accent"))
	end

	-- 概览统计
	local gpuName = if info and info.gpu_name ~= nil then tostring(info.gpu_name) else nil
	local modelName = if info and info.model_name ~= nil then tostring(info.model_name) else "—"
	local serviceValue = if busy == "starting" then "启动中" elseif busy == "stopping" then "停止中" elseif on then "运行中" elseif enabled then "未就绪" elseif healthOk then "服务残留" else "已关闭"
	local stats = ui.stats({
		{
			label = "服务",
			value = serviceValue,
			sub = if healthOk then shared.URL else "未运行",
			tone = if on then "success" elseif enabled or healthOk or busy ~= nil then "warning" else "muted",
		},
		{
			label = "当前音色",
			value = state.voice,
			sub = if curTagText ~= "" then curTagText else "默认音色",
			tone = "accent",
		},
		{
			label = "语速",
			value = shared.speedText(state.speed),
			sub = "摘要口播",
		},
		{
			label = "显存",
			value = if info and info.gpu_mem_gb ~= nil then tostring(info.gpu_mem_gb) .. " GB" else "—",
			sub = if info and info.gpu_reserved_gb ~= nil then "保留 " .. tostring(info.gpu_reserved_gb) .. " GB" else gpuName,
			title = gpuName,
		},
		{
			label = "已运行",
			value = if info and info.uptime_s ~= nil then shared.fmtUptime(info.uptime_s) else "—",
			sub = if info and info.load_s ~= nil then "加载 " .. tostring(info.load_s) .. " s" else nil,
		},
		{
			label = "音色库",
			value = tostring(voiceTotal) .. " 个",
			sub = modelName,
		},
	})

	-- 服务状态详情
	local pidText = if info and info.pid ~= nil then tostring(info.pid) else "—"
	local deviceText = "—"
	if info then
		deviceText = string.upper(tostring(info.device or "cuda"))
		if info.gpu_name ~= nil then
			deviceText = deviceText .. " · " .. tostring(info.gpu_name)
		end
		if info.gpu_total_gb ~= nil then
			deviceText = deviceText .. " · 总显存 " .. tostring(info.gpu_total_gb) .. " GB"
		end
	end
	local memText = "—"
	if info and info.gpu_mem_gb ~= nil then
		memText = tostring(info.gpu_mem_gb) .. " GB"
		if info.gpu_reserved_gb ~= nil then
			memText = memText .. "（保留 " .. tostring(info.gpu_reserved_gb) .. " GB）"
		end
	end
	local loadText = "—"
	if info then
		loadText = (if info.load_s ~= nil then tostring(info.load_s) .. " s" else "—")
			.. " / "
			.. (if info.warmup_s ~= nil then tostring(info.warmup_s) .. " s" else "—")
	end
	local uptimeText = if info and info.uptime_s ~= nil then shared.fmtUptime(info.uptime_s) else "—"

	local statusRows = {
		{ "状态", ui.span(statusText, statusTone) },
		{ "健康检查", if healthOk then "通过（" .. shared.URL .. "/health）" elseif enabled then "未通过（服务未就绪）" else "未运行" },
		{ "服务地址", shared.URL },
		{ "服务接口", "/health · POST /speak · POST /speak/stream" },
		{ "进程 PID", pidText },
		{ "设备", deviceText },
		{ "显存占用", memText },
		{ "加载 / 预热", loadText },
		{ "已运行", uptimeText },
		{ "当前音色", state.voice .. (if curTagText ~= "" then " " .. curTagText else "") },
		{ "语速", shared.speedText(state.speed) },
		{ "日志文件", ui.path(shared.LOG_FILE) },
		{ "服务脚本", ui.path(shared.SERVER) },
		{ "口播客户端", ui.path(shared.SAY) },
	}

	-- 模型信息（全部来自服务 /health，不写死模型名/路径）
	local weightsValue: any = "—"
	if info and info.weights_file ~= nil and tostring(info.weights_file) ~= "" then
		weightsValue = ui.path(tostring(info.weights_file))
		if info.weights_mb ~= nil then
			weightsValue = { ui.path(tostring(info.weights_file)), ui.span("  " .. shared.fmtMB(info.weights_mb), "muted") }
		end
	end
	local modelSizeText = "—"
	if info and info.model_size_mb ~= nil then
		modelSizeText = shared.fmtMB(info.model_size_mb)
		if info.weights_mb ~= nil then
			modelSizeText = modelSizeText .. "（含权重 " .. shared.fmtMB(info.weights_mb) .. "）"
		end
	end
	local modelDirValue: any = "—"
	if info and type(info.model_dir) == "string" and info.model_dir ~= "" then
		modelDirValue = ui.path(info.model_dir)
	end
	local voicesDirValue: any = "—"
	if info and type(info.voices_dir) == "string" and info.voices_dir ~= "" then
		voicesDirValue = { ui.path(info.voices_dir), ui.span("  " .. tostring(voiceTotal) .. " 个音色文件", "muted") }
	end
	local modelFileList = "—"
	if scan.exists and #scan.files > 0 then
		modelFileList = table.concat(scan.files, " · ")
	end
	local pythonValue: any = "—"
	if info and type(info.python) == "string" and info.python ~= "" then
		pythonValue = ui.path(info.python)
		if info.python_version ~= nil then
			pythonValue = { ui.path(info.python), ui.span("  Python " .. tostring(info.python_version), "muted") }
		end
	end
	local frameworkText = "—"
	if info and (info.torch ~= nil or info.cuda ~= nil) then
		frameworkText = "PyTorch " .. tostring(info.torch or "?")
		if info.cuda ~= nil then
			frameworkText = frameworkText .. " · CUDA " .. tostring(info.cuda)
		end
	end
	local sampleRateText = if info and info.sample_rate ~= nil then tostring(info.sample_rate) .. " Hz" else "—"
	local modelRows = {
		{ "模型名称", modelName },
		{ "模型目录", modelDirValue },
		{ "权重文件", weightsValue },
		{ "模型大小", modelSizeText },
		{ "音色目录", voicesDirValue },
		{ "模型文件", modelFileList },
		{ "采样率", sampleRateText },
		{ "推理设备", deviceText },
		{ "推理框架", frameworkText },
		{ "Python 环境", pythonValue },
	}

	local speedSlider = ui.node("slider", {
		key = "speed-slider",
		label = "语速调节（拖动后松开生效）",
		value = state.speed,
		min = shared.SPEED_MIN,
		max = shared.SPEED_MAX,
		step = shared.SPEED_STEP,
		unit = "×",
		variant = "accent",
		ticks = 6,
		title = string.format("调节默认语速：%.1f–%.1f×，步长 %.2f", shared.SPEED_MIN, shared.SPEED_MAX, shared.SPEED_STEP),
	})

	local content = ui.col({
		ui.card({
			ui.span("本地语音开关", "strong"),
		}, {
			ui.node("row", { key = "status-row", gap = "sm", wrap = true }, {
				ui.badge(statusText, statusTone),
				ui.text({
					ui.span("服务状态：", "muted"),
					ui.span(serviceText, statusTone),
				}),
			}),
			ui.text(ui.span(shared.healthSummary(if healthOk then state.healthInfo else nil), "muted")),
			ui.node("row", { key = "power-row", gap = "sm", wrap = true }, {
				ui.button(powerText, {
					key = "power",
					icon = "mic",
					variant = if on then "danger" else "primary",
					busy = busy == "starting",
					disabled = busy ~= nil,
					title = powerTitle,
					actions = { click = "power" },
				}),
				ui.button("试听当前音色", {
					key = "preview-cur",
					icon = "mic",
					disabled = if busy ~= nil then "操作进行中，请稍候" elseif not enabled then "先开启语音" else false,
					title = "用当前默认音色 " .. shared.voiceDisplay(state.voice) .. " 试听一句；不会改动默认音色",
					actions = { click = "preview_cur" },
				}),
			}),
			messageNode,
		}),
		stats,
		ui.card({
			ui.span("音色", "strong"),
			ui.span("  音色库共 " .. tostring(voiceTotal) .. " 个", "muted"),
		}, {
			ui.node("row", { key = "current-voice-row", gap = "sm", wrap = true, align = "center" }, {
				ui.text(curVoiceSpans),
				ui.button("浏览全部音色（" .. tostring(voiceTotal) .. "）→", {
					key = "open-all-voices",
					icon = "list",
					variant = "primary",
					title = "打开二级面板：查看全部 " .. tostring(voiceTotal) .. " 个音色与标签，设为默认或试听",
					actions = { click = "open_voices" },
				}),
			}),
		}),
		ui.card({
			ui.span("语速", "strong"),
			ui.span("  当前 " .. shared.speedText(state.speed) .. " · 拖动调节范围 " .. string.format("%.1f–%.1f×（步长 %.2f）", shared.SPEED_MIN, shared.SPEED_MAX, shared.SPEED_STEP), "muted"),
		}, {
			speedSlider,
		}),
		ui.card({
			ui.span("服务状态", "strong"),
			ui.span("  实时来自 /health 探测", "muted"),
		}, {
			ui.kv(statusRows),
		}),
		ui.card({
			ui.span("模型信息", "strong"),
			ui.span("  由服务 /health 上报（换模型无需改插件）", "muted"),
		}, {
			ui.kv(modelRows),
		}),
	})
	local out: any = { main = ui.node("scroll", { key = "panel-scroll", report = true }, { content }) }
	local layer = confirmLayer(state)
	if layer then
		out.layer = layer
	end
	return out
end

tern.block.define("panel", {
	init = function(cx: any, _args: { string }, _saved: any): any
		local state: any = {
			enabled = shared.isEnabled(),
			voice = shared.voice(),
			speed = shared.speed(),
			healthOk = false,
			healthInfo = nil,
			healthSummary = "检测中…",
			busy = nil,
			message = nil,
			probing = false,
			alive = true,
			modelScan = { exists = false, files = {}, weights = nil },
			scanDir = nil,
			showAllVoices = false,
			confirm = nil,
			lastOpenSignal = 0,
		}
		consumeOpenSignal(state, cx)
		probeOnce(state, cx)
		local function tick()
			if not state.alive then
				return
			end
			consumeOpenSignal(state, cx)
			probeOnce(state, cx)
			tern.timer(TICK_MS, tick)
		end
		tern.timer(TICK_MS, tick)
		return state
	end,

	view = view,

	title = function(state: any): string
		if state and state.showAllVoices then
			return "Carly 语音 · 全部音色"
		end
		return "Carly 语音"
	end,

	unmount = function(state: any, _cx: any)
		state.alive = false
	end,

	event = function(state: any, ev: any, cx: any)
		local etype = tostring(ev.ev or "")
		if etype == "change" or etype == "input" then
			local v = tonumber(ev.value)
			if v then
				shared.setSpeed(v)
				state.speed = shared.speed()
				state.message = "语速：" .. shared.speedText(state.speed)
				cx:render()
			end
			return
		end
		if etype ~= "action" then
			return
		end
		local raw = tostring(ev.act or "")
		local value = ev.value
		if not string.find(raw, "=", 1, true) and value ~= nil and tostring(value) ~= "" then
			raw = raw .. "=" .. tostring(value)
		end
		if raw == "open_voices" then
			state.showAllVoices = true
			state.message = nil
			cx:render()
			return
		end
		if raw == "close_voices" then
			state.showAllVoices = false
			state.message = nil
			cx:render()
			return
		end
		if raw == "power" then
			if state.enabled and state.healthOk then
				state.confirm = {
					kind = "stop",
					title = "关闭本地语音？",
					message = "将停止本地 TTS 服务并关闭 Carly 的口播摘要；之后可以随时重新开启。",
					confirmLabel = "关闭语音",
				}
				state.message = nil
				cx:render()
			else
				doPower(state, cx)
			end
			return
		end
		if raw == "confirm_ok" then
			local c = state.confirm
			state.confirm = nil
			if type(c) == "table" and tostring(c.kind or "") == "stop" then
				doStop(state, cx)
			else
				cx:render()
			end
			return
		end
		if raw == "confirm_cancel" or raw == "close" or raw == "close_overlay" then
			state.confirm = nil
			cx:render()
			return
		end
		if raw == "preview_cur" then
			syncKv(state)
			doPreview(state, cx, state.voice)
			return
		end
		local voiceId = string.match(raw, "^voice=(.+)$")
		if voiceId then
			shared.setVoice(voiceId)
			syncKv(state)
			state.message = "默认音色：" .. shared.voiceDisplay(state.voice)
			cx:render()
			return
		end
		local previewId = string.match(raw, "^preview=(.+)$")
		if previewId then
			syncKv(state)
			doPreview(state, cx, previewId)
			return
		end
	end,
})
