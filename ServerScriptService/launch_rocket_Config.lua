-- ============================================================
-- launch the rocket  Config.lua  （ModuleScript）  [v3 多人大厅版]
-- 放置：ServerScriptService
-- 数据来源：飞书游戏数据表（EFPjsJJuOhyE6Vt8DVhca3WanWe：火箭和燃料 b5e8f9 / 阶段与障碍 cWicoo / 等级重生 6cPlGU / 障碍生成数值 FuWJOZ，2026-10-26 同步）
-- v3 改动点：移除 billboardHeight（火箭不带名牌）；
--           新增 flightEndDelay=1.0（速度≤0 持续该秒数后结算）；新增 worldBestHeight=400（世界最高纪录初值）
-- ============================================================

local Config = {}

-- 当前世界（demo 只做世界1）
Config.worldIndex = 1

-- ==================== 火箭 1-10 ====================
-- 推力：内部单位；价格：金币（型号1 初始免费）
Config.rocketThrust = {0.100, 0.190, 0.3063, 0.400, 0.4712, 0.520, 0.6134, 0.800, 0.9084, 1.7610}
Config.rocketPrice  = {0,     200,   1200,   4000,  10000,  15000,  17000,  38000,  47000,  90000}
-- 2026-11-12 世界1 单线 10 档：STS1-5 = 1-5，SLS1-5 = 6-10；第 6 档换模型
Config.rocketModelByThrust = {1, 1, 1, 1, 1, 2, 2, 2, 2, 2}
-- 2026-11-29 老火箭（STS）额外分支：STS6 = 0.55（略高于 SLS1 的 0.52）、STS7 = 0.66（略高于 SLS2 的 0.613）。
-- 老火箭升到第 7 档就封顶；新火箭（SLS）还能升到 SLS5（1.761），几级之后反超。价格与 SLS1/SLS2 一致（玩家付差不多钱选路线）。
Config.rocketExtraThrust = { [14] = 0.55, [15] = 0.66 }
Config.rocketExtraPrice  = { [14] = 15000, [15] = 17000 }
Config.rocketModelByThrust[14] = 1
Config.rocketModelByThrust[15] = 1
-- 每型号的推力档顺序：型号1（STS）1-5 + 14/15；型号2（SLS）6-10
Config.typeTiers = {
	[1] = { 1, 2, 3, 4, 5, 14, 15 },
	[2] = { 6, 7, 8, 9, 10 },
}
-- 火箭种类（模型）价格/名称：靠近其他玩家的机库火箭时购买用；1 号默认拥有
Config.rocketTypePrice = { [1]=0, [2]=15000, [3]=8000, [4]=25000 }  -- 2026-11-30：SLS 型号价 = 与 SLS1 升级同档（15000），不再用旧的 2500
Config.rocketTypeName  = { [1]="STS", [2]="SLS", [3]="Starship", [4]="Saturn" }
-- 每模型飞行曲线（launchStats 读取；键 = 模型号）
Config.modelCurves = {
	[1] = { a = 2.5, d = 0.80, pa = 0.40, pd = 0.25, c = 1.10 },  -- STS
	[2] = { a = 2.4, d = 0.75, pa = 0.42, pd = 0.22, c = 1.12 },  -- SLS
}
-- 世界2+ 预留（demo 不启用）
Config.rocketThrust11_13 = {2.78, 3.33, 4.0}
Config.rocketPrice11_13  = {71200,  120100, 235300}

-- ==================== 燃料 1-7 ====================
-- 时间：基准秒；价格：金币（型号1 初始免费）
Config.fuelTime = {6,   8,   9,   10,   11,   11.8, 12.6}
Config.fuelPrice = {0,   600,   7000,  19000, 42000, 52000, 150000}
-- 世界2+ 预留：游戏数据表 8/9/10 行未填燃烧时间/燃料价格，以下为旧预留值，待用户补齐后复核
Config.fuelTime8_10 = {12.6, 12.6, 12.6}
Config.fuelPrice8_10 = {0, 160500, 260000}

-- v7.8：每秒燃料消耗率（kg/s）——信息牌"累计燃料消耗（吨）"换算用：
--   累计吨数 = 累计飞行秒数 × 本值 / 1000。只作统计展示，不影响飞行物理。
Config.fuelBurnRateKgPerSec = 20000   -- 表现消耗率：20 吨/秒（表现燃油吨 = 燃料秒 × 20，1-7 档 = 60/120/126/132/138/144/150 t）

-- ==================== 等级 1-18 ====================
-- 倍率 / 累计经验上限（游戏数据表 6cPlGU 1-14 级 + 旧世界数据表补齐 15-18 级，预留世界2+）
-- 世界1：L1–L10，倍率 1.06^(L-1) 隐藏；累计经验阈值按设计表（2026-11-12）
Config.levelMult = {
	1, 1.06, 1.1236, 1.1910, 1.2625, 1.3382, 1.4185, 1.5036, 1.5938, 1.6895,
}
Config.levelExp = {
	0, 2.9626, 88.0875, 185.1336, 504.4434, 1021.5269, 1817.2401, 2662.7453, 3712.6766, 5770.1602,
}
Config.maxLevel = 10

-- ==================== 五阶段（世界1） ====================
-- rounds:阶段内局数  height:阶段末设计高度km（游戏数据表目标高度）
-- rocket: 到达该阶段末需拥有的火箭型号（游戏数据表"到此时型号"）
Config.stages = {
	{ name = "对流层",   rounds = 4,  height = 20,   rocket = 3,  region = "Troposphere" },
	{ name = "平流层",   rounds = 7,  height = 48,   rocket = 5,  region = "Stratosphere" },
	{ name = "卡门线",   rounds = 12, height = 110,  rocket = 7,  region = "Karman" },
	{ name = "大气层",   rounds = 16, height = 220,  rocket = 9,  region = "Atmosphere" },
	{ name = "到空间站", rounds = 18, height = 400,  rocket = 10, region = "Station" },
}

-- ==================== 飞行公式系数 ====================
-- 2026-11-29：加速/减速指数、时间系数、高速段占比全部按模型走（Config.modelCurves），
-- 不再保留全局一套，避免两套参数混淆。
Config.hudBridgeTime   = 0.3    -- v6.45：HUD 加速度衔接桥接时长（s）——加速段末→减速段初理论导数不连续，
--   切点后该时长内从加速末值平滑过渡到减速理论值，消除 +1000→-400 硬跳（仅显示层）
Config.launchCoeffMin  = 0.8    -- 蓄力下限
-- v6.30：修改稿"满5秒提供1.5倍率"——蓄力上限改为 1.5（broost 长按蓄力满 5 秒达满；服务端 clamp 上限同步放宽）
Config.launchCoeffMax  = 1.2    -- 蓄力上限（长按蓄力满 5 秒提供 1.5 倍率）

