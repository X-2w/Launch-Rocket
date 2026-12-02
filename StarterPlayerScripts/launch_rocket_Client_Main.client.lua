local DEBUG_CMAIN = false
local _rawPrint, _rawWarn = print, warn
local function mprint(...) if DEBUG_CMAIN then _rawPrint(...) end end
local function mwarn(...) if DEBUG_CMAIN then _rawWarn(...) end end
-- ============================================================
-- ⚠️ launch_rocket_Client_Main.lua ——【客户端 LocalScript】入口
--    放置：StarterPlayer > StarterPlayerScripts（和 launch_rocket_Client_UI / Skybox / Audio / FX / Flight 同级）
--    ❌ 不要贴 launch_rocket_Server_Main 的内容（那是 ServerScriptService 里的 Script，
--       里面 require 的是服务端模块，贴到这里会报
--       "launch_rocket_Config is not a valid member of PlayerScripts"）
--    本文件只做一件事：按顺序 require 客户端模块。
-- ============================================================
-- 装配顺序：UI（导出 M 总线）→ Skybox（按高度切天空盒，依赖 M.NotifyEvent）→
--          Audio（BGM/引擎/撞击/点击音）→ FX（起飞特效，自监听广播）→ Flight（相机/视觉/输入）

-- ==================== 防贴错守卫 ====================
if not (script.Parent and script.Parent:FindFirstChild("launch_rocket_Client_UI")) then
	mwarn("[RocketIncremental] ⚠️ 贴错内容了：launch_rocket_Client_Main 只应该 require 客户端模块，"
		.. "当前容器里没有 launch_rocket_Client_UI。"
		.. "如果这里出现的是 require(launch_rocket_Config/Server_Data/...) 那说明贴成了服务端 Main，请换回客户端版本。")
	return
end

local UI     = require(script.Parent.launch_rocket_Client_UI)
local Skybox = require(script.Parent.launch_rocket_Client_Skybox)
local Audio  = require(script.Parent.launch_rocket_Client_Audio)
UI.playClick = Audio.playClick   -- 注入点击音到 UI 总线（installPressFeedback 调用）
UI.startCountdown = Audio.startCountdown
UI.stopCountdown = Audio.stopCountdown
UI.playMoveTap = Audio.playMoveTap
UI.startMoveHold = Audio.startMoveHold
UI.stopMoveHold = Audio.stopMoveHold
local FX     = require(script.Parent.launch_rocket_Client_FX)
-- 镜头震动：起飞（强→弱→平稳）/ 撞击（小震一下）/ 站在起飞火箭旁边（持续）
local shakeModule = script.Parent:FindFirstChild("launch_rocket_Client_CameraShake")
if shakeModule then
	require(shakeModule)
else
	mwarn("[RocketIncremental] 未找到 launch_rocket_Client_CameraShake（ModuleScript），镜头震动已跳过")
end
-- 机器人火箭的特效 + 位置化引擎声（监听 RocketVisualEvent 的 ambient_* 广播，自带驱动，无需外部调用）
local ambientFxModule = script.Parent:FindFirstChild("launch_rocket_Client_AmbientFX")
if ambientFxModule then
	require(ambientFxModule)
else
	mwarn("[RocketIncremental] 未找到 launch_rocket_Client_AmbientFX（ModuleScript），机器人火箭将没有特效/音效")
end
local Flight = require(script.Parent.launch_rocket_Client_Flight)
mprint("[RocketIncremental] 客户端装配完成：UI + Skybox + Audio + FX + Shake + AmbientFX + Flight_Pin")
