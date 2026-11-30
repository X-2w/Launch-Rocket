-- ============================================================
-- launch_rocket_Server_Terrain  （Script）
-- 服务端开房时一次性生成障碍地形（薄壳），生成逻辑在 launch_rocket_TerrainGen 模块。
-- 编辑器测试：Studio 命令栏 loadstring 调用 launch_rocket_TerrainGen.generate（见模块头注释）
-- 运行时存在，不向工作空间保存任何信息。配置来源：launch_rocket_Config.terrainGen（飞书 FuWJOZ）
-- ============================================================

local RunService = game:GetService("RunService")
if not RunService:IsServer() then
	return
end

local TerrainGen = require(script.Parent:WaitForChild("launch_rocket_TerrainGen"))
local Config = require(script.Parent:WaitForChild("launch_rocket_Config"))

-- 2026-11-13 障碍密度实测：测试模块自己生成 TestObstacles，不再铺世界地形
if Config.testRun and Config.testRun.enabled then
	print("[TestRun] 测试模式：跳过世界地形生成")
	return
end

TerrainGen.generate(Config.terrainGen, workspace, Config.scaleStudsPerKm)   -- 高度映射：km×scaleStudsPerKm→studs
-- v6.55d：生成完成后立即预构建障碍检测缓存（Server_Flight 已加载时），首飞零卡顿；
-- 未加载则返回 false，Server_Flight 首飞惰性构建兜底，语义不变
local M = require(script.Parent:WaitForChild("launch_rocket_Server_Data"))
if M.primeObstacleCache then M.primeObstacleCache() end
