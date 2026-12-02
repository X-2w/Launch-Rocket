-- launch_rocket_Server_Analytics.lua
--   官方分析埋点封装：AnalyticsService → Creator Hub 看板（Custom / Economy / Funnel）
--   只在服务端调；Studio 里直接跳过（Studio 发的事件记不到）
--   每次调用 pcall，失败只 warn，绝不影响游戏逻辑
--   自定义字段值必须是字符串并分桶；经济事件只在操作成功后记，金额恒为正
local AnalyticsService = game:GetService("AnalyticsService")
local RunService = game:GetService("RunService")

local M = {}
local IN_STUDIO = RunService:IsStudio()

local F1 = Enum.AnalyticsCustomFieldKeys.CustomField01.Name
local F2 = Enum.AnalyticsCustomFieldKeys.CustomField02.Name
local F3 = Enum.AnalyticsCustomFieldKeys.CustomField03.Name

local function safeCall(fn, what)
	if IN_STUDIO then return end
	local ok, err = pcall(fn)
	if not ok then
		warn("[Analytics] " .. what .. " 失败: " .. tostring(err))
	end
end

local function tanksBucket(tanks)
	tanks = tanks or 0
	if tanks <= 0 then return "Tanks - 0" end
	if tanks <= 3 then return "Tanks - 1-3" end
	return "Tanks - 4+"
end

function M.logOnboardingStep(player, step, stepName)
	if not player then return end
	safeCall(function()
		AnalyticsService:LogOnboardingFunnelStepEvent(player, step, stepName)
	end, "Onboarding step " .. tostring(step))
end

-- data = { height=km, stageReached=1-5, tanks=n, hits=n, model="STS"/"SLS" }
function M.logFlightSettled(player, data)
	if not player or not data then return end
	local fields = {
		[F1] = "Stage - " .. tostring(data.stageReached or 0),
		[F2] = tanksBucket(data.tanks),
		[F3] = tostring(data.model or "STS"),
	}
	safeCall(function()
		AnalyticsService:LogCustomEvent(player, "FlightSettled", data.height or 0, fields)
	end, "FlightSettled")
	safeCall(function()
		AnalyticsService:LogCustomEvent(player, "FlightTanks", data.tanks or 0, fields)
	end, "FlightTanks")
	safeCall(function()
		AnalyticsService:LogCustomEvent(player, "FlightHits", data.hits or 0, fields)
	end, "FlightHits")
end

function M.logRebirth(player, rebirthCount)
	if not player then return end
	safeCall(function()
		AnalyticsService:LogCustomEvent(player, "Rebirth", rebirthCount or 1, {
			[F1] = "Rebirth - " .. tostring(rebirthCount or 1),
		})
	end, "Rebirth")
end

function M.logCoinsEarned(player, amount, balance)
	if not player or not amount or amount <= 0 then return end
	safeCall(function()
		AnalyticsService:LogEconomyEvent(
			player,
			Enum.AnalyticsEconomyFlowType.Source,
			"Coins",
			amount,
			balance or 0,
			Enum.AnalyticsEconomyTransactionType.Gameplay.Name,
			"FlightSettlement"
		)
	end, "CoinsEarned")
end

function M.logCoinsSpent(player, amount, balance, sku)
	if not player or not amount or amount <= 0 then return end
	safeCall(function()
		AnalyticsService:LogEconomyEvent(
			player,
			Enum.AnalyticsEconomyFlowType.Sink,
			"Coins",
			amount,
			balance or 0,
			Enum.AnalyticsEconomyTransactionType.Shop.Name,
			sku or "Shop"
		)
	end, "CoinsSpent")
end

return M