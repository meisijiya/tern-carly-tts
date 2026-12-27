--!strict
-- carly-tts 共享配置与路径（host / window 两个半边共用）。
-- 目录布局：<voice-lab>/plugins/tern-carly-tts/{plugin.toml,host.luau,window.luau,shared.luau}

local M = {}

local function normPath(p: string): string
	p = p:gsub("\\", "/")
	local drive, rest = p:match("^(%a):/(.*)$")
	if drive then
		local parts = {}
		for seg in rest:gmatch("[^/]+") do
			if seg == ".." then
				table.remove(parts)
			elseif seg ~= "." and seg ~= "" then
				table.insert(parts, seg)
			end
		end
		return drive .. ":/" .. table.concat(parts, "/")
	end
	return p
end

local pluginDir = normPath(tern.plugin.dir)
M.ROOT = normPath(pluginDir .. "/../..")
-- 优先标准 .venv；兼容旧的 .venv-qwen；Windows 下取 Scripts/python.exe
local function pickPython(): string
	local candidates = {
		M.ROOT .. "/.venv/Scripts/python.exe",
		M.ROOT .. "/.venv-qwen/Scripts/python.exe",
	}
	for _, p in ipairs(candidates) do
		local ok, exists = pcall(tern.fs.exists, p)
		if ok and exists then
			return p
		end
	end
	return candidates[1]
end

M.PYTHON = pickPython()
M.SAY = M.ROOT .. "/server/say.py"
M.SERVER = M.ROOT .. "/server/tts_server.py"
M.CTL = M.ROOT .. "/server/tts_ctl.py"
M.URL = "http://127.0.0.1:8765"
M.RUN_DIR = M.ROOT .. "/run"
M.LOG_FILE = M.ROOT .. "/logs/tts.log"
M.PID_FILE = M.RUN_DIR .. "/tts.pid"

M.WIDGET_ID = "voice"
M.WIDGET_REF = "carly-tts/" .. M.WIDGET_ID
M.WIDGET_PLACED_KEY = "carly_tts_widget_placed"

M.ENABLED_KEY = "carly_tts_enabled"
M.VOICE_KEY = "carly_tts_voice"
M.SPEED_KEY = "carly_tts_speed"

M.VOICE_LIST_KEY = "carly_tts_voice_list"
M.VOICE_TAGS_KEY = "carly_tts_voice_tags"
M.OPEN_VOICES_KEY = "carly_tts_open_voices"
M.SPEED_MIN = 0.5
M.SPEED_MAX = 2.0
M.SPEED_STEP = 0.05

function M.cfg(key: string, default: any): any
	local ok, v = pcall(tern.kv.get, key)
	if ok and v ~= nil then
		return v
	end
	return default
end

function M.isEnabled(): boolean
	return M.cfg(M.ENABLED_KEY, true) ~= false
end

function M.setEnabled(v: boolean)
	tern.kv.set(M.ENABLED_KEY, v)
end

-- 记住 /health 上报的音色列表（服务换了更全的音色库时无需改插件）
function M.storeVoiceList(list: any)
	if type(list) ~= "table" or #list == 0 then
		return
	end
	local clean: { string } = {}
	for _, id in ipairs(list) do
		local sid = tostring(id)
		if sid ~= "" then
			table.insert(clean, sid)
		end
	end
	local ok, cur = pcall(tern.kv.get, M.VOICE_LIST_KEY)
	if ok and type(cur) == "table" and #cur == #clean then
		local same = true
		for i = 1, #cur do
			if tostring(cur[i]) ~= clean[i] then
				same = false
				break
			end
		end
		if same then
			return
		end
	end
	pcall(tern.kv.set, M.VOICE_LIST_KEY, clean)
end

function M.cachedVoiceList(): { string }
	local ok, v = pcall(tern.kv.get, M.VOICE_LIST_KEY)
	local out: { string } = {}
	if ok and type(v) == "table" then
		for _, id in ipairs(v) do
			table.insert(out, tostring(id))
		end
	end
	return out
end

-- 完整可用音色列表：优先服务 /health 上报并缓存，其次本地音色目录，最后快速列表。
function M.availableVoices(): { string }
	local cached = M.cachedVoiceList()
	if #cached > 0 then
		return cached
	end
	return {}
end

function M.storeVoiceTags(map: any)
	if type(map) ~= "table" then
		return
	end
	pcall(tern.kv.set, M.VOICE_TAGS_KEY, map)
end

function M.cachedVoiceTags(): any
	local ok, v = pcall(tern.kv.get, M.VOICE_TAGS_KEY)
	if ok and type(v) == "table" then
		return v
	end
	return {}
end

