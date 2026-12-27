--!strict
-- carly-tts window 半边：
--  1) 以 /health 真实探测 + tts_ctl 启停管理本地服务（多实例/重载幂等）
--  2) 状态栏按钮（点击打开控制面板）与命令面板命令
--  3) Carly 主动口播摘要：导出 speak()，并在正文前播报 1-2 句摘要（默认模式）
--  4) 可选“自动念首句”（默认关闭，不再自动朗读全文）

local shared = require("./shared")

local TICK_MS = 800
local STABLE_TICKS = 2

local healthOk = false
local healthInfo: any = nil
local probing = false
local starting = false
local stopping = false
local lastStartAt = -100000.0
local pendingAfter: (() -> ())? = nil
local speakSeq = 0
local pendingStopUntil = 0
local PENDING_STOP_MS = 5000

local function log(msg: string)
	tern.log.warn("carly-tts: " .. msg)
end

-- ---------- 服务健康探测 / 启停 ----------

local function probe()
	if probing then
		return
	end
	probing = true
	local ok, err = pcall(function()
		tern.fetch(shared.URL .. "/health", { timeout_ms = 800 }, function(res: any)
			probing = false
			local hok, info = shared.parseHealth(res)
			local changed = hok ~= healthOk
			healthOk = hok
			healthInfo = info
			if changed then
				pcall(tern.chrome.refresh)
			end
		end)
	end)
	if not ok then
		probing = false
		healthOk = false
		healthInfo = nil
		log("probe failed: " .. tostring(err))
	end
end

local function ensureStart()
	if starting then
		return
	end
	local now = tern.now()
	if now - lastStartAt < 8000 then
		return
	end
	starting = true
	lastStartAt = now
	local ok = pcall(function()
		tern.process.run(shared.ctlArgv("start"), { timeout_ms = 150000 }, function(res: any)
			starting = false
			if res.status ~= 0 then
				log("ensure start failed: " .. tostring(res.stderr):sub(1, 200))
			end
			probe()
		end)
	end)
	if not ok then
		starting = false
		log("ensure start spawn failed")
	end
end

local function startService(cx: any?, after: (() -> ())?)
	if starting or stopping then
		if after then
			pendingAfter = after
		end
		if cx then
			pcall(function()
				cx:toast("info", "本地语音：操作进行中…")
			end)
		end
		return
	end
	shared.setEnabled(true)
	starting = true
	lastStartAt = tern.now()
	pcall(tern.chrome.refresh)
	if cx then
		pcall(function()
			cx:toast("info", "本地语音：正在开启服务…")
		end)
	end
	local ok = pcall(function()
		tern.process.run(shared.ctlArgv("start"), { timeout_ms = 150000 }, function(res: any, freshCx: any)
			starting = false
			probe()
			pcall(tern.chrome.refresh)
			local okStart = res.status == 0
			if freshCx then
				pcall(function()
					freshCx:toast(
						if okStart then "success" else "error",
						if okStart then "本地语音已开启" else "本地语音启动失败",
						if okStart then nil else tostring(res.stderr):sub(1, 120)
					)
				end)
			end
			if okStart and after then
				pcall(after)
			end
			local pa = pendingAfter
			pendingAfter = nil
			if okStart and pa then
				pcall(pa)
			end
		end)
	end)
	if not ok then
		starting = false
		log("start spawn failed")
	end
end

local function stopService(cx: any?)
	if starting or stopping then
		if cx then
			pcall(function()
				cx:toast("info", "本地语音：操作进行中…")
			end)
		end
		return
	end
	shared.setEnabled(false)
	stopping = true
	pcall(tern.chrome.refresh)
	if cx then
		pcall(function()
			cx:toast("info", "本地语音：正在关闭服务…")
		end)
	end
	local ok = pcall(function()
		tern.process.run(shared.ctlArgv("stop"), { timeout_ms = 40000 }, function(res: any, freshCx: any)
			stopping = false
			probe()
			pcall(tern.chrome.refresh)
			if freshCx then
				pcall(function()
					freshCx:toast(
						if res.status == 0 then "success" else "error",
						if res.status == 0 then "本地语音已关闭" else "关闭语音失败",
						if res.status == 0 then nil else tostring(res.stderr):sub(1, 120)
					)
				end)
			end
		end)
	end)
	if not ok then
		stopping = false
		log("stop spawn failed")
	end
end

-- ---------- 播放（非阻塞；say.py 内部有跨进程播放锁 + 60s 同句去重） ----------

