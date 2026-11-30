---
AIGC:
    Label: "1"
    ContentProducer: 001191440300708461136T1XGW3
    ProduceID: 298632bafbb2d7f7ee80ab68387f191b_14f8f9b0ea5c11f1aa8b525400dc9a98
    ReservedCode1: U1uF8KUIohlebouhJ4KDtfSana4dPf5iRQdJavOm3wiAg8n/ekj2eT0YtXH2Nof/NwKUW67hOBf0l9Y4XuBzm35U9DpLL/QRdATBtgw2tv+FUirusmowCUpDt1MzhMv+hbY++gQkmPnD5nxGK8WjPartA90Ok+cEfLob9L4ZT+opcv9wnrNzBVuRtHU=
    ContentPropagator: 001191440300708461136T1XGW3
    PropagateID: 298632bafbb2d7f7ee80ab68387f191b_14f8f9b0ea5c11f1aa8b525400dc9a98
    ReservedCode2: U1uF8KUIohlebouhJ4KDtfSana4dPf5iRQdJavOm3wiAg8n/ekj2eT0YtXH2Nof/NwKUW67hOBf0l9Y4XuBzm35U9DpLL/QRdATBtgw2tv+FUirusmowCUpDt1MzhMv+hbY++gQkmPnD5nxGK8WjPartA90Ok+cEfLob9L4ZT+opcv9wnrNzBVuRtHU=
---

# launch the rocket —— Studio 脚本导出

- 来源：Roblox Studio 实例 `Earth`（placeId 71412106142180 / universeId 10769859481，Edit 模式）
- 导出时间：2026-11-27 20:13（Asia/Shanghai）
- 导出方式：Roblox_Studio MCP（script_read 全文 + execute_luau 读取 Source），逐文件与 Studio 源字节比对全部一致
- 文件总数：21 个（服务端 11 / 客户端 10），合计 710,980 字节

## 命名约定

| 后缀 | 对应 Studio 类型 | 建议导入位置 |
| --- | --- | --- |
| `.lua` | ModuleScript | 同名 ModuleScript |
| `.server.lua` | Script | ServerScriptService |
| `.client.lua` | LocalScript | StarterPlayer > StarterPlayerScripts |

## ServerScriptService（11）

| 文件 | 类型 | 行数 | 字节 | 职责 |
| --- | --- | --- | --- | --- |
| launch_rocket_AutoTest.lua | ModuleScript | 361 | 14,004 | 公式对表 + 障碍几何统计（auto 直飞不躲，校验每局真实配置） |
| launch_rocket_Config.lua | ModuleScript | 578 | 45,733 | 数值总表：火箭推力/价格、燃料、阶段与障碍、生成参数、半径/相机缩放、重生与商店 |
| launch_rocket_Server_Ambient.lua | ModuleScript | 805 | 30,368 | 无玩家区域机器人自动发射（多机器人错峰、复用背景火箭） |
| launch_rocket_Server_Data.lua | ModuleScript | 640 | 31,871 | 数据与商店：玩家档案、DataStore 存档、金币/等级/经验、购买装备、RemoteEvent 总线 |
| launch_rocket_Server_Flight.lua | ModuleScript | 3211 | 173,364 | 飞行（服务端权威）：数值计算、平滑物理、障碍检测、推进循环、结算与归位 |
| launch_rocket_Server_Main.server.lua | Script | 61 | 3,722 | 服务端入口：按序 require Config → Server_Data → Server_Scene → Server_Flight → Ambient |
| launch_rocket_Server_Scene.lua | ModuleScript | 2520 | 125,972 | 场景与火箭：登机观感、火箭状态机、Pad 分配、机库/搬运/发射台、死亡复位 |
| launch_rocket_Server_Terrain.server.lua | Script | 27 | 1,456 | 开房时一次性生成障碍地形（调用 TerrainGen 并预构建障碍缓存） |
| launch_rocket_TerrainGen.lua | ModuleScript | 398 | 15,705 | 障碍地形生成器（薄壳、模板路径、FileMesh 固有尺寸表） |
| launch_rocket_TestRun.server.lua | Script | 209 | 7,007 | 测试模式：自建测试障碍、跳过世界地形 |
| launch_rocket_WorldPortal.lua | ModuleScript | 226 | 9,014 | 世界传送门 |

## StarterPlayer > StarterPlayerScripts（10）

| 文件 | 类型 | 行数 | 字节 | 职责 |
| --- | --- | --- | --- | --- |
| launch_rocket_Billboard_Follower.client.lua | LocalScript | 127 | 4,677 | 名牌跟随（BillboardGui 跟随逻辑） |
| launch_rocket_Client_AmbientFX.lua | ModuleScript | 439 | 15,492 | 机器人火箭特效 + 位置化引擎声 |
| launch_rocket_Client_Audio.lua | ModuleScript | 335 | 11,150 | 音效与音乐：BGM/点击/撞击/风声/引擎声/倒计时 |
| launch_rocket_Client_CameraShake.lua | ModuleScript | 186 | 8,630 | 镜头震动：起飞/撞击/邻近火箭起飞三种 |
| launch_rocket_Client_FX.lua | ModuleScript | 711 | 23,825 | 火箭特效统一驱动（玩家+机器人共用 Driver 工厂：引擎火焰/气流/台面烟） |
| launch_rocket_Client_Flight.lua | ModuleScript | 843 | 39,781 | 客户端飞行体验：相机跟随、视觉代理 dead reckoning、左右输入 |
| launch_rocket_Client_Main.client.lua | LocalScript | 46 | 2,849 | 客户端入口：按序 require UI → Skybox → Audio → FX → CameraShake → Flight |
| launch_rocket_Client_Skybox.lua | ModuleScript | 938 | 46,595 | 按高度 9 段切换天空盒（六面 SurfaceGui 薄板做渐变） |
| launch_rocket_Client_UI.lua | ModuleScript | 1778 | 91,073 | 客户端界面：常驻控件、飞行 HUD、蓄力起飞、商店/重生/AUTO、服务端广播处理 |
| launch_rocket_TestUI.client.lua | LocalScript | 196 | 8,692 | 测试用 UI |

## 装配顺序（取自入口脚本注释）

- 服务端 `launch_rocket_Server_Main.server.lua`：Config → Server_Data → Server_Scene → Server_Flight → Server_Ambient
- 客户端 `launch_rocket_Client_Main.client.lua`：Client_UI（导出 M 总线）→ Client_Skybox → Client_Audio → Client_FX → Client_CameraShake → Client_Flight
*（内容由AI生成，仅供参考）*