-- 音色标签：优先用服务 /health 的 voice_tags（缓存到 kv），否则退回内置少量标签。
function M.voiceTags(id: string): { string }
	local out: { string } = {}
	local cached = M.cachedVoiceTags()
	local raw = cached[id]
	if type(raw) == "table" then
		for _, t in ipairs(raw) do
			table.insert(out, tostring(t))
		end
		return out
	elseif type(raw) == "string" and raw ~= "" then
		table.insert(out, raw)
	end
	return out
end

function M.voice(): string
	local v = tostring(M.cfg(M.VOICE_KEY, "zf_001"))
	local list = M.availableVoices()
	if #list == 0 then
		return v
	end
	for _, id in ipairs(list) do
		if id == v then
			return v
		end
	end
	if list[1] ~= nil then
		return list[1]
	end
	return v
end

function M.setVoice(id: string)
	local sid = tostring(id)
	if sid == "" then
		return
	end
	local list = M.availableVoices()
	if #list > 0 then
		local okId = false
		for _, item in ipairs(list) do
			if item == sid then
				okId = true
				break
			end
		end
		if not okId then
			return
		end
	end
	tern.kv.set(M.VOICE_KEY, sid)
end

function M.voiceDisplay(id: string): string
	return tostring(id)
end

function M.voiceLabel(id: string): string
	return tostring(id)
end

function M.speed(): number
	local s = tonumber(M.cfg(M.SPEED_KEY, 1.0)) or 1.0
	if s < 0.3 then
		s = 0.3
	elseif s > 3.0 then
		s = 3.0
	end
	return s
end

function M.speedText(s: number?): string
	return string.format("%.2f×", tonumber(s or M.speed()) or 1.0)
end

function M.setSpeed(s: number)
	if s >= 0.3 and s <= 3.0 then
		tern.kv.set(M.SPEED_KEY, s)
	end
end

function M.previewSentence(voice: string): string
	local tags = M.voiceTags(voice)
	local name = if #tags > 0 then tostring(tags[1]) .. "音色" else "音色 " .. tostring(voice)
	return "你好，我是卡莉，现在用的是" .. name .. "。"
end

-- say.py 的 argv；要朗读的文字通过 stdin 传入，避免命令行转义与 GBK 编码问题。
-- force=true 时跳过 60 秒同句去重（试听按钮可重复按）。
function M.sayArgv(voice: string, speed: number, readyFile: string?, force: boolean?): { string }
	local argv = {
		M.PYTHON,
		M.SAY,
		"--stdin",
		"--quiet",
		"--strip-md",
		"--voice",
		voice,
		"--speed",
		tostring(speed),
		"--url",
		M.URL,
	}
	if readyFile then
		table.insert(argv, "--ready-file")
		table.insert(argv, readyFile)
	end
	if force then
		table.insert(argv, "--force")
	end
	return argv
end

function M.ctlArgv(cmd: string): { string }
	return { M.PYTHON, M.CTL, cmd }
end

-- 解析 tern.fetch 的结果；返回 (ok, healthTable?)。
function M.parseHealth(res: any): (boolean, any?)
	if type(res) ~= "table" or res.error ~= nil or res.status ~= 200 then
		return false, nil
	end
	local ok, obj = pcall(tern.json.decode, tostring(res.body or ""))
	if not ok or type(obj) ~= "table" or obj.ok ~= true then
		return false, nil
	end
	return true, obj
end

function M.fmtUptime(sec: any): string
	local s = tonumber(sec)
	if not s or s < 0 then
		return "—"
	end
	s = math.floor(s)
	if s < 60 then
		return tostring(s) .. " 秒"
	end
	if s < 3600 then
		return tostring(math.floor(s / 60)) .. " 分 " .. tostring(s % 60) .. " 秒"
	end
	local h = math.floor(s / 3600)
	local m = math.floor((s % 3600) / 60)
	return tostring(h) .. " 时 " .. tostring(m) .. " 分"
end

function M.fmtMB(mb: any): string
	local v = tonumber(mb)
	if not v then
		return "—"
	end
	if v >= 1000 then
		return string.format("%.2f GB", v / 1000)
	end
	return string.format("%.1f MB", v)
end

function M.healthSummary(info: any?): string
	if type(info) ~= "table" then
		return "服务未运行"
	end
	local parts = {}
	if info.gpu_mem_gb ~= nil then
		table.insert(parts, "显存 " .. tostring(info.gpu_mem_gb) .. " GB")
	end
	local voiceCount = info.voices
	if voiceCount == nil and type(info.voice_list) == "table" then
		voiceCount = #info.voice_list
	end
	if voiceCount ~= nil then
		table.insert(parts, tostring(voiceCount) .. " 个音色")
	end
	if info.model_name ~= nil then
		table.insert(parts, tostring(info.model_name))
	end
	if info.uptime_s ~= nil then
		table.insert(parts, "已运行 " .. M.fmtUptime(info.uptime_s))
	end
	if info.sample_rate ~= nil then
		table.insert(parts, tostring(info.sample_rate) .. " Hz")
	end
	return table.concat(parts, " · ")
end

return M
