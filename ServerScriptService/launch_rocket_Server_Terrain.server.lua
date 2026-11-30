-- 2026-11-30：障碍改为每个客户端本地每局生成（每人一套独立随机地图）。
-- 服务端不再生成 GeneratedObstacles，也不再预构建障碍缓存。
-- 生成器模块在 ReplicatedStorage.launch_rocket_TerrainGen，由客户端在登机时调用。
return