local function spawnSay(text: string, voice: string, speed: number, readyFile: string?, cb: any?, force: boolean?): boolean
	local argv = shared.sayArgv(voice, speed, readyFile, force)
	local ok, err = pcall(function()
		tern.process.run(argv, { stdin = text, timeout_ms = 180000 }, function(res: any, freshCx: any)
			if res.status ~= 0 then
				log("say.py exit=" .. tostring(res.status) .. " " .. tostring(res.stderr):sub(1, 200))
			end
			if cb then
				cb(res, freshCx)
			end
		end)
	end)
	if not ok then
		log("say spawn failed: " .. tostring(err))
		return false
	end
	return true
end

local function playCurrent(text: string)
	spawnSay(text, shared.voice(), shared.speed(), nil, nil, nil)
end

local function playPreview(text: string)
	spawnSay(text, shared.voice(), shared.speed(), nil, nil, true)
end

local function toastInfo(cx: any?, level: string, text: string, sub: string?)
	if not cx then
		return
	end
	pcall(function()
		cx:toast(level, text, sub)
	end)
end

-- 停止服务前的二次确认（窗口半边可用 cx:pick 弹选择框）
local function confirmStop(cx: any, onConfirm: () -> ())
	if type(cx) == "table" and type(cx.pick) == "function" then
		local ok, err = pcall(function()
			cx:pick({
				placeholder = "关闭本地语音？",
				icon = "mic",
				items = {
					{ label = "取消", detail = "保持语音运行" },
					{ label = "确认关闭", detail = "停止本地 TTS 服务并关闭 Carly 口播摘要" },
				},
			}):next(function(item: any, _err: any, _freshCx: any)
				if item and tostring(item.label or "") == "确认关闭" then
					onConfirm()
				end
			end)
		end)
		if ok then
			return
		end
		toastInfo(cx, "error", "无法弹出确认窗口", tostring(err))
		return
	end
	-- 兜底：两段式确认（5 秒内再次触发才执行）
	local now = tern.now()
	if now <= pendingStopUntil then
		pendingStopUntil = 0
		onConfirm()
	else
		pendingStopUntil = now + PENDING_STOP_MS
		toastInfo(cx, "info", "再点一次确认关闭", "5 秒内再次操作才会停止本地语音服务")
	end
end

local function previewCurrent(cx: any?)
	local v = shared.voice()
	local function go()
		playPreview(shared.previewSentence(v))
	end
	if not shared.isEnabled() then
		toastInfo(cx, "info", "语音已关闭，先在控制面板开启语音")
		return
	end
	if healthOk then
		go()
		toastInfo(cx, "info", "试听音色：" .. shared.voiceDisplay(v))
	else
		toastInfo(cx, "info", "服务未运行，正在启动后试听…")
		startService(cx, go)
	end
end