-- ==================== B方案：对称分段减速（速度域四段） ====================
-- 参数与《对称减速演示.html》同源；a/d/pa/pd/c 均取 Config.modelCurves[模型]。
--   GATE = 分界速度（studs/s；÷scaleStudsPerKm=km/s）；pa/pd = 加速/减速段中 v≥GATE 的时间占比。
Config.gateSpeed      = 400  -- GATE 分界速度（studs/s；÷scaleStudsPerKm=km/s）

-- ==================== 飞行动态半径（v39：外圈倍率可调，内半径保持发射台到圆心距离） ====================
-- Server_Flight 动态半径（超速扩圈/回落收圈）参数全部由本块驱动，脚本内不再定义固定半径常量：
--   farMult  外圈半径 = 起飞半径（发射台到圆心距离）× 该倍；以后调整外圈只改这里
--   leadV    减速段提前收圈速度提前量（km/s）：v 回落到 GATE+lead 即开始收，到 GATE 时已收完
--   transK   扩圈转移速率系数（半径斜率：每爬升 1 stud 半径移动 transK studs）；扩圈速度跟垂直速度
--            挂钩、不固定时长——爬升快则扩得快，到 farR 自动归零回正；收圈不走此系数（速度映射必达）
--   transMaxV 过渡期径向纠偏速度上限（studs/s；稳态纠偏仍用脚本内 RADIAL_MAX=60）
Config.radius = {
	farMult   = 3,     -- 外圈半径倍率（v34 同值 3：内围 × 3；以后要调外圈改这里）
	leadV     = 1.0,   -- 减速段提前收圈速度提前量（km/s，v35 同值）
	transK    = 0.3,   -- 保留兼容（v43 起外扩改按 transSeconds 定长转移，不再用这个系数）
	transSeconds = 2.5, -- v43：外扩转移时长（秒）——固定时长 + 梯形速度曲线，倾角全程可见（见 Flight 的 trapEase）
	expandSpeedStuds = 400,  -- 2026-11-29：半径外扩阈值（studs/s，200=4km/s；与 gateSpeed 400 解耦，恢复中低档扩圈）
	transMaxV = 240,   -- 过渡期径向纠偏速度上限（studs/s，原 200 略保守）
}

-- ==================== v46：障碍类型表（数据驱动，加新类型只改这里 + Flight 的 OBSTACLE_KINDS） ====================
-- 生成名格式为 Gen_<模板名>_<序号>，Flight 精确取模板名查这张表；查不到再按名字前缀兜底
-- （兼容手放的 Soft_/Hard_/Field_/Cloud_ 障碍）。以后加新障碍：模板名写进来 + 给个类型即可。
Config.obstacleTypes = {
	Cloud        = "hard",   -- 2026-11-12 定案：云也减速（hard），省事
	Fueltank     = "fuel",   -- 燃料罐：加燃料时间
	Meteorite    = "hard",
	Plane        = "hard",
	AirPlane     = "hard",
	Helicopter   = "hard",
	Satellite    = "hard",
	Ballons      = "hard",
	["Hot Air Baloon"] = "hard",
	["Hot Air Balloon"] = "hard",
}

-- 类型参数：cooldown 命中冷却（秒）；turbulence 软碰撞气流颠簸参数（amp 弧度 / dur 秒 / freq Hz）
Config.obstacleKinds = {
	hard  = { cooldown = 0.3 },   -- 硬障碍：正常扣速
	soft  = { cooldown = 0.3, turbulence = { dur = 2, freq = 10, ampDeg = 10 } },
	-- ↑ v52：气流颠簸参数**停用**（服务端不再驱动本体摆动），撞云反馈由客户端 CameraShake 镜头抖动承接（横向为主）
	fuel  = { cooldown = 0.3 },
	field = {},
}

-- ==================== v55：客户端镜头震动参数（CameraShake 数据源） ====================
-- 撞云颠簸/撞击/起飞/基线全部收敛到 Config，经 flying_start 广播下发客户端；
-- 客户端 CameraShake 的 CFG 仅作兜底默认值，实际以广播为准，调参只改这里。
Config.cameraShake = {
	maxOffset = 2.6,        -- 最大位移（studs，trauma=1 时）
	maxRoll = 1.4,          -- 最大滚转（度）
	decay = 0.55,           -- trauma 每秒衰减
	launchTrauma = 0.72,    -- 自己起飞瞬间的基础震动强度（再乘火箭缩放倍率 1.0~1.35）
	hitTrauma = 0,       -- 撞击强度
	turbTrauma = 0,      -- 撞云强度
	flightBaseline = 0.16,  -- 飞行中的持续微震（不会完全静下来）
	turbulence = {          -- 撞云颠簸专项（用户要求：撞击不能改变相机位置，横向平移全部置 0）
		pushInit = 0,        -- 撞云横向平移初始强度（0 = 关）
		pushMax  = 0,        -- 连撞叠加上限（0 = 关）
		pushDur  = 1.0,      -- 颠簸持续时长（秒），连撞刷新倒计时
		rollOff  = true,     -- 颠簸期间关闭镜头滚转
	},
}

-- ==================== 发射倒计时与蓄力节奏（玩家可调） ====================
-- 经服务端 init 广播下发客户端（参照 launchCoeff* 的下发方式），默认值保持原行为：
-- 倒计时 5→1 秒、长按蓄力每 0.05s 涨 1%、100 tick 蓄满 5 秒
Config.launchCountdownSeconds = 5    -- 发射倒计时秒数（点火倒计时 5→1，同时决定蓄满时长；与倒计时音效 5 个数字对齐）
Config.launchChargeTicks = 20       -- 蓄力点击次数/tick 数（每次涨幅 = 1/tick，tick 间隔 = 倒计时/tick，5s/100=0.05s）

