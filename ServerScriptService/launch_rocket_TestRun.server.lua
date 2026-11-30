-- ============================================================
-- launch_rocket_TestRun （Script，服务端） 2026-11-13
-- 测试模式控制器：不创建自定义飞行/模型；只负责 UI 参数、启动正常火箭飞行、轮询测试数据。
-- 障碍生成、飞行、命中判定全部复用原 Flight / TerrainGen / 原始模型。
-- ============================================================
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local Players = game:GetService("Players")
local ServerScriptService = game:GetService("ServerScriptService")
local Config = require(ServerScriptService:WaitForChild("launch_rocket_Config"))
local T = Config.testRun
if not T or not T.enabled then
	ReplicatedStorage:SetAttribute("TestModeEnabled", false)
	return
end
ReplicatedStorage:SetAttribute("TestModeEnabled", true)

local M = require(ServerScriptService:WaitForChild("launch_rocket_Server_Data"))
require(ServerScriptService:WaitForChild("launch_rocket_Server_Flight"))   -- 确保 __startFlightForTest 已注册

local function getEvent(name)
	local e = ReplicatedStorage:FindFirstChild(name)
	if not e then
		e = Instance.new("RemoteEvent")
		e.Name = name
		e.Parent = ReplicatedStorage
	end
	return e
end
local Control = getEvent("TestControl")
local Status = getEvent("TestStatus")
local Round = getEvent("TestRound")
local Init = getEvent("TestInit")

local function notify(player, msg)
	if M.NotifyEvent then M.NotifyEvent:FireClient(player, { type = "log", msg = msg }) end
end

local function sendInit(player)
	Init:FireClient(player, {
		speedOptions = T.speedOptions or { 40, 60, 80, 100, 200, 300, 400 },
		densityOptions = T.densityOptions or { 0.5, 1, 2, 3, 4, 5, 6 },
		tankDensityOptions = T.tankDensityOptions or { 0.1, 0.2, 0.5, 1.0 },
		speed = T.speedStuds or 100,
		density = T.densityPerKm or 2,
		tankDensity = T.tankDensityPerKm or 0.2,
		height = T.heightKm or 100,
	})
end

local activePlayer, lastStatus, running = nil, nil, false
local acc = 0
local results = {}
_G.__TestResults = results

local function makeStatus(f)
	if f and f.testMode then
		local hits = f.testHits or 0
		local passed = f.testPassed or 0
		local enc = hits + passed
		local obsTotal = f.testObstacleTotal or 0
		local hEnd = f.testHeightEnd or T.heightKm or 100
		local tankTotal = f.testTankTotal or 0
		local tankGot = f.testTankCollected or 0
		local tankMissed = f.testTankMissed or 0
		return {
			running = true,
			speed = f.testSpeed or 0,
			density = f.testDensity or 0,
			tankDensity = f.testTankDensity or 0,
			height = f.height or 0,
			heightEnd = hEnd,
			obstacleTotal = obsTotal,
			actualDensity = obsTotal / math.max(hEnd, 1),
			hits = hits,
			passed = passed,
			encounters = enc,
			rate = enc > 0 and (hits / enc * 100) or 0,
			tanksPlaced = tankTotal,
			tanksGot = tankGot,
			tanksMissed = tankMissed,
			pickup = tankTotal > 0 and (tankGot / tankTotal * 100) or 0,
			seed = f.testSeed or 0,
		}
	end
	return {
		running = false,
		speed = T.speedStuds or 100,
		density = T.densityPerKm or 2,
		tankDensity = T.tankDensityPerKm or 0,
		height = 0,
		heightEnd = T.heightKm or 100,
		obstacleTotal = 0,
		actualDensity = 0,
		hits = 0,
		passed = 0,
		encounters = 0,
		rate = 0,
		tanksPlaced = 0,
		tanksGot = 0,
		tanksMissed = 0,
		pickup = 0,
		seed = 0,
	}
end

