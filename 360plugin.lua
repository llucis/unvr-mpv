-- If the file "../script-opts/360plugin.conf" (or name of this script) is present,
-- and enabled=yes is written to it,
-- or the command line argument "--script-opts=360plugin-enabled=yes" is passed,
-- the features of this script will be running without having to use the toggle key.
-- The following default key bindings can also be reconfigured in the same way
-- (including via CLI) without editing this script at all.
local opts = {
	recordings_dir="",
	render_dir="",
	gpu_render=true,
	["enabled"]=false,
	-- GPU decode acceleration. "no" (default) disables hardware decoding while
	-- the plugin is active. Any other value is passed to mpv's hwdec property;
	-- only copy-back modes work (auto-copy, nvdec-copy, vaapi-copy, ...)
	-- because the v360 projection is a CPU (libavfilter) filter.
	-- "yes"/"auto" are normalized to "auto-copy", "auto-safe" to "auto-copy-safe".
	["hwdec"]="no",
	-- Vertical (portrait) crop of the projected 2d view. The hotkey cycles
	-- off -> each aspect in vertical_aspects -> off. Only applies in the flat
	-- 2d output mode; the recorded ffmpeg export crops to match the view.
	["vertical_crop"]="x",
	["vertical_aspects"]="3:4,9:16,2:3,1:1",
	-- Initial preview render height in pixels, snapped to the 108px grid the
	-- res_up/res_down keys step through (432, 540, 648, ...; max 2160).
	-- Preview only - recorded sections always export at 1080p height.
	["start_height"]=480,
	["start_fov"]=90,
	["toolbar"]=true,
	["toggle_toolbar"]="T",
	["toggle_vr360"]="v",
	["cycle_input"]="1",
	["cycle_output"]="2",
	["roll_left"]="u",
	["roll_right"]="o",
	["write_log"]="w",
	["pitch_up"]="i",
	["pitch_down"]="k",
	["yaw_up"]="l",
	["yaw_down"]="j",
	["easy_crop"]="c",
	["res_up"]="y",
	["res_down"]="h",
	["zoom_in"]="=",
	["zoom_out"]="-",
	["wzoom_out"]="WHEEL_DOWN",
	["wzoom_in"]="WHEEL_UP",
	["reset_view"]="TAB",
	["switch_stereo"]="r",
	["switch_eye"]="t",
	["switch_scaler"]="e",
	["switch_output_sbs"]="p",
	["toggle_smooth"]="g",
	["switch_bounds"]="b",
	["new_log_session"]="n",
	["grab_mouse"]="mouse_btn0",
	["mouse_pan"]="mouse_move",
	["show_help"]="?",
	["osc"]="no",
	["fullscreen"]="no",
	["osd-font-size"]=30
}
local utils = require 'mp.utils'
local isWindows = package.config:sub(1,1) == '\\'
-- Launcher sessions use only the bundled plugin config and explicit options.
-- Keep normal mpv configuration (input.conf, other scripts, etc.) intact.
local config = os.getenv("UNVR_CONFIG")
if config and config ~= "" then
	local function setOption(key, value)
		local kind = type(opts[key])
		if kind == "boolean" then
			if value == "yes" then value = true
			elseif value == "no" then value = false
			else value = nil end
		elseif kind == "number" then
			value = tonumber(value)
		elseif kind == "nil" then
			mp.msg.warn("Unknown plugin option: "..key)
			return
		end
		if value == nil then
			mp.msg.warn("Invalid value for "..key..", keeping default")
		else
			opts[key] = value
		end
	end
	local f, err = io.open(config, "r")
	if f then
		mp.msg.verbose("Launcher plugin config:", config)
		for line in f:lines() do
			local k, v = line:match("^%s*([%w_%-]+)%s*=%s*(.-)%s*$")
			if k then setOption(k, v) end
		end
		f:close()
	else
		mp.msg.warn("Using built-in plugin defaults: "..err)
	end
	for name, value in pairs(mp.get_property_native("options/script-opts", {})) do
		local key = name:match("^360plugin%-(.+)$")
		if key then setOption(key,value) end
	end
else
	require("mp.options").read_options(opts)
end

local saved_props = {
	["hwdec"] 			= "NIL",
	["fullscreen"] 		= "NIL",
	["osc"] 			= "NIL",
	["osd-font-size"] 	= "NIL",
	["cursor-autohide"] = "NIL"
}

local yaw   = 0.0
local last_yaw = 0.0
local init_yaw = 0.0

local pitch = 0.0
local last_pitch = 0.0
local init_pitch = 0.0

local roll  = 0.0
local last_roll  = 0.0
local init_roll = 0.0

local inputProjections = {
	"hequirect",
	"equirect",
	"fisheye",
	"pannini",
	"cylindrical",
	"sg"
}
local inputProjectionInd = 1
local inputProjection    = "hequirect"

-- Output projection trade-offs (cycled with the cycle_output key):
--  flat    - rectilinear: straight lines stay straight, but radial stretching
--            grows steeply with d_fov (people smear near edges at wide FOV)
--  sg      - stereographic: keeps face/body proportions natural at wide FOV,
--            straight lines bow outward (mild barrel look)
--  pannini - middle ground: verticals stay straight, much less edge
--            stretching than flat; good default for people at wide FOV
--  cylindrical - no horizontal stretching at any FOV, verticals straight;
--            horizontal lines curve, best for very wide panoramic views
local outputProjections = {
	"flat",
	"sg",
	"pannini",
	"cylindrical"
}

local outputProjectionInd = 1
local outputProjection    = "flat"



local idfov=180.0
local dfov=math.max(30, math.min(150, opts.start_fov))
local last_dfov = dfov
local init_dfov = 0.0


local doit = 0.0
local res  = math.max(1, math.min(20, math.floor((tonumber(opts.start_height) or 480) / 108 + 0.5)))
local dragging = false

local smoothMouse = true

local scaling   = 'linear'

 
local in_stereo  = 'sbs'
local outputMode = '2d'
local out_stereo = '2d'
local anaglyph_filter = ""
local sarOutput = 1.0

local h_flip    = '0'
local in_flip   = ''

local interp    = 'cubic'