-- ==================== 障碍（世界1·手动放置） ====================
-- 碰撞减速系数（飞书"阶段与障碍表" cWicoo，studs/s 绝对扣速；旧值 0.26/0.46/0.85/1.28/1.67 已作废）：
-- 障碍减速（游戏数据 cWicoo）：数值为 studs/s 绝对扣速（10/25/35/65/115 逐阶段递增）。Core 内部
-- 速度 f.v 单位 studs/s（vMax=推力×燃料时间，可达 500+ studs/s），命中时 reduction =
-- obstacleHardReduction[stage] × random(0.8~1.2)，另按当前速度分级限幅（v<2 扣 ≤15%、
-- v<5 扣 ≤25%、否则 ≤40%），防止加速段早期 f.v 很小被一口归零、误触撞零冻结/悬停结算。
-- v3.8：云朵/碎片等"Soft_"类障碍与 Hard_ 统一按阶段取 obstacleHardReduction，不再使用固定 cloudHitSlow
-- vSep：火箭每模块可承受的撞击次数（所有阶段共用同一数值，达到后该级分离脱落；Stage4 永不分离）
Config.stageMaxHits = 5
-- 2026-11-12：按模型分血量，撞击耗尽才掉级（不再按燃料节点自动分离）
Config.stageMaxHitsByModel = {
	[1] = { 3, 3 },        -- STS：2 级可撞（最后一级不分离）—— 2026-11-29 由 2/2 提到 3/3
	[2] = { 4, 3, 2 },     -- SLS：3 级可撞 —— 由 3/2/1 提到 4/3/2
}
-- vFueltank：燃料罐障碍（Fueltank）命中后给火箭增加燃料时间（秒），数值与对应障碍阶段扣速值一致（与 obstacleHardReduction 同表）
Config.fueltankFuelBonus = {1, 1, 1, 1, 1}
-- 2026-11-13：罐 = 燃料时间的 12% 且最低 1s，补到 400 studs/s（8 km/s），高于目标只加时间
Config.fueltankFuelBonusPct = 0.12
-- 2026-11-30 分级燃料（折中）：分离后新的一级有自己的一段燃料预算；罐子效果按级衰减
Config.fueltankFuelBonusPctByStage = { 0.12, 0.08, 0.05 }
Config.fuelStages = {
	sharesByModel = { [1] = { 0.6, 0.4 }, [2] = { 0.5, 0.3, 0.2 } },
	separateBonus = 1.5,   -- 分离后新级额外燃料时间（秒）
}
Config.fueltankFuelBonusMin = 1.0   -- 每罐至少 1 秒
Config.fueltankRefillSpeedKmS = 8    -- 补到 400 studs/s（默认 50 studs/km = 8 km/s）
-- 2026-11-29：燃料罐规则恢复为原来的（每罐 12%/最少1s、8秒重生、无每局总上限）；只保留“位置前移”。
Config.fueltankRespawnTime = 8    -- vFueltank4：燃料罐命中后隐藏重生秒数（重生后重新参与碰撞检测）
Config.obstacleHardReduction = {10, 15, 20, 25, 30}         -- 旧绝对扣速，保留作兼容；新代码走下方百分比
-- 2026-11-13 最终撞击模型：当前速度 × 15% × 剩余级数系数（STS 0.60/0.80/1.00；SLS 0.40/0.60/0.80/1.00），夹 3%–15%
Config.obstacleSlowPct = 0.12   -- 2026-11-29：15% → 12%（实测撞击次数超表 2 倍，降低单次减速）
Config.obstacleSlowCutByRemaining = { [4] = 0.40, [3] = 0.25, [2] = 0.10, [1] = 0.0 }  -- 旧表，仅兼容
-- 2026-11-13 最终减伤：按模型分系数（与 HTML 一致）
-- STS 剩余 3/2/1 级：0.60/0.80/1.00；SLS 剩余 4/3/2/1 级：0.40/0.60/0.80/1.00
Config.obstacleSlowFactorByModel = {
	[1] = { [3] = 0.50, [2] = 0.70, [1] = 0.85 },
	[2] = { [4] = 0.35, [3] = 0.50, [2] = 0.70, [1] = 0.85 },
}
Config.obstacleSlowClamp = { min = 0.03, max = 0.15 }
-- 2026-11-13：补速目标 400 studs/s = 8 km/s（Config.fueltankRefillSpeedKmS = 8）
Config.obstacleSoftReduction = {0.052, 0.092, 0.17, 0.256, 0.334}      -- 软（保留备用）
-- v3.8 弃用：云朵硬减速已改按阶段走 obstacleHardReduction[stageIdx]（越高阶段减速越多）
Config.cloudHitSlow = 0.5
-- 说明：已移除 obstacleStartPercent（60%~100% 段判定，现全高度段均可命中）
-- 说明：已移除 obstacleChance / obstacleSoftRatio / obstacleCooldown 随机碰撞参数
-- 障碍来源：手动放置（见 Core：Soft_ / Hard_ / Field_N 命名规则）或 terrainGen 运行时生成（见下）