local function cycleVoice(cx: any?)
	local list = shared.availableVoices()
	if #list == 0 then
		return
	end
	local cur = shared.voice()
	local idx = 0
	for i, id in ipairs(list) do
		if id == cur then
			idx = i
			break
		end
	end
	local nextId = list[(idx % #list) + 1] or list[1]
	shared.setVoice(nextId)
	pcall(tern.chrome.refresh)
	toastInfo(cx, "info", "Carly 语音音色：" .. shared.voiceDisplay(nextId))
end

-- ---------- 主循环 ----------

local lastChromeSig = ""

local function chromeSig(): string
	local enabled = shared.isEnabled()
	local on = enabled and healthOk
	local info = if on and type(healthInfo) == "table" then healthInfo else nil
	local uptimeBucket = "-"
	if info and info.uptime_s ~= nil then
		uptimeBucket = tostring(math.floor((tonumber(info.uptime_s) or 0) / 2))
	end
	return table.concat({
		if on then "1" elseif enabled then "2" else "0",
		shared.voice(),
		string.format("%.2f", shared.speed()),
		if info and info.pid ~= nil then tostring(info.pid) else "-",
		uptimeBucket,
	}, "|")
end

local function tick(cx: any)
	pcall(probe)

	local enabled = shared.isEnabled()
	if enabled and not healthOk then
		ensureStart()
	end

	local sig = chromeSig()
	if sig ~= lastChromeSig then
		lastChromeSig = sig
		pcall(tern.chrome.refresh)
	end

	tern.timer(TICK_MS, function(nextCx: any)
		tick(nextCx)
	end)
end

-- ---------- 命令面板 ----------

tern.command({
	id = "panel",
	title = "Carly 语音：打开控制面板",
	description = "服务开关、音色切换试听与语速设置",
	icon = "mic",
	run = function(cx: any)
		local kind = "carly-tts.panel"
		local ok, list = pcall(function()
			return cx.session:panes()
		end)
		if ok and type(list) == "table" then
			for _, p in ipairs(list) do
				if p.block == kind or p.kind == kind or p.program == kind then
					local fok = pcall(function()
						cx.layout:focus(p.pane)
					end)
					if fok then
						return
					end
				end
			end
		end
		local pane = cx:new_block(kind, nil, "beside")
		if pane == nil then
			cx:toast("error", "Carly 语音面板没有加载", "检查插件 host.luau 是否就绪")
		end
	end,
})

tern.command({
	id = "toggle",
	title = "Carly 语音：开 / 关",
	description = "开：启用并拉起后台服务；关：停用并停止服务",
	icon = "mic",
	run = function(cx: any)
		local on = shared.isEnabled() and healthOk
		if on then
			confirmStop(cx, function()
				stopService(cx)
			end)
		else
			startService(cx, nil)
		end
	end,
})

tern.command({
	id = "preview",
	title = "Carly 语音：试听当前音色",
	icon = "mic",
	run = function(cx: any)
		previewCurrent(cx)
	end,
})

tern.command({
	id = "next_voice",
	title = "Carly 语音：切换音色",
	icon = "mic",
	run = function(cx: any)
		cycleVoice(cx)
	end,
})

tern.command({
	id = "open_carly",
	title = "打开 Carly 语音对话（Carly 块）",
	icon = "mic",
	run = function(cx: any)
		pcall(function()
			cx:action("new_carly_block")
		end)
	end,
})

-- ---------- 底部组件栏：独立小组件（不再放进“插件区段”） ----------

local function widgetView(): any
	local enabled = shared.isEnabled()
	local on = enabled and healthOk
	local info = if healthOk and type(healthInfo) == "table" then healthInfo else nil
	local voice = shared.voice()

	local text = if on then "语音 开 · " .. shared.voiceLabel(voice) elseif enabled then "语音 启动中" elseif healthOk then "语音 关（服务运行中）" else "语音 关"
	local tone = if on then "accent" else "muted"
	local statusText = if on then "运行中（健康）" elseif enabled then "已开启 · 服务未就绪" elseif healthOk then "口播已关闭（服务仍在运行）" else "已关闭"
	local statusTone = if on then "ok" elseif enabled or healthOk then "warn" else "muted"

	local card: { any } = {}
	local pendingStop = on and tern.now() <= pendingStopUntil
	table.insert(card, { id = "h-state", text = "服务", heading = true })
	table.insert(card, {
		id = "status",
		label = "状态",
		text = if pendingStop then "再点一次确认关闭？" else statusText,
		tone = if pendingStop then "error" else statusTone,
		actions = if pendingStop
			then {
				{ id = "power", label = "确认关闭" },
				{ id = "power_cancel", label = "取消" },
			}
			else {
				{ id = "power", label = if on then "关闭" else "开启" },
			},
	})
	table.insert(card, {
		id = "service",
		label = "服务",
		text = if healthOk then shared.URL .. (if not enabled then "  · 口播已关闭" else "") else "未运行",
	})
	if healthOk and info then
		table.insert(card, {
			id = "uptime",
			label = "运行",
			text = shared.fmtUptime(info.uptime_s) .. " · 加载 " .. string.format("%.1f", tonumber(info.load_s) or 0) .. "s",
		})
		if info.gpu_mem_gb ~= nil then
			table.insert(card, {
				id = "gpu",
				label = "显存",
				text = tostring(info.gpu_mem_gb) .. " GB" .. (if info.gpu_name ~= nil then " · " .. tostring(info.gpu_name) else ""),
			})
		end
		if info.sample_rate ~= nil then
			table.insert(card, {
				id = "audio",
				label = "音频",
				text = tostring(info.sample_rate) .. " Hz · " .. tostring(info.device or "cuda"),
			})
		end
	end
	table.insert(card, { id = "h-config", text = "当前配置", heading = true })
	local vTags = shared.voiceTags(voice)
	local voiceText = tostring(voice)
	if #vTags > 0 then
		voiceText = voiceText .. " · #" .. table.concat(vTags, " #")
	end
	table.insert(card, {
		id = "voice",
		label = "音色",
		text = voiceText,
		actions = {
			{ id = "preview", label = "试听" },
			{ id = "next", label = "换一个" },
			{ id = "all", label = "全部" },
		},
	})
	local speedNow = shared.speed()
	table.insert(card, {
		id = "speed",
		label = "语速",
		text = shared.speedText(speedNow),
		slider = {
			value = speedNow,
			min = shared.SPEED_MIN,
			max = shared.SPEED_MAX,
			step = shared.SPEED_STEP,
			unit = "×",
		},
	})
	table.insert(card, { id = "h-model", text = "模型", heading = true })
	local modelText = if info and info.model_name ~= nil then tostring(info.model_name) else "服务未运行"
	if info and info.voices ~= nil then
		modelText = modelText .. " · " .. tostring(info.voices) .. " 音色"
	end
	table.insert(card, { id = "model", label = "模型", text = modelText })
	if info and type(info.model_dir) == "string" and info.model_dir ~= "" then
		table.insert(card, { id = "model_dir", label = "模型位置", text = info.model_dir })
	end
	if info and info.weights_mb ~= nil then
		table.insert(card, {
			id = "model_size",
			label = "模型大小",
			text = shared.fmtMB(info.model_size_mb) .. " · 权重 " .. shared.fmtMB(info.weights_mb),
		})
	end
	return {
		text = text,
		icon = "mic",
		tone = tone,
		title = if pendingStop
			then "Carly 语音：再点一次「确认关闭」停止服务（5 秒内有效）"
			else "Carly 语音：" .. statusText .. " · " .. shared.voiceDisplay(voice) .. " · 点击打开控制面板",
		command = "plugin.carly-tts.panel",
		card = card,
	}
end

tern.chrome.widget(shared.WIDGET_ID, {
	name = "Carly 语音",
	description = "本地语音服务的状态、当前音色、语速与模型信息；点击打开控制面板。",
	icon = "mic",
	styles = { "text" },
	render = function(_pane: any): any
		return widgetView()
	end,
})

tern.on("widget_action", function(ev: any, cx: any): boolean?
	if type(ev) ~= "table" or tostring(ev.widget or "") ~= shared.WIDGET_ID then
		return nil
	end
	local act = tostring(ev.act or "")
	if act == "power_cancel" then
		pendingStopUntil = 0
		pcall(tern.chrome.refresh)
		return true
	end
	if act == "power" then
		if shared.isEnabled() and healthOk then
			local now = tern.now()
			if now <= pendingStopUntil then
				pendingStopUntil = 0
				stopService(cx)
			else
				pendingStopUntil = now + PENDING_STOP_MS
				pcall(tern.chrome.refresh)
				toastInfo(cx, "info", "再点一次确认关闭", "5 秒内再次点击「确认关闭」才会停止本地语音服务")
			end
		else
			pendingStopUntil = 0
			startService(cx, nil)
		end
		return true
	end
	if act == "preview" then
		previewCurrent(cx)
		return true
	end
	if act == "next" then
		cycleVoice(cx)
		return true
	end
	if act == "all" then
		-- 已有面板：直接聚焦并通知它切到全部音色页；没有面板：写信号后由新面板 init 消费
		local existing: any = nil
		pcall(function()
			for _, p in ipairs(cx.session:panes()) do
				if tostring(p.block or "") == "carly-tts.panel" then
					existing = p.pane
					break
				end
			end
		end)
		if existing then
			pcall(function()
				cx.layout:focus(existing)
			end)
			pcall(function()
				cx.session:event(existing, { ev = "action", act = "open_voices" })
			end)
		else
			pcall(function()
				tern.kv.set(shared.OPEN_VOICES_KEY, tern.now())
			end)
			pcall(function()
				cx:action("plugin.carly-tts.panel")
			end)
		end
		pcall(tern.chrome.refresh)
		return true
	end
	if act == "change" and tostring(ev.row or "") == "speed" then
		local val = tonumber(ev.value)
		if val then
			shared.setSpeed(val)
			pcall(tern.chrome.refresh)
		end
		return true
	end
	return nil
end)

-- ---------- 自动放进组件栏一次（像 matt 工作台 / 学习工作台） ----------

local function hasWidget(widgets: any): boolean
	if type(widgets) ~= "table" then
		return false
	end
	for _, w in ipairs(widgets) do
		if type(w) == "table" and w.id == shared.WIDGET_REF then
			return true
		end
	end
	return false
end

local function placeWidget(cx: any, force: boolean?): boolean
	local okGet, widgets = pcall(function()
		return cx.settings:get("widgets")
	end)
	if not okGet or type(widgets) ~= "table" then
		return false
	end
	if hasWidget(widgets) then
		pcall(tern.kv.set, shared.WIDGET_PLACED_KEY, true)
		return true
	end
	local flagOk, flag = pcall(tern.kv.get, shared.WIDGET_PLACED_KEY)
	if not force and flagOk and flag then
		return false
	end
	local nextWidgets: { any } = {}
	local inserted = false
	for _, w in ipairs(widgets) do
		if not inserted and type(w) == "table" and w.id == "spacer" then
			table.insert(nextWidgets, { id = shared.WIDGET_REF })
			inserted = true
		end
		table.insert(nextWidgets, w)
	end
	if not inserted then
		table.insert(nextWidgets, { id = shared.WIDGET_REF })
	end
	pcall(tern.kv.set, shared.WIDGET_PLACED_KEY, true)
	local ok = pcall(function()
		cx.settings:set("widgets", nextWidgets)
	end)
	if not ok then
		pcall(tern.kv.set, shared.WIDGET_PLACED_KEY, nil)
		return false
	end
	return true
end

local function placeWidgetOnce(cx: any)
	local ok, placed = pcall(tern.kv.get, shared.WIDGET_PLACED_KEY)
	if ok and placed then
		return
	end
	pcall(placeWidget, cx, false)
end

tern.command({
	id = "add_widget",
	title = "Carly 语音：把语音放进组件栏",
	description = "在底部组件栏添加独立的 Carly 语音小组件",
	icon = "mic",
	run = function(cx: any)
		local ok, placed = pcall(placeWidget, cx, true)
		if ok and placed then
			pcall(tern.chrome.refresh)
			cx:toast("success", "Carly 语音已放进组件栏", "在组件栏里可以拖动调整位置。")
			return
		end
		cx:toast("error", "放进组件栏失败", "打开「Edit widgets…」手动添加 " .. shared.WIDGET_REF)
	end,
})

-- ---------- Carly 主动口播摘要 ----------

tern.carly.context(function(_cx: any): string?
	if not shared.isEnabled() or not healthOk then
		return nil
	end
	return "本地语音已开启：每次回复正文之前，先调用 await(plugins[\"carly-tts\"].speak(\"1-2句口语化中文短摘要\")) 朗读摘要；处理长任务时可在阶段完成节点先 speak(\"≤20字进度\") 再继续。它立刻返回，返回 false 就跳过。摘要用中文口语，不重复正文，写完再输出正文。"
end)

tern.carly.export("speak", {
	sig = "(text: string) -> boolean",
	doc = "Call BEFORE writing the reply: read a 1-2 sentence colloquial Chinese summary aloud through the local TTS service. Returns once the first audio frame starts (fast, does not wait for playback to finish). Returns false when voice is off or the service is not ready.",
}, function(text: any, _cx: any, call: any)
	if type(text) ~= "string" or text:match("^%s*$") then
		return false
	end
	if not shared.isEnabled() then
		return false
	end
	if not healthOk then
		ensureStart()
		log("speak: service not healthy; background start triggered, returning false")
		return false
	end
	speakSeq += 1
	local readyFile = shared.RUN_DIR .. "/say_ready_" .. tostring(math.floor(tern.now() * 1000)) .. "_" .. tostring(speakSeq) .. ".json"
	local done = false
	local exitStatus = 0
	local started = spawnSay(text, shared.voice(), shared.speed(), readyFile, function(res: any)
		done = true
		exitStatus = res.status
	end)
	if not started then
		return false
	end
	local deadline = tern.now() + 1500
	local replied = false
	local function finish(value: boolean)
		if replied then
			return
		end
		replied = true
		pcall(function()
			if tern.fs.exists(readyFile) then
				tern.fs.remove(readyFile)
			end
		end)
		call:reply(value)
	end
	local function check()
		if replied then
			return
		end
		local exists = false
		pcall(function()
			exists = tern.fs.exists(readyFile)
		end)
		if exists then
			finish(true)
			return
		end
		if done then
			finish(exitStatus == 0)
			return
		end
		if tern.now() >= deadline then
			log("speak: ready-file timeout, continuing")
			finish(true)
			return
		end
		tern.timer(25, function()
			check()
		end)
	end
	tern.timer(25, function()
		check()
	end)
	return call:wait(3000)
end)

-- 入口加载后启动循环（window_start 在入口加载前已派发，不能依赖它）
tern.timer(1, function(cx: any)
	pcall(placeWidgetOnce, cx)
	tick(cx)
end)