Control.OnServerEvent:Connect(function(player, data)
	if type(data) ~= "table" then return end
	local action = data.action
	if action == "init" then
		sendInit(player)
	elseif action == "setSpeed" then
		if not (activePlayer and running) then
			T.speedStuds = math.clamp(tonumber(data.value) or T.speedStuds, 10, 400)
			Status:FireClient(player, makeStatus(nil))
		end
	elseif action == "setDensity" then
		if not (activePlayer and running) then
			T.densityPerKm = math.clamp(tonumber(data.value) or T.densityPerKm, 0.1, 20)
			Status:FireClient(player, makeStatus(nil))
		end
	elseif action == "setTankDensity" then
		if not (activePlayer and running) then
			T.tankDensityPerKm = math.clamp(tonumber(data.value) or T.tankDensityPerKm, 0, 5)
			Status:FireClient(player, makeStatus(nil))
		end
	elseif action == "dump" then
		print("[T-DUMP] speed,density,tankDensity,obstacles,hits,passed,encounters,rate,tanksPlaced,tanksGot,pickup,actualDensity,height,seed")
		for _, r in ipairs(results) do
			print(string.format("[T-DUMP] %d,%.2f,%.2f,%d,%d,%d,%d,%.2f,%d,%d,%.1f,%.2f,%.0f,%d",
				r.speed or 0, r.density or 0, r.tankDensity or 0, r.obstacles or 0, r.hits or 0, r.passed or 0,
				r.encounters or 0, r.rate or 0, r.tanksPlaced or 0, r.tanksGot or 0, r.pickup or 0, r.actualDensity or 0, r.height or 0, r.seed or 0))
		end
		notify(player, string.format("已导出 %d 轮结果到 Output", #results))
	elseif action == "start" then
		if activePlayer and running then
			notify(player, "测试飞行中，先停止")
			return
		end
		local prof = M.getProfile(player)
		if not prof then return end
		if prof.flying then
			notify(player, "正在飞行中")
			return
		end
		if not prof.boardedRocket then
			notify(player, "先按 AUTO 登机（或走到火箭旁）再开始")
			return
		end
		if M.__startFlightForTest then
			M.__startFlightForTest(player, 1.1)
		else
			notify(player, "飞行模块未就绪")
		end
	end
end)

Players.PlayerAdded:Connect(function(p)
	task.wait(0.5)
	sendInit(p)
end)
for _, p in ipairs(Players:GetPlayers()) do sendInit(p) end

RunService.Heartbeat:Connect(function(dt)
	acc = acc + dt
	if acc < 0.1 then return end
	acc = 0
	local foundP, foundF
	for p, prof in pairs(M.profiles or {}) do
		local f = prof and prof.flying
		if f and f.testMode then
			foundP, foundF = p, f
			break
		end
	end
	if foundP and foundF then
		if activePlayer ~= foundP then
			activePlayer = foundP
			running = true
		end
		local data = makeStatus(foundF)
		lastStatus = data
		Status:FireClient(foundP, data)
	elseif activePlayer then
		local p = activePlayer
		local data = lastStatus or makeStatus(nil)
		data.running = false
		if (data.encounters or 0) > 0 then
			local rec = {
				speed = data.speed, density = data.density, tankDensity = data.tankDensity,
				obstacles = data.obstacleTotal, hits = data.hits, passed = data.passed,
				encounters = data.encounters, rate = data.rate,
				tanksPlaced = data.tanksPlaced, tanksGot = data.tanksGot, pickup = data.pickup,
				actualDensity = data.actualDensity, height = data.heightEnd,
				seed = data.seed or 0,
			}
			results[#results + 1] = rec
			print(string.format("[T-REC] %d,%.2f,%.2f,%d,%d,%d,%d,%.2f,%d,%d,%.1f,%.2f,%.0f,%d",
				rec.speed or 0, rec.density or 0, rec.tankDensity or 0, rec.obstacles or 0, rec.hits or 0, rec.passed or 0,
				rec.encounters or 0, rec.rate or 0, rec.tanksPlaced or 0, rec.tanksGot or 0, rec.pickup or 0, rec.actualDensity or 0, rec.height or 0, rec.seed or 0))
		end
		Status:FireClient(p, data)
		Round:FireClient(p, data)
		activePlayer = nil
		running = false
		lastStatus = nil
	end
end)