-- ==================== 2026-11-26 世界1 障碍带（速度反推；见 障碍分配方案 sheet） ====================
-- 内圈 2–5/km：2–10km 4.0，10km 后平滑压到 2.0 下限；特色云层/大气层内外半径；外圈 1.0–1.5/km；weight 即数量。
-- ==================== 2026-11-26 世界1 障碍带（上限 4；见 障碍分配方案 sheet） ====================
-- 内圈 2–4/km：2–10km 4.0–3.8，10–16 3.5–3.2，16km 起 3.0，220–270 回升 3.2–3.5；特色云层/大气层内外半径；外圈 1.0–1.5/km；weight 即数量。
Config.terrainGen = {
	tryTimes = 60,
	fillRate = 0.45,
	useCount = true,   -- weight 即数量
	bands = {
	{ yMin = 2, yMax = 5, template = "Obstacles.Cloud", weight = 7, kMin = 0.8, kMax = 1.5, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 2, yMax = 5, template = "Obstacles.Ballons", weight = 5, kMin = 0.8, kMax = 1.5, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 5, yMax = 8, template = "Obstacles.Cloud", weight = 7, kMin = 0.8, kMax = 1.5, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 5, yMax = 8, template = "Obstacles.Ballons", weight = 5, kMin = 0.8, kMax = 1.5, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 8, yMax = 10, template = "Obstacles.Cloud", weight = 3, kMin = 0.8, kMax = 1.5, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 8, yMax = 10, template = "Obstacles.Ballons", weight = 2, kMin = 0.8, kMax = 1.5, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 10, yMax = 13, template = "Obstacles.Cloud", weight = 4, kMin = 0.8, kMax = 1.5, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 10, yMax = 13, template = "Obstacles.Ballons", weight = 2, kMin = 0.8, kMax = 1.5, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 13, yMax = 16, template = "Obstacles.Cloud", weight = 3, kMin = 0.8, kMax = 1.5, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 13, yMax = 16, template = "Obstacles.Ballons", weight = 2, kMin = 0.8, kMax = 1.5, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 16, yMax = 20, template = "Obstacles.Cloud", weight = 4, kMin = 0.8, kMax = 1.5, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 16, yMax = 20, template = "Obstacles.Ballons", weight = 3, kMin = 0.8, kMax = 1.5, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 20, yMax = 22, template = "Obstacles.Cloud", weight = 2, kMin = 1, kMax = 1.5, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 20, yMax = 22, template = "Obstacles.Plane", weight = 2, kMin = 1, kMax = 1.5, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 22, yMax = 26, template = "Obstacles.Cloud", weight = 5, kMin = 1, kMax = 1.5, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 22, yMax = 26, template = "Obstacles.Plane", weight = 5, kMin = 1, kMax = 1.5, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 26, yMax = 30, template = "Obstacles.Cloud", weight = 5, kMin = 1, kMax = 1.5, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 26, yMax = 30, template = "Obstacles.Plane", weight = 5, kMin = 1, kMax = 1.5, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 30, yMax = 36, template = "Obstacles.Cloud", weight = 8, kMin = 1, kMax = 1.5, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 30, yMax = 36, template = "Obstacles.Plane", weight = 8, kMin = 1, kMax = 1.5, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 36, yMax = 42, template = "Obstacles.Cloud", weight = 8, kMin = 1, kMax = 1.5, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 36, yMax = 42, template = "Obstacles.Plane", weight = 8, kMin = 1, kMax = 1.5, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 42, yMax = 48, template = "Obstacles.Cloud", weight = 8, kMin = 1, kMax = 1.5, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 42, yMax = 48, template = "Obstacles.Plane", weight = 8, kMin = 1, kMax = 1.5, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 48, yMax = 52, template = "Obstacles.Cloud", weight = 7, kMin = 1.2, kMax = 2, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 48, yMax = 52, template = "Obstacles.Plane", weight = 5, kMin = 1, kMax = 1.5, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 52, yMax = 58, template = "Obstacles.Cloud", weight = 10, kMin = 1.2, kMax = 2, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 52, yMax = 58, template = "Obstacles.Plane", weight = 8, kMin = 1, kMax = 1.5, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 58, yMax = 66, template = "Obstacles.Cloud", weight = 14, kMin = 1.2, kMax = 2, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 58, yMax = 66, template = "Obstacles.Plane", weight = 10, kMin = 1, kMax = 1.5, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 66, yMax = 76, template = "Obstacles.Cloud", weight = 17, kMin = 1.2, kMax = 2, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 66, yMax = 76, template = "Obstacles.Plane", weight = 13, kMin = 1, kMax = 1.5, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 76, yMax = 86, template = "Obstacles.Cloud", weight = 17, kMin = 1.2, kMax = 2, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 76, yMax = 86, template = "Obstacles.Plane", weight = 13, kMin = 1, kMax = 1.5, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 86, yMax = 96, template = "Obstacles.Cloud", weight = 17, kMin = 1.2, kMax = 2, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 86, yMax = 96, template = "Obstacles.Plane", weight = 13, kMin = 1, kMax = 1.5, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 96, yMax = 104, template = "Obstacles.Cloud", weight = 14, kMin = 1.2, kMax = 2, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 96, yMax = 104, template = "Obstacles.Plane", weight = 10, kMin = 1, kMax = 1.5, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 104, yMax = 110, template = "Obstacles.Cloud", weight = 10, kMin = 1.2, kMax = 2, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 104, yMax = 110, template = "Obstacles.Plane", weight = 8, kMin = 1, kMax = 1.5, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 110, yMax = 116, template = "Obstacles.Meteorite", weight = 6, kMin = 1.2, kMax = 1.8, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 110, yMax = 116, template = "Obstacles.Cloud", weight = 12, kMin = 1.5, kMax = 2.5, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 116, yMax = 126, template = "Obstacles.Meteorite", weight = 11, kMin = 1.2, kMax = 1.8, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 116, yMax = 126, template = "Obstacles.Cloud", weight = 19, kMin = 1.5, kMax = 2.5, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 126, yMax = 138, template = "Obstacles.Meteorite", weight = 13, kMin = 1.2, kMax = 1.8, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 126, yMax = 138, template = "Obstacles.Cloud", weight = 23, kMin = 1.5, kMax = 2.5, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 138, yMax = 150, template = "Obstacles.Meteorite", weight = 13, kMin = 1.2, kMax = 1.8, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 138, yMax = 150, template = "Obstacles.Cloud", weight = 23, kMin = 1.5, kMax = 2.5, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 150, yMax = 164, template = "Obstacles.Meteorite", weight = 15, kMin = 1.2, kMax = 1.8, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 150, yMax = 164, template = "Obstacles.Cloud", weight = 27, kMin = 1.5, kMax = 2.5, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 164, yMax = 180, template = "Obstacles.Meteorite", weight = 17, kMin = 1.2, kMax = 1.8, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 164, yMax = 180, template = "Obstacles.Cloud", weight = 31, kMin = 1.5, kMax = 2.5, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 180, yMax = 196, template = "Obstacles.Meteorite", weight = 17, kMin = 1.2, kMax = 1.8, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 180, yMax = 196, template = "Obstacles.Cloud", weight = 31, kMin = 1.5, kMax = 2.5, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 196, yMax = 210, template = "Obstacles.Meteorite", weight = 15, kMin = 1.2, kMax = 1.8, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 196, yMax = 210, template = "Obstacles.Cloud", weight = 27, kMin = 1.5, kMax = 2.5, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 210, yMax = 220, template = "Obstacles.Meteorite", weight = 11, kMin = 1.2, kMax = 1.8, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 210, yMax = 220, template = "Obstacles.Cloud", weight = 19, kMin = 1.5, kMax = 2.5, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 220, yMax = 228, template = "Obstacles.Satellite", weight = 15, kMin = 1.2, kMax = 2, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 220, yMax = 228, template = "Obstacles.Meteorite", weight = 9, kMin = 1, kMax = 1.5, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 228, yMax = 240, template = "Obstacles.Satellite", weight = 23, kMin = 1.2, kMax = 2, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 228, yMax = 240, template = "Obstacles.Meteorite", weight = 15, kMin = 1, kMax = 1.5, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 240, yMax = 255, template = "Obstacles.Satellite", weight = 31, kMin = 1.2, kMax = 2, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 240, yMax = 255, template = "Obstacles.Meteorite", weight = 20, kMin = 1, kMax = 1.5, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 255, yMax = 270, template = "Obstacles.Satellite", weight = 32, kMin = 1.2, kMax = 2, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 255, yMax = 270, template = "Obstacles.Meteorite", weight = 21, kMin = 1, kMax = 1.5, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 270, yMax = 280, template = "Obstacles.Satellite", weight = 19, kMin = 1.2, kMax = 2, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 270, yMax = 280, template = "Obstacles.Meteorite", weight = 13, kMin = 1, kMax = 1.5, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 280, yMax = 320, template = "Obstacles.Satellite", weight = 72, kMin = 1.2, kMax = 2, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 280, yMax = 320, template = "Obstacles.Meteorite", weight = 48, kMin = 1, kMax = 1.5, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 320, yMax = 400, template = "Obstacles.Satellite", weight = 144, kMin = 1.2, kMax = 2, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 320, yMax = 400, template = "Obstacles.Meteorite", weight = 96, kMin = 1, kMax = 1.5, gap = 10, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 19.8, yMax = 20.2, template = "Obstacles.Cloud", weight = 24, kMin = 1.5, kMax = 2.5, gap = 3, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 19.8, yMax = 20.2, template = "Obstacles.Cloud", weight = 12, kMin = 3, kMax = 5, gap = 10, rMin = 150, rMax = 220, hb = -3 },
	{ yMin = 47.8, yMax = 48.2, template = "Obstacles.Cloud", weight = 32, kMin = 1.5, kMax = 2.5, gap = 3, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 109.8, yMax = 110.2, template = "Obstacles.Cloud", weight = 60, kMin = 1.5, kMax = 2.5, gap = 3, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 109.8, yMax = 110.2, template = "Obstacles.Cloud", weight = 30, kMin = 3, kMax = 5, gap = 10, rMin = 150, rMax = 220, hb = -3 },
	{ yMin = 219.8, yMax = 220.2, template = "Obstacles.Cloud", weight = 70, kMin = 1.5, kMax = 2.5, gap = 3, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 399.8, yMax = 400.2, template = "Obstacles.Cloud", weight = 80, kMin = 1.5, kMax = 2.5, gap = 3, rMin = 50, rMax = 52, hb = -3 },
	{ yMin = 20, yMax = 110, template = "Obstacles.Cloud", weight = 90, kMin = 2, kMax = 4, gap = 80, rMin = 150, rMax = 220, hb = -3 },
	{ yMin = 110, yMax = 220, template = "Obstacles.Meteorite", weight = 66, kMin = 2, kMax = 4, gap = 80, rMin = 150, rMax = 220, hb = -3 },
	{ yMin = 110, yMax = 220, template = "Obstacles.Cloud", weight = 66, kMin = 2, kMax = 4, gap = 80, rMin = 150, rMax = 220, hb = -3 },
	{ yMin = 220, yMax = 400, template = "Obstacles.Satellite", weight = 150, kMin = 2, kMax = 4, gap = 80, rMin = 150, rMax = 220, hb = -3 },
	{ yMin = 220, yMax = 400, template = "Obstacles.Meteorite", weight = 120, kMin = 2, kMax = 4, gap = 80, rMin = 150, rMax = 220, hb = -3 },
	{ yMin = 1.5, yMax = 6, template = "Obstacles.Fueltank", weight = 1, kMin = 0.9, kMax = 1.4, gap = 60, rMin = 50, rMax = 52, hb = 1 },
	{ yMin = 6, yMax = 12, template = "Obstacles.Fueltank", weight = 2, kMin = 0.9, kMax = 1.4, gap = 60, rMin = 50, rMax = 52, hb = 1 },
	{ yMin = 12, yMax = 20, template = "Obstacles.Fueltank", weight = 1, kMin = 0.9, kMax = 1.4, gap = 60, rMin = 50, rMax = 52, hb = 1 },
	{ yMin = 20, yMax = 48, template = "Obstacles.Fueltank", weight = 1, kMin = 0.9, kMax = 1.4, gap = 60, rMin = 50, rMax = 52, hb = 1 },
	{ yMin = 48, yMax = 110, template = "Obstacles.Fueltank", weight = 2, kMin = 0.9, kMax = 1.4, gap = 60, rMin = 50, rMax = 52, hb = 1 },
	{ yMin = 110, yMax = 220, template = "Obstacles.Fueltank", weight = 3, kMin = 0.9, kMax = 1.4, gap = 60, rMin = 50, rMax = 52, hb = 1 },
	{ yMin = 220, yMax = 400, template = "Obstacles.Fueltank", weight = 4, kMin = 0.9, kMax = 1.4, gap = 60, rMin = 50, rMax = 52, hb = 1 },
	{ yMin = 320, yMax = 400, template = "Obstacles.Fueltank", weight = 1, kMin = 0.9, kMax = 1.4, gap = 60, rMin = 50, rMax = 52, hb = 1 },
	},
}
-- 2026-11-30：后期（110km 以上）实测太密/体型太大躲不开 → 权重×0.75、尺寸封顶 1.8；
-- 同时补后期燃料罐：48–110 +1、110–220 +1、220–400 +2。
-- （注意：tools/_terrain_block.lua 与 Excel 障碍生成表还没同步，之后再补）
do
	for _, b in ipairs(Config.terrainGen.bands) do
		local isTank = (b.template == "Obstacles.Fueltank")
		local y0 = b.yMin or 0
		if isTank then
			if y0 >= 220 then
				b.weight = b.weight + 2
			elseif y0 >= 110 then
				b.weight = b.weight + 1
			elseif y0 >= 48 then
				b.weight = b.weight + 1
			end
		elseif y0 >= 220 then
			b.weight = math.max(1, math.floor(b.weight * 0.2 + 0.5))
			if (b.kMax or 1) > 1.5 then b.kMax = 1.5 end
		elseif y0 >= 110 then
			b.weight = math.max(1, math.floor(b.weight * 0.55 + 0.5))
			if (b.kMax or 1) > 1.8 then b.kMax = 1.8 end
		elseif y0 >= 48 then
			b.weight = math.max(1, math.floor(b.weight * 0.55 + 0.5))
			if (b.kMax or 1) > 1.8 then b.kMax = 1.8 end
		elseif (b.rMin or 0) >= 150 then
			-- 20–110 的外圈（扩张后走的大半径）也偏密，一并减量并收尺寸
			b.weight = math.max(1, math.floor(b.weight * 0.5 + 0.5))
			if (b.kMax or 1) > 2.5 then b.kMax = 2.5 end
		end
	end