local parseVerticalAspects = function(spec)
	local list = {}
	for token in tostring(spec):gmatch('[^,%s]+') do
		local aw, ah = token:match('^(%d+%.?%d*)[:/](%d+%.?%d*)$')
		aw, ah = tonumber(aw), tonumber(ah)
		if aw and ah and aw > 0 and ah > 0 then
			list[#list+1] = {w=aw, h=ah, label=token}
		else
			print('ignoring invalid vertical aspect "' .. token .. '"')
		end
	end
	return list
end

local verticalAspects = parseVerticalAspects(opts.vertical_aspects)
local verticalCropInd = 0	-- 0 = crop off
local init_cropFilter = ''	-- export crop clause, captured at recording start
local init_projection, init_portrait

-- Zoom stays on the Flat 16:9 diagonal scale. Portrait crops keep the full
-- height, so match the rays at the top and bottom of the center column.
-- At radius r (relative to the half-diagonal), the angle from the center
-- is atan(r*tan(D/2)) for Flat and 2*atan(r*tan(D/4)) for SG.
local heightRadius = 9 / math.sqrt(16*16 + 9*9)
local function verticalHalfAngle()
	return math.atan(heightRadius * math.tan(math.rad(dfov)/2))
end

local function portraitActive()
	local a = verticalAspects[verticalCropInd]
	return outputMode == "2d" and a and a.w <= a.h
end

local function projectionFov(projection, portrait)
	if projection == "sg" and portrait then
		return math.deg(4*math.atan(math.tan(verticalHalfAngle()/2) / heightRadius))
	end
	return dfov
end

local function zoomDescription()
	if portraitActive() and (outputProjection == "flat" or outputProjection == "sg") then
		return string.format("%.1f° vertical / %.1f° diagonal before crop",
			math.deg(2*verticalHalfAngle()), projectionFov(outputProjection, true))
	end
	return string.format("Diagonal FOV: %g°", dfov)
end

-- Returns ',crop=W:H' (centered) for the given output frame size, or '' when
-- the crop is off. Cropping a side-by-side or anaglyph frame is ill-defined,
-- so the crop only applies in the flat 2d output mode.
local cropClause = function(outw, outh)
	if verticalCropInd == 0 or outputMode ~= '2d' then
		return ''
	end
	local a = verticalAspects[verticalCropInd]
	local ar = a.w / a.h
	local cw, ch
	if ar <= outw / outh then
		ch = outh
		cw = math.floor(outh * ar / 2 + 0.5) * 2
	else
		cw = outw
		ch = math.floor(outw / ar / 2 + 0.5) * 2
	end
	return string.format(',crop=%d:%d', cw, ch)
end

local startTime = nil

local filterIsOn = false

local toolbar = {buttons={}, expanded=false}
local lasttimePos = nil
local recordingTimePos = nil
local filename = nil

local fileobjectNumber = 0
local fileobjectFilename = ''
local videofilename = ''
local file_object      = nil

local function absolute(path)
	if path == "" then return mp.get_property("working-directory") end
	path = mp.command_native({"expand-path",path})
	return utils.join_path(mp.get_property("working-directory"), path)
end

local logs = absolute(opts.recordings_dir)
local renders = absolute(opts.render_dir)
mp.msg.verbose("Motion logs:", logs, "Rendered video:", renders)
local outputPath, batchPath, latest, rendering

local function report(message)
	mp.msg.error(message)
	mp.osd_message(message, 4)
end

local function run(args)
	local result = mp.command_native({name="subprocess",args=args,playback_only=false})
	return result and result.status == 0
end

local function quotePS(s)
	return "'"..s:gsub("'", "''").."'"
end

local function powershell(code)
	return run({"powershell.exe","-NoProfile","-NonInteractive","-Command",
		"$ErrorActionPreference='Stop'; "..code})
end

local function ensureDir(path)
	local info = utils.file_info(path)
	if info and info.is_dir then return true end
	local ok
	if isWindows then
		ok = powershell("[void][IO.Directory]::CreateDirectory("..quotePS(path)..")")
	else
		ok = run({"mkdir","-p",path})
	end
	if not ok then report("Cannot create folder: "..path) end
	return ok
end

-- Reserve new files exclusively, even when two players record the same source.
local function reserve(path)
	if isWindows then
		-- Avoid starting PowerShell on each Record click on local volumes.
		if run({"fsutil.exe","file","createnew",path,"0"}) then return true end
		if utils.file_info(path) then return false end
		return powershell("[IO.File]::Open("..quotePS(path)..",'CreateNew','Write').Dispose()")
	end
	return run({"sh","-c",'set -C; : > "$1"',"unvr",path})
end

local function openFolder(path)
	if not ensureDir(path) then return end
	local app = isWindows and "explorer.exe" or (mp.get_property("platform") == "darwin" and "open" or "xdg-open")
	if isWindows then path = path:gsub("/", "\\") end
	local result = mp.command_native({name="subprocess",args={app,path},detach=true,playback_only=false})
	if not result or result.status ~= 0 then report("Cannot open folder: "..path) end
end

local function openNewLogFile()
	videofilename = mp.get_property('filename')
	filename = mp.get_property('path')
	if not videofilename or not filename or not mp.get_property("time-pos") then
		report("Cannot record until a video is playing")
		return false
	end
	if filename:find("[\r\n]") or (isWindows and filename:find('"')) then
		report("Cannot save a conversion command for this source path")
		return false
	end
	if not ensureDir(logs) or not ensureDir(renders) then return false end
	if not filename:match("^%a[%w+.-]*://") then filename = absolute(filename) end
	-- Keep filter syntax and shell metacharacters out of generated basenames.
	videofilename = videofilename:gsub("[%c%[%],;:'\"\\/$`]", "_")
	repeat
		fileobjectNumber = fileobjectNumber+1
		fileobjectFilename = string.format('%s_3dViewHistory_%d.txt',videofilename,fileobjectNumber)
		outputPath = utils.join_path(renders,string.format('%s_2d_%03d.mp4',videofilename,fileobjectNumber))
		local path = utils.join_path(logs,fileobjectFilename)
		if not utils.file_info(path) and not utils.file_info(outputPath) then
			if reserve(path) then
				file_object = io.open(path,"a")
				if not file_object then report("Cannot write "..path) end
				break
			elseif not utils.file_info(path) then
				report("Cannot create "..path)
				return false
			end
		end
	until false
	lasttimePos = nil
	recordingTimePos = nil
	return file_object ~= nil
end

-- FFmpeg parses filtergraph punctuation and option values in separate passes.
local function filterPath(path)
	if isWindows then path = path:gsub("\\","/") end
	path = path:gsub("([\\':])","\\%1")
	return (path:gsub("([\\'%[%],;])","\\%1"))
end

local function ffmpegArgs(job, log)
	return {"ffmpeg","-nostdin","-n","-ss",job.start,"-i",job.source,"-to",job.stop,
		"-copyts","-filter_complex",job.graph..",sendcmd=filename="..filterPath(log),
		"-avoid_negative_ts","make_zero","-preset","slower","-crf","17",job.output}
end

local function shellQuote(s)
	if isWindows then return '"'..s:gsub("%%","%%%%")..'"' end
	return "'"..s:gsub("'","'\\''").."'"
end

local function commandLine(job, batch)
	local args = ffmpegArgs(job,job.log)
	for i, arg in ipairs(args) do
		if i > 1 and not arg:match("^[%w%.%-_]+$") then
			if batch or not isWindows then
				args[i] = shellQuote(arg)
			else
				-- The log command is parsed by the Python wrapper using shlex.
				arg = arg:gsub("\\","/")
				args[i] = '"'..arg:gsub('([\\"])','\\%1')..'"'
			end
		end
	end
	return table.concat(args," ")
end

-- The optional helper lives in the launcher checkout. Keep the saved log
-- portable by retaining its standalone FFmpeg command.
local function gpuArgs(job)
	if not opts.gpu_render or not config or config == "" then return end
	local root = utils.join_path(utils.split_path(config), "..")
	local wrapper = utils.join_path(root, "unvr")
	local helper = utils.join_path(root, isWindows and "gpu/unvr-gpu.exe" or "gpu/unvr-gpu")
	if not utils.file_info(helper) or not utils.file_info(wrapper) then return end
	return {isWindows and "python" or "python3", wrapper, "--backend", "nvidia",
		utils.join_path(logs,job.log)}
end

local function appendBatch(job)
	local header = ""
	if not batchPath then
		local i = 1
		repeat
			local suffix = i == 1 and "" or "_"..i
			local path = utils.join_path(logs,"convert_3dViewHistory"..suffix..(isWindows and ".bat" or ".sh"))
			if not utils.file_info(path) then
				if reserve(path) then batchPath = path
				elseif not utils.file_info(path) then return report("Cannot create "..path) end
			end
			i = i+1
		until batchPath
		if isWindows then
			-- Explorer starts a fresh shell for the conversion script. Preserve
			-- the launcher's runtime selection for Python and direct FFmpeg.
			header = '@echo off\nsetlocal DisableDelayedExpansion\nchcp 65001 >nul\n'
			local runtime = os.getenv("UNVR_UCRT64_BIN")
			if runtime and runtime ~= "" and not runtime:find('["\r\n]') then
				header = header..'if not defined UNVR_UCRT64_BIN set '..
					shellQuote("UNVR_UCRT64_BIN="..runtime)..'\n'
			end
			header = header..[=[if not defined UNVR_UCRT64_BIN if exist "C:\Prog\msys2\ucrt64\bin\ffmpeg.exe" set "UNVR_UCRT64_BIN=C:\Prog\msys2\ucrt64\bin"
if not defined UNVR_UCRT64_BIN if exist "C:\msys64\ucrt64\bin\ffmpeg.exe" set "UNVR_UCRT64_BIN=C:\msys64\ucrt64\bin"
if defined UNVR_UCRT64_BIN set "PATH=%UNVR_UCRT64_BIN%;%PATH%"
pushd "%~dp0" || exit /b 1
]=]
		else
			header = '#!/bin/sh\ncd "$(dirname "$0")" || exit 1\n'
			run({"chmod","+x",batchPath})
		end
	end
	local f = io.open(batchPath,"a")
	if not f then return report("Cannot append to "..batchPath) end
	local line = commandLine(job,true)
	local gpu = gpuArgs(job)
	if gpu then
		for i,arg in ipairs(gpu) do gpu[i] = shellQuote(arg) end
		line = table.concat(gpu," ").." || "..line
	end
	if isWindows then line = "if not exist "..shellQuote(job.output).." "..line
	else line = "[ -e "..shellQuote(job.output).." ] || "..line end
	local ok = f:write(header,line,"\n")
	if not f:close() or not ok then report("Cannot write "..batchPath) end
end

local function renderLatest()
	if rendering then return mp.osd_message("Render already running",2) end
	if file_object then return mp.osd_message("Stop recording first",2) end
	local job = latest
	if not job then return mp.osd_message("Record a section first",2) end
	if utils.file_info(job.output) then return mp.osd_message("Already exists: "..job.output,3) end
	if not ensureDir(renders) then return end
	-- Quitting mpv interrupts an attached subprocess. Keep incomplete files
	-- separate so that the saved conversion script can retry the section.
	local gpu = gpuArgs(job)
	local partial = job.output..".part.mp4"
	local n = 1
	while utils.file_info(partial) do
		n = n+1
		partial = job.output.."."..n..".part.mp4"
	end
	rendering = true
	local function finished(ok,result,err)
		if gpu and (not ok or result.status ~= 0) and not utils.file_info(partial) then
			mp.msg.warn(err or (result and result.stderr) or "GPU unavailable")
			mp.osd_message("Using FFmpeg CPU render",2)
			gpu = nil
			local args = ffmpegArgs(job,utils.join_path(logs,job.log))
			args[#args] = partial
			mp.command_native_async({name="subprocess", playback_only=false,
				capture_stderr=true, args=args},finished)
			return
		end
		rendering = false
		if ok and result.status == 0 then
			-- Windows rename refuses an existing target. Use no-clobber mv on Unix.
			local saved
			if isWindows then saved = os.rename(partial,job.output)
			else saved = run({"mv","-n",partial,job.output}) and not utils.file_info(partial) end
			if saved then mp.osd_message("Saved "..job.output,5)
			else report("Could not rename completed render: "..partial) end
		else
			mp.msg.error(err or (result and result.stderr) or "ffmpeg failed")
			report("Render failed. Check FFmpeg and the output folder.")
		end
		if opts.enabled then toolbar.draw() end
	end
	local args = gpu or ffmpegArgs(job,utils.join_path(logs,job.log))
	if gpu then
		args[#args+1] = "--output"
		args[#args+1] = partial
	else
		args[#args] = partial
	end
	mp.osd_message((gpu and "Trying NVIDIA render: " or "Rendering ")..job.output,2)
	mp.command_native_async({name="subprocess", playback_only=false,
		capture_stderr=true, args=args},finished)
end

local SecondsToClock = function(seconds)
	local seconds = tonumber(seconds)
	if seconds <= 0 then
		return "00:00:00";
	else
	hours = string.format("%02.f", math.floor(seconds/3600));
	mins = string.format("%02.f", math.floor(seconds/60 - (hours*60)));
	secs = string.format("%02.2f", seconds - hours*3600 - mins *60);
		return hours .. ":" .. mins .. ":" .. secs
	end
end

local writeHeadPositionChange = function()
	if file_object == nil then
		return
	else		
		local initPass=false
		if lasttimePos == nil then
			lasttimePos = mp.get_property("time-pos")
			startTime   = lasttimePos
			recordingTimePos = lasttimePos
			initPass=true
			if lasttimePos == nil then
				return
			end
		end

		local newTimePos = mp.get_property("time-pos")

		if newTimePos == nil then
			return
		end

		local outputTs = string.format("%.3f-%.3f ",lasttimePos,newTimePos)
		local changedValues = {}
		local movementDuration = (newTimePos-lasttimePos)
		-- lerp() divides by the duration; avoid emitting a division by zero
		if movementDuration <= 0 then
			movementDuration = 0.001
		end
		local maximumTimeoutReached = movementDuration > 5.0

		-- Keep every logged zoom in the projection and crop of this section.
		if initPass then
			init_projection = outputProjection
			init_portrait = portraitActive()
		end
		local recordedFov = projectionFov(init_projection, init_portrait)
		-- The ffmpeg filter starts with the view captured for this section.
		-- Do not interpolate from the final view of an earlier recording.
		if initPass then
			last_pitch = pitch
			last_yaw   = yaw
			last_roll  = roll
			last_dfov  = recordedFov
		end

		if initPass or pitch ~= last_pitch or maximumTimeoutReached then
			changedValues[#changedValues+1]= string.format(", [expr] v360 pitch 'lerp(%.3f,%.3f,(T-%.3f)/%.3f)'",last_pitch,pitch,lasttimePos,movementDuration)
		end 
		last_pitch=pitch

		if initPass or yaw ~= last_yaw or maximumTimeoutReached then
			changedValues[#changedValues+1]= string.format(", [expr] v360 yaw 'lerp(%.3f,%.3f,(T-%.3f)/%.3f)'",last_yaw,yaw,lasttimePos,movementDuration)
		end 
		last_yaw=yaw


		if initPass or roll ~= last_roll or maximumTimeoutReached then
			changedValues[#changedValues+1]= string.format(", [expr] v360 roll 'lerp(%.3f,%.3f,(T-%.3f)/%.3f)'",last_roll,roll,lasttimePos,movementDuration)
		end 
		last_roll=roll

		if initPass or recordedFov ~= last_dfov or maximumTimeoutReached then
			changedValues[#changedValues+1]= string.format(", [expr] v360 d_fov 'lerp(%.3f,%.3f,(T-%.3f)/%.3f)'",last_dfov,recordedFov,lasttimePos,movementDuration)
		end 
		last_dfov=recordedFov

		if initPass then
			init_pitch = pitch
			init_yaw   = yaw
			init_roll  = roll
			init_dfov = recordedFov
			-- The export frame size cannot change mid-section, so the crop
			-- active when the recording starts is the one that gets rendered.
			init_cropFilter = cropClause(1920.0, 1080.0)
		end

		if #changedValues > 0 then
			local commandString = ''
			for k,changedValue in pairs(changedValues) do
				commandString = commandString .. changedValue
			end

			commandString = commandString:sub(2)

			commandString = outputTs .. commandString .. ';'

			file_object:write(commandString .. '\n')	
			lasttimePos = newTimePos
		end
	end
end

local updateAwaiting = false

local updateFilters
local pendingUpdate = false
local updateComplete = function()
	updateAwaiting = false
	if pendingUpdate and filterIsOn then
		pendingUpdate = false
		updateFilters()
	end
end

local printRecordingStatus = function()
	if file_object ~= nil then
		local currentTime = mp.get_property("time-pos")
		if currentTime ~= nil and startTime ~= nil then
			recordingTimePos = currentTime
			local note = outputProjection ~= init_projection and (" (export: "..init_projection..")") or ""
			mp.osd_message("Recording:"..SecondsToClock(currentTime - startTime)..note, 10)
		end
	end
end

updateFilters = function ()
	if updateAwaiting then
		pendingUpdate = true
		writeHeadPositionChange()
		return
	end
	updateAwaiting = true
	-- One label for the entire graph lets vf add replace only our filters.
	local nativeFov = projectionFov(outputProjection, portraitActive())
	local filterString = string.format("@vrrev:lavfi=[%sv360=%s:%s:reset_rot=1:in_stereo=%s:out_stereo=%s:id_fov=%s:d_fov=%.3f:yaw=%.3f:pitch=%s:roll=%.3f:w=%d:h=%d:h_flip=%s:interp=%s,setsar=sar=%.3f%s%s]",in_flip,inputProjection,outputProjection,in_stereo,out_stereo,idfov,nativeFov,yaw,pitch,roll,res*192,res*108,h_flip,scaling,sarOutput,anaglyph_filter,cropClause(res*192, res*108))
	filterIsOn = true
	mp.command_native_async({"no-osd", "vf", "add", filterString}, updateComplete)
	writeHeadPositionChange()
end

local mouse_btn0_cb = function ()
	if toolbar.click() then return end
	dragging = not dragging
	if dragging then
		mp.set_property("cursor-autohide", "always")
	else
		mp.set_property("cursor-autohide", saved_props["cursor-autohide"])
	end 
end

local mouse_pan = function ()
	local MousePosx, MousePosy = mp.get_mouse_pos()
	if toolbar.move(MousePosx, MousePosy) then return end
	if dragging then
		local d = mp.get_property_native("osd-dimensions")
		if not d then return end
		local w, h = d.w - d.ml - d.mr, d.h - d.mt - d.mb
		if w <= 0 or h <= 0 then return end
		local yawpc = (math.max(0, math.min(1, (MousePosx-d.ml)/w))-0.5)*180
		local pitchpc = -(math.max(0, math.min(1, (MousePosy-d.mt)/h))-0.5)*180

		local updateCrop = false

		if smoothMouse then
			if yaw ~= yawpc and math.abs(yaw-yawpc)<0.1 then
				yaw = yawpc
				updateCrop=true
				yaw = math.max(-180,math.min(180,yaw))
			elseif yaw ~= yawpc then
				yaw   = (yawpc+(yaw*5))/6
				yaw = math.max(-180,math.min(180,yaw))
				updateCrop=true
			end

			if pitch ~= pitchpc and math.abs(pitch-pitchpc)<0.1 then
				pitch = pitchpc
				pitch = math.max(-180,math.min(180,pitch))
				updateCrop=true
			elseif pitch ~= pitchpc then
				pitch = (pitchpc+(pitch*5))/6
				pitch = math.max(-180,math.min(180,pitch))
				updateCrop=true
			end
		else
			if yaw ~= yawpc then 
				yaw  = yawpc
				yaw = math.max(-180,math.min(180,yaw))
				updateCrop=true
			end
			if pitch ~= pitchpc then 
				pitch  = pitchpc
				pitch = math.max(-180,math.min(180,pitch))
				updateCrop=true
			end

		end

		if updateCrop then
			updateFilters()
		end

	end
end

local increment_res = function(inc)
	res = res+inc
	res = math.max(math.min(res, 20), 1)
	mp.osd_message(string.format("Out res: %dx%d", res*192.0, res*108.0), 0.5)
	updateFilters()
end

local increment_roll = function (inc)
	roll = roll + inc
	if roll > 180.0 then
		roll = 180.0
	elseif roll < -180.0 then
		roll = -180.0
	end
	mp.osd_message(string.format("Roll: %s°", roll), 0.5)
	updateFilters()
end

local increment_pitch = function (inc)
	pitch = pitch + inc
	if pitch > 180.0 then
		pitch = 180.0
	elseif pitch < -180.0 then
		pitch = -180.0
	end
	mp.osd_message(string.format("Pitch: %s°", pitch), 0.5)
	updateFilters()
end

local increment_yaw = function (inc)
	yaw = yaw+inc
	if yaw > 180.0 then
		yaw = 180.0
	elseif yaw < -180.0 then
		yaw = -180.0
	end
	mp.osd_message(string.format("Yaw: %s°", yaw), 0.5)
	updateFilters()
end

local increment_zoom = function (inc)
	dfov = dfov+inc
	dfov = math.max(math.min(150, dfov), 30)
	mp.osd_message(zoomDescription(), 1)
	updateFilters()
end

local reset_view = function()
	yaw = 0.0
	roll = 0.0
	pitch = 0.0
	mp.osd_message("Reset view.", 0.5)
	updateFilters()
end

local toggleSmoothMouse  = function()
	smoothMouse = not smoothMouse
	if smoothMouse then
		mp.osd_message("Mouse smothing On",0.5)
	else
		mp.osd_message("Mouse smothing Off",0.5)
	end
end

local switchoutputsbs = function()
	if outputMode == 'sbs2l:arcd' then
		out_stereo = '2d'
		outputMode = '2d'
		anaglyph_filter=""
		sarOutput = 1.0
		mp.osd_message("2d output mode")
	elseif outputMode == '2d' then
		out_stereo = 'sbs'
		outputMode = 'sbs'
		anaglyph_filter=""
		sarOutput = 1.0
		mp.osd_message("Side by side full width output mode")
	elseif outputMode == 'sbs' then
		out_stereo = 'sbs'
		outputMode = 'sbs-hw'
		anaglyph_filter=""
		sarOutput = 0.5
		mp.osd_message("side by side half width output mode")
	elseif outputMode == 'sbs-hw' then
		out_stereo = 'sbs'
		outputMode = 'sbs2l:arcg'
		anaglyph_filter=",stereo3d=sbs2l:arcg"
		sarOutput = 0.5
		mp.osd_message("Red cyan gray/monochrome anaglyph output mode")
	elseif outputMode == 'sbs2l:arcg' then
		out_stereo = 'sbs'
		outputMode = 'sbs2l:arbg'
		anaglyph_filter=",stereo3d=sbs2l:arbg"
		sarOutput = 0.5
		mp.osd_message("Red blue gray/monochrome anaglyph output mode")
	elseif outputMode == 'sbs2l:arbg' then
		out_stereo = 'sbs'
		outputMode = 'sbs2l:arcd'
		anaglyph_filter=",stereo3d=sbs2l:arcd"
		sarOutput = 0.5
		mp.osd_message("Red cyan dubois anaglyph output mode")
	end
	updateFilters()
end

local toggleVerticalCrop = function()
	if #verticalAspects == 0 then
		mp.osd_message("Vertical crop: no valid aspects configured", 1.5)
		return
	end
	-- modulo over (count+1) is intentional here: index 0 is the "off" state
	verticalCropInd = (verticalCropInd + 1) % (#verticalAspects + 1)
	local msg
	if verticalCropInd == 0 then
		msg = "Vertical crop: off"
	elseif outputMode ~= '2d' then
		msg = string.format("Vertical crop: %s (only applies in 2d output mode)",
			verticalAspects[verticalCropInd].label)
	else
		local exportDims = cropClause(1920.0, 1080.0):gsub(',crop=', ''):gsub(':', 'x')
		msg = string.format("Vertical crop: %s (export %s)",
			verticalAspects[verticalCropInd].label, exportDims)
	end
	if file_object ~= nil then
		msg = msg .. "\n(does not affect the recording section already in progress)"
	end
	mp.osd_message(msg, 1.5)
	updateFilters()
end

local switchScaler = function()
	if scaling == 'nearest' then
		scaling = 'cubic'
	elseif scaling == 'cubic' then
		scaling = 'lagrange9'
	elseif scaling == 'lagrange9' then
		scaling = 'lanczos'
	elseif scaling == 'lanczos' then
		scaling = 'linear'
	elseif scaling == 'linear' then
		scaling = 'nearest'
	end
	mp.osd_message("Scaling algorithm: " .. scaling,5.5)
	updateFilters()
end

local switchEye = function()
	if h_flip == '0' then
		h_flip  = '1'
		in_flip = 'hflip,'
		mp.osd_message("Right eye",0.5)
	else
		h_flip  = '0'
		in_flip = ''
		mp.osd_message("Left eye",0.5)
	end
	print(in_flip,h_flip)
	updateFilters()
end


local sourceHints = {
	hequirect = "Half-equirectangular VR180",
	equirect = "Full equirectangular panorama",
	fisheye = "Circular fisheye source only",
	pannini = "Pannini source only",
	cylindrical = "Cylindrical panorama only",
	sg = "Stereographic source only",
}

local cycleInputProjection = function()
	inputProjectionInd = inputProjectionInd % #inputProjections + 1
	inputProjection    = inputProjections[inputProjectionInd]
	mp.osd_message("Source: "..inputProjection.." / "..sourceHints[inputProjection]..
		"\nMore > Reset VR180 restores hequirect, 180 degrees, SBS", 2.5)
	updateFilters()
end

local function resetVR180()
	inputProjectionInd, inputProjection = 1, inputProjections[1]
	idfov, in_stereo = 180, "sbs"
	mp.osd_message("Source restored: hequirect / 180 degrees / SBS", 2)
	updateFilters()
end

local selectOutput = function(index)
	if index == outputProjectionInd then return end
	outputProjectionInd = index
	outputProjection    = outputProjections[outputProjectionInd]
	mp.osd_message(outputProjection.." / "..zoomDescription(), 1.5)
	updateFilters()
end

local cycleOutputProjection = function()
	selectOutput(outputProjectionInd % #outputProjections + 1)
end


local switchInputFovBounds = function()
	if idfov == 180.0 then
			idfov = 360.0
	elseif idfov == 360.0 then
		idfov = 90.0
	else
		idfov = 180.0
	end
	mp.osd_message(string.format("Input fov bounds: %s°",idfov),0.5)
	updateFilters()
end

local switchStereoMode = function()
	if in_stereo == 'sbs' then
		in_stereo = 'tb'
	else
		in_stereo = 'sbs'
	end
	mp.osd_message("Input format: " .. in_stereo,0.5)
	updateFilters()
end

local binding_by_name = function(lookup)
	for k, v in pairs(bindings) do
		if v["name"] == lookup then
			return k
		end
	end
end

local function showHelp()
	local o = opts
	mp.osd_message(table.concat({
		o.toggle_toolbar.."  Toolbar     "..o.toggle_vr360.."  VR on/off",
		"Click  Mouse-look     "..o.toggle_smooth.."  Smooth",
		o.pitch_up.." "..o.yaw_down.." "..o.pitch_down.." "..o.yaw_up.."  Look     "..o.reset_view.."  Center",
		o.zoom_in.." "..o.zoom_out.."  Zoom     "..o.roll_left.." "..o.roll_right.."  Roll",
		o.cycle_output.."  Output projection",
		o.cycle_input.."  Source projection",
		o.switch_bounds.."  Source FOV     "..o.switch_stereo.."  SBS/TB",
		o.switch_eye.."  Eye     "..o.switch_output_sbs.."  Output mode",
		o.vertical_crop.."  Crop     "..o.switch_scaler.."  Scaler",
		o.res_up.." "..o.res_down.."  Preview resolution",
		o.new_log_session.."  Record motion",
	}, "\n"), 8)
end

local closeCurrentLog = function(endTime)
	if lasttimePos ~= nil and file_object ~= nil then

		local finalTimeStamp = endTime or mp.get_property("time-pos")
		-- Can be nil while the player is shutting down and the file is already closed
		if finalTimeStamp == nil then
			finalTimeStamp = recordingTimePos or lasttimePos
		end

		file_object:write('#\n')

 		local stats = string.format('# Duration: %s-%s (total %s) %s seconds',
			SecondsToClock(startTime),
			SecondsToClock(finalTimeStamp),
			SecondsToClock(finalTimeStamp - startTime),
			finalTimeStamp - startTime
		)

		print('#')
		file_object:write(stats .. '\n')
		print(stats)

		file_object:write('# Suggested ffmpeg conversion command:\n')

		local job = {
			start=tostring(startTime), stop=tostring(finalTimeStamp), source=filename,
			log=fileobjectFilename, output=outputPath,
			graph=string.format(
				'%sv360=%s:%s:in_stereo=%s:out_stereo=%s:reset_rot=1:id_fov=%s:d_fov=%.3f:yaw=%.3f:pitch=%.3f:roll=%.3f:w=1920:h=1080:interp=cubic:h_flip=%s,setsar=sar=%.3f%s',
				in_flip,inputProjection,init_projection,in_stereo,out_stereo,idfov,init_dfov,
				init_yaw,init_pitch,init_roll,h_flip,sarOutput,init_cropFilter)
		}
		local ok = file_object:write('# ',commandLine(job,false),'\n#\n')
		if file_object:close() and ok then
			latest = job
			appendBatch(job)
		else
			report("Cannot save "..job.log)
		end
		file_object = nil
	end
	lasttimePos = nil
	recordingTimePos = nil
	startTime = nil
	if file_object ~= nil then
		file_object:close()
		file_object = nil
	end
end

local startNewLogSession = function()
	if file_object == nil then
		if mp.get_property_bool("eof-reached") then
			mp.osd_message("Seek back or open another video before recording", 2)
			return
		end
		if not openNewLogFile() then
			return
		end
		writeHeadPositionChange()
		mp.osd_message(string.format("Started Motion Record %s_3dViewHistory_%s.txt",videofilename,fileobjectNumber), 0.5)
	else
		mp.osd_message(string.format("Stopped Motion Record %s_3dViewHistory_%s.txt",videofilename,fileobjectNumber), 2.5)
		writeHeadPositionChange()
		closeCurrentLog()
	end
end

-- Compare the diagonal of a hypothetical flat view after the centered crop.
-- This keeps the suggestion stable when switching projections at the same zoom.
local function suggestedOutput()
	local fraction = 1
	if verticalCropInd ~= 0 and outputMode == '2d' then
		local a = verticalAspects[verticalCropInd]
		local w = math.min(16, 9*a.w/a.h)
		local h = math.min(9, 16*a.h/a.w)
		fraction = math.sqrt((w*w+h*h)/(16*16+9*9))
	end
	if math.tan(math.rad(dfov/2))*fraction > 1 then return 2 end
	return 1
end

local function hitTest(x, y)
	for _, b in ipairs(toolbar.buttons) do
		if x >= b.x and x < b.x+b.w and y >= b.y and y < b.y+b.h then
			return b
		end
	end
end

function toolbar.click()
	local x, y = mp.get_mouse_pos()
	if not toolbar.top or y < toolbar.top then return false end
	local b = hitTest(x, y)
	if b then b.action() end
	return true
end

function toolbar.move(x, y)
	local inside = toolbar.top and y >= toolbar.top or false
	if inside ~= toolbar.inside then
		toolbar.inside = inside
		if dragging then
			mp.set_property("cursor-autohide", inside and "no" or "always")
		end
	end
	if toolbar.hover ~= hitTest(x, y) then toolbar.draw() end
	return inside
end

local function hideToolbar()
	if not toolbar.top then return end
	toolbar.overlay:remove()
	toolbar.buttons = {}
	toolbar.top, toolbar.hover = nil, nil
	if toolbar.inside and dragging then mp.set_property("cursor-autohide", "always") end
	toolbar.inside = false
	mp.set_property_number("video-margin-ratio-bottom", toolbar.margin)
end

-- Draw in OSD pixels. Each 760-unit row folds into two groups in a narrow
-- window. The rectangles used for drawing also define the mouse targets.
function toolbar.draw()
	local w, h = mp.get_osd_size()
	if not opts.enabled or not opts.toolbar or not w or w <= 0 or h <= 0
		or mp.get_property_bool("fullscreen") or not mp.get_property_bool("keepaspect")
		or mp.get_property_bool("osc") then
		hideToolbar()
		return
	end
	local narrow = w < 660
	local rows = (toolbar.expanded and 3 or 2) * (narrow and 2 or 1)
	local scale = math.min(1.35, w/(narrow and 380 or 760), h*0.40/(rows*34+8))
	local height = math.ceil((rows*34+8)*scale)
	local top = h-height
	if not toolbar.top or top ~= toolbar.top or h ~= toolbar.h then
		mp.set_property_number("video-margin-ratio-bottom", math.max(toolbar.margin, height/h))
	end
	toolbar.top, toolbar.h = top, h
	toolbar.buttons = {}
	local ass = {}
	local function rect(x, y, width, height, color)
		ass[#ass+1] = string.format(
			"{\\an7\\pos(%d,%d)\\bord0\\shad0\\1c&H%s&\\p1}m 0 0 l %d 0 %d %d 0 %d",
			x, y, color, width, width, height, height)
	end
	local function label(x, y, value, color, size, bold)
		local safe = value:gsub("{", "\\{")
		ass[#ass+1] = string.format(
			"{\\an5\\pos(%d,%d)\\fnArial\\fs%.2f\\bord0\\shad0\\b%d\\1c&H%s&}%s",
			x, y, size*scale, bold and 1 or 0, color, safe)
	end
	-- ASS colors are BGR.
	rect(0, top, w, height, "201914")
	local mx, my = mp.get_mouse_pos()
	local groupWidth = narrow and w or w/2
	local group, offset = 0, 0
	local hint
	local function button(units, title, key, action, state, description)
		local row = narrow and group or math.floor(group/2)
		local base = narrow and 0 or group%2*groupWidth
		local x = math.floor(base+offset*groupWidth/380+3*scale)
		local y = math.floor(top+(7+row*34)*scale)
		local bw = math.floor(base+(offset+units)*groupWidth/380-3*scale)-x
		local bh = math.floor(28*scale)
		offset = offset+units
		if offset == 380 then group, offset = group+1, 0 end
		if key then
			local shortcut = opts[key]
			action = bindings[shortcut].fn
			key = shortcut == "TAB" and "Tab" or shortcut
		end
		local hover = action and mx >= x and mx < x+bw and my >= y and my < y+bh
		if hover then hint = description end
		local bg = state == "record" and "453596" or state == "active" and "665221"
			or state == "tip" and "413123" or "362D25"
		if action then
			table.insert(toolbar.buttons, {x=x,y=y,w=bw,h=bh,action=action})
			rect(x,y,bw,bh,hover and "68513B" or bg)
			if state == "active" or hover then rect(x,y+bh-2,bw,2,"CCDF64") end
		end
		local cy = math.floor(y+bh/2)
		local shortcut = key and (" ["..key.."]") or ""
		if (#title+#shortcut)*6.5*scale > bw then shortcut = "" end
		local size = math.min(16, bw/(scale*math.max(1,#title+#shortcut)*0.48))
		label(math.floor(x+bw/2),cy,title..shortcut,
			state == "tip" and "D4EB85" or "F9F5EE",size,state == "active" or not action)
	end

	local paused = mp.get_property_bool("pause")
	button(108, paused and "Play [Space]" or "Pause [Space]", nil, function() mp.commandv("cycle","pause") end)
	button(60, "Out", "zoom_out")
	button(60, string.format("%g°",dfov))
	button(56, "In", "zoom_in")
	button(96, "Center", "reset_view")
	button(82, h_flip == "0" and "Eye L" or "Eye R", "switch_eye", nil, nil, "Switch left / right source eye")
	local crop = outputMode == "2d" and verticalAspects[verticalCropInd]
	button(86, crop and crop.label or "Crop", "vertical_crop", nil, crop and "active")
	button(90, file_object and "Stop" or "Record", "new_log_session", nil, file_object and "record",
		"Start / stop a motion log for export")
	button(68, "Help", "show_help")
	button(54, toolbar.expanded and "Less" or "More", nil, function()
		toolbar.expanded = not toolbar.expanded
	end, nil, "Source format, specialty views and quality")

	local names = {"Flat","Stereographic","Pannini","Cylindrical"}
	local descriptions = {
		"Straight lines, stretched edges at wide FOV",
		"Less edge stretch, but lines can bow",
		"Specialty wide view with upright verticals",
		"Panoramas with curved horizontal lines",
	}
	button(154, "Source "..inputProjection, "cycle_input", nil, nil, sourceHints[inputProjection])
	local specialty = outputProjectionInd > 2
	button(specialty and 108 or 72, specialty and names[outputProjectionInd] or "View", "cycle_output",
		nil, specialty and "active", "Cycle output projection")
	local function projection(i, units)
		button(units, names[i], nil, function() selectOutput(i) end, i == outputProjectionInd and "active", descriptions[i])
	end
	projection(1,48)
	if specialty then
		button(70, "SG", nil, function() selectOutput(2) end, nil, "Stereographic view")
	else
		projection(2,106)
	end
	-- Fill the advice area last so hover hints can use it too.
	local adviceGroup = group
	if toolbar.expanded then
		group = group+1
		button(142, "Reset VR180", nil, resetVR180, nil, "Source: hequirect / 180 / SBS")
		button(84, string.format("%g°",idfov), "switch_bounds", nil, nil, "Source FOV. Use In / Out to zoom")
		button(66, in_stereo:upper(), "switch_stereo", nil, nil, "Source layout: side by side / top and bottom")
		button(88, outputMode, "switch_output_sbs", nil, nil, "Output mode: 2D, stereo or anaglyph")
		projection(3,84)
		projection(4,102)
		button(56, "-", "res_down")
		button(82, res*108 .. "p")
		button(56, "+", "res_up")
	end
	group = adviceGroup
	local tip = suggestedOutput()
	local reason = tip == 1 and "straight lines" or "less edge stretch"
	if portraitActive() and (outputProjection == "flat" or outputProjection == "sg") then
		reason = string.format("%s / %.0f° V",tip == 1 and "lines" or "less stretch", math.deg(2*verticalHalfAngle()))
	end
	local prefix = (tip == outputProjectionInd and "Keep " or "Try ")..names[tip]
	offset = 230
	button(72, "Logs", nil, function() openFolder(logs) end, nil, "Open recordings folder")
	button(78, rendering and "Busy" or "Render", nil, renderLatest, rendering and "active",
		"Render last stopped recording")
	group, offset = adviceGroup, 0
	if tip == 2 then prefix = (tip == outputProjectionInd and "Keep SG" or "Try SG") end
	button(230, hint or prefix.." / "..reason, nil, function() selectOutput(tip) end, "tip")
	toolbar.hover = hitTest(mx,my)
	toolbar.overlay.res_x, toolbar.overlay.res_y = w, h
	toolbar.overlay.data = table.concat(ass, "\n")
	toolbar.overlay:update()
end

local function toggleToolbar()
	opts.toolbar = not opts.toolbar
end

local onExit = function()
	closeCurrentLog()
	if opts.enabled and filterIsOn then toolbar.draw() end
end

-- With keep-open, mpv holds the last frame without unloading the file.
local function onPlaybackEnd(_, reached)
	if not reached or not file_object then return end
	writeHeadPositionChange()
	mp.osd_message("Recording stopped at end of video", 2)
	closeCurrentLog(mp.get_property("duration"))
	toolbar.draw()
end

local requestedHwdec = function()
	local hw = tostring(opts.hwdec)
	if hw == "yes" or hw == "auto" then
		return "auto-copy"
	elseif hw == "auto-safe" then
		return "auto-copy-safe"
	end
	return hw
end

local save_props = function()
	for k, _ in pairs(saved_props) do
		local propv = (mp.get_property(k) or "NIL")
		saved_props[k] = propv

		if k == "hwdec" then
			local hw = requestedHwdec()
			if hw == "no" then
				if propv ~= "no" then
					-- Non-copy hardware decoding keeps frames in GPU memory where the
					-- CPU v360 filter cannot reach them:
					-- Error: [ffmpeg] Impossible to convert between the formats supported by
					-- the filter 'mpv_src_default_in' and the filter 'auto_scaler_0'
					mp.osd_message("Temporarily turning off hardware decoding.", 1.5)
					mp.set_property("hwdec", "no")
				end
			elseif propv ~= hw then
				mp.osd_message(string.format("Using hardware decoding: %s", hw), 1.5)
				mp.set_property("hwdec", hw)
			end
		end
	end
end

local restore_props = function()
	for k, v in pairs(saved_props) do
		if v ~= "NIL" then
			if k == "hwdec" then
				-- Can also be displayed in osd console with "show-text ${hwdec-current}"
				mp.osd_message(string.format("Restoring hardware acceleration: %s", v), 1.5)
			end
			mp.set_property(k, v)
		end
	end

	for k, _ in pairs(saved_props) do
		saved_props[k] = "NIL"
	end
end

local restore_keybinds = function()
	-- There is no need to re-apply the previous key-bindings if they have been
	-- forcibly rebound by our script. They are still there after removal.
	for k,v in pairs(bindings) do
		if k == binding_by_name("toggle_vr360") then
			print("Keeping key bind to toggle vr360: " .. k)
		else
			mp.remove_key_binding(v["name"])
		end
	end
end

local recordingStatusTimer = nil

local function withToolbarRefresh(fn)
	return function()
		fn()
		toolbar.draw()
	end
end

local initFunction = function()
	save_props()
	for key, pref in pairs(bindings) do
		local fn = pref.fn
		if fn ~= mouse_pan and pref.name ~= "toggle_vr360" then
			fn = withToolbarRefresh(fn)
		end
		mp.add_forced_key_binding(key, pref.name, fn, pref.flags)
	end

	mp.set_property("osc", opts["osc"])
	-- fullscreen=yes forces fullscreen on activation; anything else leaves
	-- the current window state alone (restored on toggle-off either way).
	if opts["fullscreen"] == "yes" then
		mp.set_property("fullscreen", "yes")
	end
	mp.set_property("osd-font-size", opts["osd-font-size"])
	toolbar.margin = mp.get_property_number("video-margin-ratio-bottom", 0)
	toolbar.overlay = toolbar.overlay or mp.create_osd_overlay("ass-events")
	for _, name in ipairs({"osd-width","osd-height","fullscreen","keepaspect","osc","pause"}) do
		mp.observe_property(name, "native", toolbar.draw)
	end

	mp.observe_property("eof-reached", "bool", onPlaybackEnd)
	mp.register_event("end-file", onExit)
	mp.register_event("shutdown", onExit)

	recordingStatusTimer = mp.add_periodic_timer(0.1, printRecordingStatus)

	updateFilters()
end

local teardownFunction = function()
	if recordingStatusTimer ~= nil and recordingStatusTimer:is_enabled() then
		recordingStatusTimer:kill()
		recordingStatusTimer = nil
	end
	filterIsOn = false
	pendingUpdate = false
	dragging = false
	mp.unobserve_property(toolbar.draw)
	mp.unobserve_property(onPlaybackEnd)
	hideToolbar()
	mp.unregister_event(onExit)
	onExit()
	-- Remove bindings before to avoid updating the filter with mouse movements
	restore_keybinds()
	-- Remove filter before restoring hardware acceleration to avoid potential errors
	mp.command_native({"no-osd", "vf", "remove", "@vrrev"})
	restore_props()
end

local toggleVR = function()
	if not opts.enabled then
		opts.enabled = true
		initFunction()
		return
	end
	teardownFunction()
	opts.enabled = false
end

bindings = {
	[opts.toggle_toolbar]	=	{name="toggle_toolbar",		fn=toggleToolbar		},
	[opts.toggle_vr360]		=	{name="toggle_vr360",		fn=toggleVR				},
	[opts.cycle_input]		=	{name="cycle_input",		fn=cycleInputProjection },
	[opts.cycle_output]		=	{name="cycle_output",		fn=cycleOutputProjection },
	[opts.roll_left]		=	{name="roll_left",			fn=function() increment_roll(-1) end,	flags={repeatable=true}},
	[opts.roll_right]		=	{name="roll_right",			fn=function() increment_roll(1) end,	flags={repeatable=true}},
	[opts.write_log]		=	{name="write_log",			fn=writeHeadPositionChange },
	[opts.pitch_up]			=	{name="pitch_up",			fn=function() increment_pitch(1) end,	flags={repeatable=true}},
	[opts.pitch_down]		=	{name="pitch_down",			fn=function() increment_pitch(-1) end,	flags={repeatable=true}},
	[opts.yaw_up]			=	{name="yaw_up",				fn=function() increment_yaw(1) end,		flags={repeatable=true}},
	[opts.yaw_down]			=	{name="yaw_down",			fn=function() increment_yaw(-1) end,	flags={repeatable=true}},
	[opts.easy_crop]		=	{name="easy_crop",			fn=updateFilters,						flags={repeatable=true}},
	[opts.res_up]			=	{name="res_up",				fn=function() increment_res(1) end,		flags={repeatable=true}},
	[opts.res_down]			=	{name="res_down",			fn=function() increment_res(-1) end,	flags={repeatable=true}},
	[opts.zoom_in]			=	{name="zoom_in",			fn=function() increment_zoom(-1) end,	flags={repeatable=true}},
	[opts.zoom_out]			=	{name="zoom_out",			fn=function() increment_zoom(1) end,	flags={repeatable=true}},
	[opts.wzoom_out]		=	{name="wzoom_out",			fn=function() increment_zoom(1) end },
	[opts.wzoom_in] 		=	{name="wzoom_in",			fn=function() increment_zoom(-1) end },
	[opts.reset_view] 		=	{name="reset_view",			fn=reset_view 			},
	[opts.switch_stereo]	=	{name="switch_stereo",		fn=switchStereoMode		},
	[opts.switch_eye]		=	{name="switch_eye",			fn=switchEye			},
	[opts.switch_scaler]	=	{name="switch_scaler",		fn=switchScaler			},
	[opts.switch_output_sbs]=	{name="switch_output_sbs",	fn=switchoutputsbs		},
	[opts.vertical_crop]	=	{name="vertical_crop",		fn=toggleVerticalCrop	},
	[opts.toggle_smooth]	=	{name="toggle_smooth",		fn=toggleSmoothMouse	},
	[opts.switch_bounds]	=	{name="switch_bounds",		fn=switchInputFovBounds	},
	[opts.new_log_session]	=	{name="new_log_session",	fn=startNewLogSession	},
	[opts.grab_mouse]		=	{name="grab_mouse",			fn=mouse_btn0_cb		},
	[opts.mouse_pan]		=	{name="mouse_pan",			fn=mouse_pan			},
	[opts.show_help]		=	{name="show_help",			fn=showHelp				}
}

local register_toggle_key = function ()
	-- mp.add_forced_key_binding("v", "toggle_vr360", toggleVR)
	for k,v in pairs(bindings) do
		if v["name"] == "toggle_vr360" then
			mp.add_forced_key_binding(k, "toggle_vr360", v["fn"])
			return
		end
	end
end

register_toggle_key()

if opts.enabled == true then
	initFunction()
end
