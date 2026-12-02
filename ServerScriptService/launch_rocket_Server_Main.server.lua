local DEBUG_SMAIN = false
local _rawPrint, _rawWarn = print, warn
local function mprint(...) if DEBUG_SMAIN then _rawPrint(...) end end
local function mwarn(...) if DEBUG_SMAIN then _rawWarn(...) end end
-- ============================================================
-- ⚠️ launch_rocket_Server_Main.lua ——【服务端 Script】入口
--    放置：ServerScriptService（和 launch_rocket_Config / Data / Scene / Flight / Ambient 同级）
--    ❌ 不要贴到 launch_rocket_Client_Main（那是 StarterPlayerScripts 里的 LocalScript）
--    判断方法：本文件里出现 game:GetService("StarterGui") 强制横屏 + require 服务端模块；
--             客户端入口只有 require(script.Parent.launch_rocket_Client_XXX)
-- ============================================================
-- 装配顺序：Config → Data → Scene → Flight → Ambient
-- Ambient（无玩家区域自动发射）必须最后装配：它运行期要读 Scene 的符号与 Flight 的物理函数

-- ==================== 防贴错守卫 ====================
-- 若被误贴进 PlayerScripts（客户端），这里没有 Config 模块，直接给出明确提示并退出，
-- 不再抛出 "launch_rocket_Config is not a valid member of PlayerScripts" 这种难懂的报错。
if not (script.Parent and script.Parent:FindFirstChild("launch_rocket_Config")) then
	mwarn("[RocketIncremental] ⚠️ 贴错位置了：launch_rocket_Server_Main 是【服务端 Script】入口，"
		.. "要放在 ServerScriptService 里、和 launch_rocket_Config 等同级。"
		.. "当前容器里没有 launch_rocket_Config（很可能贴进了 Client_Main 的 LocalScript）。")
	return
end

-- ==================== 手机端强制横屏 ====================
-- 需求：手机玩的时候默认竖屏，这里统一锁成横屏。
-- ScreenOrientation 属于 StarterGui，服务端赋值后对所有客户端生效：
--   LandscapeSensor = 横屏，且允许跟随设备左右翻转（比固定 LandscapeLeft/Right 更自然，
--   玩家怎么拿手机都是横的）；如需死锁一个方向，改成 Enum.ScreenOrientation.LandscapeLeft。
-- 注：个别客户端在加入瞬间会按本地缓存重置方向，故 PlayerAdded 时再补一次（幂等，无副作用）。
local StarterGui = game:GetService("StarterGui")
local function forceLandscape()
	pcall(function()
		StarterGui.ScreenOrientation = Enum.ScreenOrientation.LandscapeSensor
	end)
end
forceLandscape()
local Analytics = require(script.Parent:WaitForChild("launch_rocket_Server_Analytics"))
game:GetService("Players").PlayerAdded:Connect(function(player)
	Analytics.logOnboardingStep(player, 1, "Joined")
	task.defer(forceLandscape)
end)
mprint("[RocketIncremental] 已强制横屏（LandscapeSensor）")

-- ==================== 模块装配 ====================
local Config = require(script.Parent.launch_rocket_Config)
local Data   = require(script.Parent.launch_rocket_Server_Data)
local Scene  = require(script.Parent.launch_rocket_Server_Scene)
local Flight = require(script.Parent.launch_rocket_Server_Flight)
-- 世界传送门（交互 + 高度超限自动传送）：挂在 Flight 之后，Flight 会读它挂到 M 上的函数
local portalModule = script.Parent:FindFirstChild("launch_rocket_WorldPortal")
if portalModule then
	local okP, errP = pcall(function() require(portalModule) end)
	if not okP then mwarn("[RocketIncremental] WorldPortal 装配失败: " .. tostring(errP)) end
else
	mwarn("[RocketIncremental] 未找到 launch_rocket_WorldPortal（ModuleScript），世界传送门已跳过")
end

-- 无玩家区域自动发射（放在最后装配）：模块缺失时不阻断整条服务端启动链路，只跳过该功能
local ambientModule = script.Parent:FindFirstChild("launch_rocket_Server_Ambient")
if ambientModule then
	require(ambientModule)
else
	mwarn("[RocketIncremental] 未找到 launch_rocket_Server_Ambient（ModuleScript），无玩家区域自动发射已跳过")
end
mprint("[RocketIncremental] 服务端装配完成：Config + Data + Scene + Flight + Ambient")