end
-- 2026-11-30（修正）：云层保持原样，只把各阶段的非云障碍换主题：
-- 平流层 Plane→直升机（20–48）、卡门线 Plane→热气球（48–110）、大气层 Meteorite→飞机（110–220）；
-- 220–400 保持陨石+卫星。
do
	for _, b in ipairs(Config.terrainGen.bands) do
		local y0 = b.yMin or 0
		if b.template == "Obstacles.Plane" then
			if y0 >= 48 then
				b.template = "Obstacles.Hot Air Baloon"
			elseif y0 >= 20 then
				b.template = "Obstacles.Helicopter"
			end
		elseif b.template == "Obstacles.Meteorite" and y0 >= 110 and y0 < 220 then
			b.template = "Obstacles.Plane"
		end
	end
end

-- ==================== 结算系数 ====================
-- settleParams 策划未填，先占位（金币=显示距离×系数，经验=显示距离×系数）
-- 结算说明"目前都设定成与高度相同"→ 金币=高度×1、经验=高度×1
Config.coinPerDistance = 100   -- 2026-11-29：金币改为 1km = 100 元（原 1:1）；火箭/燃料升级价已同步 ×100
Config.expPerDistance  = 1.0
-- 2026-11-12：撞击补偿 = 本局累计损失高度的 25%（金币 = 净高度 + 补偿）
Config.obstacleCompensationPct = 0.5
Config.antiCheatError  = 0.01   -- 防作弊：实际距离 ≤ 理论最大 × (1+误差)
Config.flightEndDelay  = 1.5    -- v6.43：结束判定 = 速度≤0 持续该秒数后结算
Config.endFallSeconds  = 1.8    -- 2026-11-29：结算后让火箭自由坠落该秒数，然后再收尾/传送
Config.worldBestHeight = 400    -- v3：世界1最高高度（MaxHeightLabel"世界最高纪录"初值，仅被突破时更新）

-- ==================== 世界映射系数（显示层） ====================
-- 推力×kF→牛；速度×kS→km/h；燃料时间×kT→吨；×kH→小时（现实1秒=显示3分钟）
-- kMin=3: 游戏数据表"燃料时间映射系数"（燃烧时间×3→分钟），与 kH=0.05 小时等价
Config.worldMap = {
	[1] = { kF = 1e5, kS = 300, kT = 20, kH = 0.05, kMin = 3 },
}
Config.maxHeightKm = 400       -- 高度进度条分母，同时也是「到达即传送到下一世界」的高度上限（按世界配置）

-- ==================== 场景 ====================
Config.scaleStudsPerKm = 50     -- 3D 缩放：1km = 本值 studs；所有 studs↔m/km 换算一律由此派生，勿写死倍数
Config.criticalFallSpeed = 80     -- v7.0：结束飞行临界下落速度（stud/s）——有燃料期间下落速度超过即结算
Config.glideDrag         = 0.02   -- v7.0：滑行档速度惯性衰减比例（每秒 1-0.02×dt）
Config.rocketSeatOffset = Vector3.new(0, 6, 0)   -- 玩家坐火箭上方偏移

-- ==================== 相机缩放范围（玩家可控） ====================
-- normalMin/normalMax：正常状态（大厅自由视角）滚轮缩放的最近/最远距离
-- rocketMin/rocketMax：登机/飞行跟随火箭时滚轮缩放的最近/最远距离
-- 注意：rocketMin 脚本会强制兜底 ≥ 火箭包围盒外接球半径+8 且 ≥ 外接球×1.5（v28.3 起，
--       原 ×1.15 对细长/带装饰火箭拉近仍穿壳），想防穿模就把 rocketMin 设大一点（如 15~30），
--       小于兜底值时按兜底值执行；兜底值本身请勿调小（改小会重新穿模）
Config.cameraZoom = {
	normalMin = 0.5,   -- 正常状态最小缩放（0.5 = 官方默认最近距离）
	normalMax = 300,   -- 正常状态最大缩放
	rocketMin = 8,     -- 登机/飞行跟随火箭时最小缩放（兜底 ≥ 外接球×1.15）
	rocketMax = 300,   -- 登机/飞行跟随火箭时最大缩放
}

-- ==================== 重生（游戏数据 6cPlGU 临时数值） ====================
-- requireLevel[i]：达成第 i 次重生所需达到的等级（1-based；重生到下一阶段前需满足）
-- expMult / coinMult：重生 i 次后的经验/收益倍率（索引 = i+1；重生 0 次 = 1 倍）
-- maxRebirths：最大重生次数（表内 4 个阶段：15/30/60/100 级）
Config.rebirth = {
	requireLevel = { 10, 18 },
	expMult  = { 1, 2, 3 },
	coinMult = { 1, 2, 3 },
	maxRebirths = 2,
}

-- ==================== LaunchSite 新场景（8 Pad 环绕） ====================
-- 场景结构（用户已搭好，脚本按此读取，勿假设其它层级）：
--   workspace.LaunchSite/Pad_1~Pad_8 (Model, 45° 间隔环绕)，每单元含：
--     LaunchPad(60×5×60) 发射台、Road(84×5×40) 道路、Stock_1~4(32×5×32) 库位、
--     Respawn_1~8(透明 2×2×2，仅取坐标)；Bridge/Slope 忽略
-- 流程：最多 8 人按序分配空闲 Pad（出生 = 该 Pad 重生点）→ 无玩家 Pad 按 worldRocketIds
-- 摆满背景火箭（纯背景，不可交互）→ 有玩家 Pad 按实际拥有火箭摆机库（有几个摆几个，上限 4；
-- 默认拥有列表 = worldRocketIds，有存档按存档数量/型号摆）→ 机库交互触发 5 秒浮空搬运
-- （库位垂直抬升到角色身高 → 沿道路水平平移 → 发射台垂直降）→ 发射台交互走现有飞行 →
-- 结束火箭回发射台、玩家回重生点
Config.launchSite = {
	enabled = true,             -- 场景存在时启用（脚本自动检测 workspace.LaunchSite）
	folderName = "LaunchSite",  -- 场景根 Folder
	padName = "Pad_",           -- Pad 前缀（Pad_1~8）
	launchPadName = "LaunchPad",-- 发射台部件名
	roadName = "Road",          -- 道路部件名
	stockName = "Stock_",       -- 库位前缀（Stock_1~4）
	respawnName = "Respawn_",   -- 重生点前缀（Respawn_N，N=Pad 序号）
	maxPads = 8,                -- 最多玩家/Pad
	slotsPerPad = 4,            -- 每 Pad 库位数（玩家机库按实际拥有数量摆，上限该值；背景 Pad 摆满该值）
	worldRocketIds = { 1 },     -- v5 机库火箭型号列表（配置驱动）：
	-- 1) 初始默认拥有列表来源：第一世界新玩家/无存档兜底默认拥有本列表型号（当前仅型号 1）；
	-- 2) 背景 Pad 装饰填充：无玩家 Pad 按本列表循环摆满 slotsPerPad（当前全部为火箭 1）。
	-- 玩家机库摆实际拥有的火箭（有几个摆几个，上限 slotsPerPad），型号 = ownedRockets 真实型号，
	-- 不受本列表填满/限定；未来世界接入购买后改 ownedRockets 与/或本列表即可，无需改填充代码。
	moveDuration = 5,           -- 机库→发射台搬运总时长（秒）
	moveLiftHeight = 6,    -- v68（用户拍板）：抬升高度 = 一个角色身高（~6 studs），不要按最高火箭抬
	moveRaiseTime = 1,          -- 库位垂直抬升段时间（抬升高度 = moveLiftHeight）
	moveRoadEntry = 1,          -- 到道路入口段时间
	moveRoadTravel = 1.5,       -- 沿道路中心水平移动时间
	moveRoadExit = 1,           -- 道路出口→发射台上方时间
	moveDropTime = 0.5,         -- 发射台垂直下降时间
	padLockRadius = 6,          -- 火箭水平距离发射台中心 < 该值视为"已到发射台"（触发登机而非搬运）
}

-- ==================== 无玩家区域自动发射（机器人演出） ====================
-- 场景里没有玩家的 Pad 会自动上演「随机机库火箭 → 搬到发射台 → 发射 → 归位」的循环，
-- 让大厅始终有火箭在飞。所有节奏/人数都在这里调，脚本不用动。
Config.ambient = {
	enabled = true,             -- 总开关（false = 完全没有机器人，只有真人玩家能发射）
	-- 同时活跃的机器人数 = min(按在线人数查到的值, floor(无玩家 Pad 数 × activeRatio))
	-- 查表规则：按 maxPlayers 升序匹配第一个「在线人数 ≤ maxPlayers」的行；超过最后一档取最后一档
	botCountByPlayers = {
		{ maxPlayers = 1,  bots = 3 },   -- 1 个玩家：3 个机器人（8 Pad 里 7 个空位 → 约一半区域活跃）
		{ maxPlayers = 2,  bots = 2 },
		{ maxPlayers = 3,  bots = 2 },
		{ maxPlayers = 99, bots = 1 },   -- 大于 3 个玩家：只留 1 个机器人
	},
	activeRatio = 0.5,          -- 活跃区域占比上限（无玩家 Pad 的一半）
	resyncInterval = 2,         -- 每多少秒重算一次机器人数（玩家进出/换 Pad 后自动增减）

	-- ===== 节奏（秒）=====
	firstDelay = 6,             -- 服务端启动后首轮延迟（等场景/玩家装配）
	staggerMax = 3,             -- 每个机器人首轮随机错开 0~该值（错开太多就凑不出"挨着发射"的效果）
	minLaunchGap = 1.2,         -- 两次发射之间的基础最小间隔（开局阶段挨得比较近）
	maxLaunchGap = 3.0,         -- 基础最大间隔（在 min~max 之间随机）
	simulChance = 0.15,         -- 「同时发射」概率（0~1）：命中就跳过闸门直接点火，偶尔两枚一起上天
	spreadGrowPerLaunch = 0.05, -- 每发射一枚，间隔再拉长该秒数（越到后面越散开）
	spreadMax = 7,              -- 间隔拉长上限（秒），避免后期散到看不出节奏
	gapMin = 3,                 -- 同一个机器人两次发射之间的最短间隔
	gapMax = 9,                 -- 同一个机器人两次发射之间的最长间隔
	countdown = 5,              -- 到台后点火倒计时（秒）：玩家是点 broost 触发 5→1，机器人不会点，直接倒计时
	fadeTime = 0.6,             -- 到顶隐没 / 归位显形的淡入淡出时长

	-- ===== 表现 =====
	spinDegPerSec = 0,          -- 飞行中公转角速度（度/秒）：0 = 像"完全不操控"的玩家一样直上直下；>0 = 缓慢绕圈
	launchCoeff = 1.1,          -- 发射系数（玩家蓄力范围 1.0~1.2，这里取中间值）
	padSafeHalfSize = 22,       -- 玩家站在「Pad 中心 ± 该值」的方形范围内视为有人，不在此处开新一轮演出
	-- （发射台 30×30 → 半边长 15，22 留了 7 studs 余量；相邻 Pad 中心仅相距 39，
	--   用方形判定而不是大半径圆形，避免站在自己台上就把隔壁几个台也判成占用）
	logEnabled = false,         -- v37：默认关闭（机器人每轮一条“开工”太刷屏），排查时改 true
}

-- ==================== 测试 / 飞行左右控制 ====================
-- test.instantRocketOnPad：测试刷火箭开关（默认 true，便于测试）
--   开启：玩家分配 Pad 后直接把其当前型号火箭生成在 LaunchPad 中心（跳过机库填充与 5 秒搬运），
--         直接可交互登机；无玩家 Pad 背景火箭照旧。关闭：走完整机库填充 + 搬运流程。
Config.test = {
	-- 2026-11-13 实测：刷火箭在发射台（只刷当前型号，不开全解锁），方便 AUTO 登机
	instantRocketOnPad = false,
	-- 2026-11-13 实测：不清档、不补金币（注释原本就是 false，值误写成 true 会每局把存档重置成默认）
	resetAllData = false,
	debugMoney = false,
	-- 2026-11-13 实测：关掉全解锁，避免测试环境和正常档混在一起
	unlockAllRockets = false,
	unlockWorldCount = 4,   -- 解锁前 N 个世界赠送的火箭（世界 i → 型号 i）
	-- v67 测试：解锁全部燃料档（与火箭同理；不需要就改 false）
	-- 2026-11-13 实测：关掉全燃料解锁
	unlockAllFuels = false,
}

-- ==================== 障碍密度实测（2026-11-13） ====================
-- 独立测试飞行：不碰正常 Flight / 火箭 / 经济 / 等级；只测「速度 × 密度 → 命中率」。
-- 服务端 launch_rocket_TestRun + 客户端 launch_rocket_TestUI；开 testRun 时跳过世界地形/机器人。
Config.testRun = {
	enabled = false,           -- 实测开关（2026-11-14 关闭，自己飞）
	speedStuds = 100,          -- 测试速度（UI 可改；400=GATE）
	densityPerKm = 2,          -- 障碍密度：每 km 个数（UI 可改）
	tankDensityPerKm = 0.2,    -- 燃料罐密度：每 km 个数（UI 可改）
	heightKm = 100,            -- 固定测试高度范围（km）；飞到 100km 结束
	speedOptions = {40, 60, 80, 100, 200, 300, 400},
	densityOptions = {0.5, 1, 2, 3, 4, 5, 6},
	tankDensityOptions = {0.1, 0.2, 0.5, 1.0},
	logHits = true,            -- 每次命中打印 [T-HIT]（高度/角度）
	uniformScale = true,       -- 测试内所有障碍统一缩放（避免高空原生缩放变大，看起来更密）
	minGapStuds = 20,          -- 障碍/罐最小净空（studs）；密度再高也不低于这个间距
	tankHitboxPad = 2,         -- 测试内燃料罐碰撞盒每边额外加厚（studs）；看着碰到却没吃到就调大
	seed = 0,                  -- 测试地形随机种子；0=每轮随机，填固定值可复现同一布局
}
if Config.testRun.enabled then
	Config.ambient.enabled = false   -- 实测时不跑背景机器人
end
-- v6.27 火箭视觉档位缩放：推力升级加宽（XZ）、燃料升级加高（Y）
--   满级（末档）= 当前模型尺寸；低等级按档位缩小，前期提升快、后期趋缓。
--   base：当前模型在 Studio 的实际 scale（模型 scale 不是 1 时必须填实际值；
--         最终倍率 = 档位倍率 × base，保证满级时模型就是当前样子）
Config.rocketVisual = {
	base = 1,          -- 当前模型实际 scale（非 1 时改这里）
	thrustLevels = 10, -- 第一世界推力档数（单线 10 档，含初始）
	fuelLevels = 7,    -- 第一世界燃料档数（7 档，含初始）
	xzMin = 0.5,       -- 最低档统一倍率（整体等比，相对满级；早期视觉变化大）
	yMin = 0.5,        -- 保留字段（不再分轴，统一用 minScale；此处冗余但兼容）
	minScale = 0.5,    -- 统一整体倍率下限（等比缩放，三轴同一倍率）
	curvePower = 2,    -- 曲线幂（>1 前期快、后期慢；越大前期跳幅越大）
}
-- 飞行左右控制（圆柱侧面圆周方向，服务端权威计算）：
--   圆心 = 世界原点 (0,0,0)，半径 = 起飞点水平距原点距离（≈发射台中心半径）
--   θ 初始 = 起飞点相对原点的方位角（保证 θ=0 时位置即起飞点，无跳变）
--   火箭持续匀速上升（玩家不可控），左右控制仅改变圆周角 θ
Config.tapStepDeg   = 10    -- 单击步进角度（度，按下瞬间生效；单次点击约 10°）
Config.holdSpeedDeg = 60   -- 长按角速度（度/秒；按住期间每帧按此速度持续旋转）
Config.clientDrive = true  -- 客户端权威横移（2026-11-15 修复：engage 后再交网络所有权）
Config.tiltHoldRamp = 0.25 -- 倾斜按住成熟时间（秒）：按住这么久倾斜爬满；单击按住时间短 → 倾斜按比例更小（v56）
-- v3.2：角色跟随火箭的平滑系数（1/秒）。
-- v3.3 起角色改为 Weld 焊接在火箭上（HumanoidRootPart 随火箭物理移动），本字段已不再被读取，
--       仅保留定义与注释供未来参考；若恢复"角色平滑跟随"方案再启用
Config.charFollowSmooth = 25

-- v3.4：起飞初期左右控制锁定（起飞保护期）——火箭刚起飞、还没飞出一个身位（约一个火箭高度）时，
--       左右输入不应生效（不步进 tapStepDeg、不累加 θ，上升与相机照常）。跨过该高度后立即启用。
-- inputLockAutoHeight = true 时优先取火箭 BoundingBox 高度（模型包围盒 Y 尺寸），与 threshold 取较大值；
-- 模型 BoundingBox 不可用/为空时回退 threshold。调参：觉得保护期太长/太短就改 threshold。
Config.inputLockThreshold = 6     -- 保护期高度阈值（studs，≈火箭模型高度，建议 4~12）
Config.inputLockAutoHeight = true -- true：自动取火箭模型包围盒高度；false：固定用 threshold

-- v3.4.1 回滚说明：服务端实现已移除（推进循环不再叠加 bank CFrame）。
-- 根因：服务端每帧强写 pv.CFrame 朝向破坏 AssemblyLinearVelocity 物理驱动 + 客户端
-- PhysicsInterpolation 平滑 → 抽搐重现（与 v3.3 根治方案冲突）；且 Z 轴 roll 方向实测
-- 与转弯方向相反。方案 A（纯客户端视觉倾斜）在当前架构下不可行（服务端权威物理，
-- 客户端本地写 CFrame 会被服务端物理状态覆盖）。按用户意愿回滚，visual 置 false 禁用，
-- 以下参数仅保留供未来实现"纯客户端视觉副本倾斜"方案时参考，启用需 visual=true 且
-- 需在 Client 端实现（不得写回服务端权威状态）。
Config.bank = {
	visual = false,          -- 总开关：false = 已回滚禁用（保持 v3.3 纯速度驱动、无抽搐）；true 需 Client 端视觉实现
	maxDeg = 16,             -- 最大倾斜角（度）
	enterSpringK = 12,       -- 进入倾斜刚度（过渡速度）
	enterSpringC = 9,        -- 进入倾斜阻尼
	exitSpringK = 48,        -- 回正刚度（> enterSpringK → 回正更快，制造过冲）
	exitSpringC = 3.2,       -- 回正阻尼（< 临界 → 过冲摆动；≈12 时无过冲）
	rollAxis = "Z",          -- 滚转轴："Z" / "Y"（实测需按转弯方向校验符号，勿直接沿用）
}

-- ==================== 多世界配置（v75） ====================
-- 设计：每个世界一套完整参数；运行时把「当前世界」的字段拍平到 Config 顶层，
-- 现有代码读 Config.xxx 自动就是当前世界值，业务代码无需改动。
--   · Config.worldMap 保持 { [worldIdx] = { kF, kS, kT, kH, kMin } } 结构（按世界索引）
--   · Config.worlds[n] 放该世界的差异参数（stages / obstacleSpawns / rocketThrust /
--     rocketPrice / fuelTime / fuelPrice / levelMult / levelExp / rocketTemplates / skybox ...）
--   · worlds[1] 留空 —— 沿用上面那些扁平字段作为世界 1 的默认值
--   · 新增世界：只需写 Config.worldMap[2] = {...} 和 Config.worlds[2] = {...}
Config.currentWorld = 1

-- 型号 → 火箭模型模板名（按世界不同；5+ 无专属模型时回退到本表最后一个）
Config.rocketTemplates = {
	[1] = "Rocket1_STS",
	[2] = "Rocket2_SLS",
	[3] = "Rocket3_Starship",
	[4] = "Rocket4_Saturn",
}

-- 世界差异表（worlds[1] 留空 = 用上面的扁平值）
Config.worlds = {
	[1] = {
		-- 到达本世界高度上限后传送的目标场景（workspace 下的名字）
		nextWorldScene = "Space Station",
		-- 第二世界是独立的 Roblox Place（文件→保存到 Roblox→新建场景），填入它的 PlaceId 才能跳转
		-- 0 / nil = 不跨 Place，只在当前 Place 内找同名场景（调试用）
		nextWorldPlaceId = 133977869991032,   -- 第二世界 Place（Space Station）
		-- 飞行超出当前世界高度的自动传送（暂不启用，先不做）
		worldLimitTransferEnabled = false,
		-- 传送按钮（ProximityPrompt）名：两世界场景统一叫 "Space Station"
		portalPromptName = "Space Station",
		-- 天空盒分段（按飞行高度 km）；obj = workspace.z 下的素材容器名，nil = 引擎默认天空
		-- 世界 2 只要把这张表整体换掉即可（素材也可以放 workspace.z 里用不同名字）
		skybox = {
			stages = {
				{ from = 0,   fadeTo = 5,   obj = nil },
				{ from = 10,  fadeTo = 28,  obj = "pingliu1" },
				{ from = 28,  fadeTo = 48,  obj = "pingliuzzhu" },
				{ from = 48,  fadeTo = 75,  obj = "kamen1" },
				{ from = 75,  fadeTo = 110, obj = "kamen2" },
				{ from = 110, fadeTo = 140, obj = "daqi1" },
				{ from = 140, fadeTo = 220, obj = "daqi2" },
				{ from = 220, fadeTo = 250, obj = "daqi3" },
				{ from = 250, fadeTo = 280, obj = "taikongzhan" },
			},
		},
	},
}

-- 世界最高纪录：按世界分开存，避免两个世界互相覆盖
Config.worldBest = { [1] = Config.worldBestHeight or 400 }

-- 拍平：把当前世界的字段覆盖到 Config 顶层（skybox 不拍平，单独下发客户端）
-- v75：先快照一份世界 1 的基线值，setWorld 切回来时能完整恢复
local WORLD_BASE = {}
for k, v in pairs(Config) do WORLD_BASE[k] = v end

-- 运行时切世界：先回基线，再叠加目标世界的差异字段（可反复切换）
function Config.setWorld(n)
	n = n or 1
	if not Config.worlds[n] then return false end
	for k, v in pairs(WORLD_BASE) do
		if k ~= "worlds" and k ~= "setWorld" and k ~= "worldBest" then Config[k] = v end
	end
	local W = Config.worlds[n]
	for k, v in pairs(W) do
		if k ~= "skybox" then Config[k] = v end
	end
	Config.currentWorld = n
	return true
end

Config.setWorld(Config.currentWorld)

return Config
