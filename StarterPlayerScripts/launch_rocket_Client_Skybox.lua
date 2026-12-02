-- ============================================================
-- launch_rocket_Client_Skybox.lua  （ModuleScript）
-- 功能：按当前飞行高度切换天空盒（9 段），段间用"六面 SurfaceGui 薄板包围盒"单向渐显实现渐变
--   高度数据复用 UI 的 NotifyEvent "hud" 广播（data.height，单位 km），纯客户端视觉表现
--   飞行结束（settle / deboarded）自动恢复默认天空，起飞（flying_start）兜底复位
-- 素材组织：workspace.z 下每个对象（Part/Model/空容器均可，或直接放 Sky 实例）
--   优先读取对象自身或其子级中的 Sky 实例（商店素材即 Sky，含 SkyboxUp/Down/Left/Right/Back/Front 六面属性）；
--   兜底读取 6 个贴图子级（Decal/Texture，名称含 Up/Down/Left/Right/Back/Front 关键词），6 面齐备才切换
-- 过渡原理：Roblox Sky 实例没有 Transparency 属性，两张 Sky 无法直接交叉淡化；
--   用 6 块薄板 SurfaceGui 围盒（每板挂双 ImageLabel 双图层：imgA=旧天空 + imgB=新天空，ZIndex 固定层级），
--   贴图贴在面向盒内的面，盒只随相机平移不旋转；盒子为"常驻天空呈现器"：
--   旧天空恒不透明兜底、新天空按高度比例 1→0 单向渐显（纯高度驱动，不按时间/速度）；
--   渐变完成不销毁盒子（保留新天空在盒面继续呈现），下次切换在同一个盒子上继续渐变，
--   全程不创建/修改 Lighting.Sky（背景天空由常驻盒子呈现，无需 Lighting 参与）
--   默认天空段同样参与过渡：使用引擎内置默认贴图 rbxasset://textures/sky/sky512_*.tex
-- 装配：入口 LocalScript（Client_Main.lua）在 require Client_UI 之后 require 本模块
-- 依赖 UI 模块导出：M.NotifyEvent（hud / settle / deboarded / flying_start 广播）
-- ============================================================

local M = require(script.Parent.launch_rocket_Client_UI)
local DEBUG_SKYBOX = false
local rawWarn = warn
local function slog(...)
	if DEBUG_SKYBOX then rawWarn(...) end
end

local Lighting = game:GetService("Lighting")
local RunService = game:GetService("RunService")
local ContentProvider = game:GetService("ContentProvider")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

-- ---------- 阶段映射：按高度（km）升序，obj=nil 表示该段使用游戏默认天空（对流层 0~20） ----------
-- fadeTo 为渐变完成高度上限（=下一段 from，段末），用户可自行调整。
-- 每段两个天空各占 50%： [from, 段中点] 旧天空完整呈现；[段中点, fadeTo] 新天空渐显接管（完成点可按速度提前）。
--   段中点 = (from + fadeTo) / 2；实际完成高度 fadeTo_dyn = min(段末 fadeTo, 段中点 + realSpeedKmS × FADE_TARGET_SECONDS)
-- 渐变仍按高度比例 (h-段中点)/(fadeTo_dyn-段中点) 单向渐显推进，不按时间/速度。
-- 对流层0-5 / 对流→平流渐变10-28 / 平流28-48 / 卡门前段48-75 / 卡门后段75-110 /
-- 卡门→大气渐变110-140 / 大气140-220 / 大气→太空渐变220-250 / 太空250-280
local STAGES = {
	{ from = 0,    fadeTo = 5,    obj = nil            },   -- 对流层（默认天空盒）
	{ from = 10,   fadeTo = 28,   obj = "pingliu1"     },   -- 默认→平流1：10~19 默认完整 / 19~28 渐变接管
	{ from = 28,   fadeTo = 48,   obj = "pingliuzzhu"  },   -- 平流1→平流2：28~38 / 38~48 渐变接管
	{ from = 48,   fadeTo = 75,   obj = "kamen1"       },   -- 平流2→卡门前：48~61.5 / 61.5~75 渐变接管
	{ from = 75,   fadeTo = 110,  obj = "kamen2"       },   -- 卡门前→卡门后：75~92.5 / 92.5~110 渐变接管
	{ from = 110,  fadeTo = 140,  obj = "daqi1"        },   -- 卡门后→大气1：110~125 / 125~140 渐变接管
	{ from = 140,  fadeTo = 220,  obj = "daqi2"        },   -- 大气1→大气2：140~180 / 180~220 渐变接管
	{ from = 220,  fadeTo = 250,  obj = "daqi3"        },   -- 大气2→太空：220~235 / 235~250 渐变接管
	{ from = 250,  fadeTo = 280,  obj = "taikongzhan"  },   -- 大气→空间站：250~265 / 265~280 渐变接管（末段无下一段：+30）
}

-- 动态渐变目标时长（秒）：实际完成高度 = 段中点 + 真实速度(km/s) × 本值，封顶段末 fadeTo
local FADE_TARGET_SECONDS = 6

-- ============ 临时测试模式（验证渐变用，测完把 TEST_AUTO_SWITCH 改回 false） ============
local TEST_AUTO_SWITCH = false          -- true=TEST 演示循环（测完改回 false）
local TEST_ORDER = { "pingliu1", "kamen1", "daqi1", "taikongzhan" }  -- 循环素材（按 workspace.z 下对象名）
local TEST_INTERVAL = 6                -- TEST 演示循环间隔秒（渐变时长；TEST 用经过时间作为虚拟高度驱动）
-- ================================================================================

-- ============ 画质分档 → 天空盒半宽（studs）：按画质档位动态缩小六面体，切换档位后盒子真的变小 ============
-- 权威数据：Roblox Fandom Wiki "Graphics settings"（https://roblox.fandom.com/wiki/Graphics_settings）
--   各档渲染距离（far clip 参考）：1≈500、2≈700、3≈900、4≈1000、5≈1500、6≈3000、7≈5000、
--   8≈10000、9≈30000、10=100000 studs（第 10 档固定 100000，官方原文 "Render distance is now increased
--   and fixed to 100,000 studs"）。
-- 半宽安全上限推导：盒心=相机，盒内最远点=对角顶点，距离 = half·√3，必须 < far clip → half < far clip/√3；
--   同时受 SurfaceGui.MaxDistance=2000 限制（盒面距相机超过 2000 整盒不渲染）→ half 封顶 ≈ 2000/√3 ≈ 1154，
--   保守取 1000（对角 1732<2000）。1~5 档按 far clip/√3 就近取整留余量（如 1 档 far≈500 → half<288 → 260）；
--   6~10 档 far 已远超 MaxDistance 限制 → 统一取 1000 封顶。
local SKY_BOX_HALF_BY_QUALITY = {
	[0] = 550,   -- Automatic（自动）：引擎按性能动态调档，保守按中档 4 处理（far≈1000 → half<577 → 550 沿用原值）
	[1] = 260,   -- 1档 far≈500：half < 288，取 260（对角 450<500）
	[2] = 320,   -- 2档实测仍露底：half < 404 → 取 320（对角 554，高于 1 档且留余量）
	[3] = 480,   -- 3档 far≈900：half < 520，取 480（对角 831<900）
	[4] = 550,   -- 4档 far≈1000：half < 577，取 550（对角 952<1000，与原硬编码一致）
	[5] = 600,   -- 5档实测仍露底：half < 866 → 取 600（对角 1039，仍高于 4 档 550，保持梯度）
	[6] = 1000,  -- 6~10档 far≥3000 远超 MaxDistance=2000：统一封顶 1000（对角 1732<2000）
	[7] = 1000,
	[8] = 1000,
	[9] = 1000,
	[10] = 1000,
}

local UserGameSettings = UserSettings():GetService("UserGameSettings")   -- 画质档位读取源（SavedQualityLevel：Automatic=0，Level1~10 为用户可见 10 档）

-- 当前档位 → 半宽；超范围（未来档位）封顶 1000
-- 注意：GraphicsQualityLevel 是 RobloxScriptSecurity 属性，普通 LocalScript 读取会抛
-- "lacking capability RobloxScript"（官方文档标注 Roblox Script Security，仅 CoreScripts 可读），
-- 必须改用 SavedQualityLevel（官方文档 capabilities: Players，普通脚本可读；类型 Enum.SavedQualitySetting）。
-- SavedQualityLevel=Automatic 时无法获知引擎实际生效档位，保守按 550（中档 4）处理；
-- 手动档 1~10 直接映射 SKY_BOX_HALF_BY_QUALITY。
local function currentBoxHalf()
	local ok, q = pcall(function()
		local v = UserGameSettings.SavedQualityLevel
		if type(v) == "number" then return v end
		return v.Value   -- EnumItem（Enum.SavedQualitySetting）取数值
	end)
	local num = ok and tonumber(q) or 0
	if num < 0 or num > 10 then num = 0 end   -- 异常档位按自动保守处理
	return SKY_BOX_HALF_BY_QUALITY[num] or 1000
end

-- 贴图表是否为默认天空（六面均为引擎内置贴图）→ 决定 flip（素材贴图需镜像，默认不镜像）
local function texturesAreDefault(tex)
	for k, v in pairs(DEFAULT_TEXTURES) do
		if tex[k] ~= v then return false end
	end
	return true
end

-- Roblox 默认天空六面贴图（引擎内置本地资源，作为"默认天空段"盒面贴图使用）
local DEFAULT_TEXTURES = {
	Up = "rbxasset://textures/sky/sky512_up.tex",
	Dn = "rbxasset://textures/sky/sky512_dn.tex",
	Lf = "rbxasset://textures/sky/sky512_lf.tex",
	Rt = "rbxasset://textures/sky/sky512_rt.tex",
	Bk = "rbxasset://textures/sky/sky512_bk.tex",
	Ft = "rbxasset://textures/sky/sky512_ft.tex",
}

-- Sky 新版六面属性名（SkyboxUp/Dn/Lf/Rt/Bk/Ft），兼容旧版 SkyboxUp/Down/Left/Right/Back/Front
local SKY_FACES = { "Up", "Dn", "Lf", "Rt", "Bk", "Ft" }
local SKY_FACE_LEGACY = { Up = "Up", Dn = "Down", Lf = "Left", Rt = "Right", Bk = "Back", Ft = "Front" }

-- 面名 → Decal 贴面（Enum.NormalId 用 Top/Bottom 而不是 Up/Down）
local NORMAL_ID = { Up = "Top", Dn = "Bottom", Lf = "Left", Rt = "Right", Bk = "Back", Ft = "Front" }

local FACE_KEYWORDS = { Up = "up", Down = "down", Left = "left", Right = "right", Back = "back", Front = "front" }

local currentTextures = nil    -- 当前生效六面贴图表（nil = 默认天空）
local currentObj = nil         -- 当前已生效的天空盒对象名（nil = 默认天空）
local warnCount = 0            -- 素材缺失告警节流
local followRocket = nil       -- 飞行中跟随的玩家火箭实例（RocketVisualEvent start 写入，end 清空；锚点优先于相机）

-- ---------- 素材读取 ----------
local function readSkyFromContainer(container)
	if container:IsA("Sky") then return container end
	for _, child in ipairs(container:GetChildren()) do
		if child:IsA("Sky") then return child end
	end
	return nil
end

local function getFaceTexture(container, keyword)
	for _, child in ipairs(container:GetChildren()) do
		if child.Name:lower():find(keyword, 1, true) then
			if child:IsA("Decal") or child:IsA("Texture") then
				local t = child.Texture
				if t and t ~= "" then return t end
			end
		end
	end
	if container:IsA("Decal") or container:IsA("Texture") then
		local t = container.Texture
		if t and t ~= "" then return t end
	end
	return nil
end

local function getSkyFace(skyObj, face)
	local ok, v = pcall(function() return skyObj["Skybox" .. face] end)
	if ok and v ~= nil and v ~= "" then return v end
	local legacy = SKY_FACE_LEGACY[face]
	if legacy and legacy ~= face then
		local ok2, v2 = pcall(function() return skyObj["Skybox" .. legacy] end)
		if ok2 and v2 ~= nil and v2 ~= "" then return v2 end
	end
	return nil
end

-- 统一贴图 ContentId：http://www.roblox.com/asset/?id=xxx 转 rbxassetid://xxx（ImageLabel 兼容性更稳）
local function normalizeContentId(v)
	if type(v) == "string" then
		local id = v:match("^http://www%.roblox%.com/asset/?%?id=(%d+)$")
		if id then return "rbxassetid://" .. id end
	end
	return v
end

-- 屏幕强制解码 GUI：Decal 里的贴图解码是"渲染驱动"的（面在视锥内才解码），
--   而 PreloadAsync 只保证"可下载/已下载"，不保证 Decal 已完成解码上屏，
--   第一轮渐变开始时大贴图仍在解码 → 前几段盒面空白，只有缓存命中段可见。
--   解决：在屏幕 GUI 上创建 1x1 像素的 ImageLabel（屏幕 GUI 一定参与渲染），
--   同一 ContentId 解码一次后全端纹理缓存共享，Decal 立即可用。
local preloadGui = nil
local fadeForce = {}    -- 当前渐变段保留的强制解码标签：渐变期间持续渲染，保证 Decal 复用已解码纹理
local function clearFadeForce()
	for _, f in ipairs(fadeForce) do
		pcall(function() f:Destroy() end)
	end
	fadeForce = {}
end
local function ensurePreloadGui()
	if preloadGui and preloadGui.Parent then return preloadGui end
	local player = game.Players.LocalPlayer
	if not player then return nil end
	local pg = player:FindFirstChild("PlayerGui")
	if not pg then return nil end
	preloadGui = Instance.new("ScreenGui")
	preloadGui.Name = "SkyboxPreloadGui"
	preloadGui.IgnoreGuiInset = true
	preloadGui.Parent = pg
	return preloadGui
end

-- 为一组 ContentId 创建屏幕强制解码标签，返回创建的实例列表
local function createForceDecoders(contents)
	local gui = ensurePreloadGui()
	local created = {}
	if not gui then return created end
	for _, cid in ipairs(contents) do
		if cid and cid ~= "" then
			local f = Instance.new("ImageLabel")
			f.Size = UDim2.new(0, 16, 0, 16)
			f.Position = UDim2.new(0, 0, 0, 0)
			f.BackgroundTransparency = 1
			f.Image = cid
			f.ImageTransparency = 0.95   -- 不完全透明：参与渲染触发解码；16x16 角落几乎不可见
			f.ZIndex = 999
			f.Parent = gui
			created[#created + 1] = f
		end
	end
	return created
end

-- 预加载六面贴图（全量预加载用）：强制解码后再返回
local function preloadTextures(tex)
	local assets = {}
	for _, face in ipairs(SKY_FACES) do
		local v = tex[face]
		if v and v ~= "" then table.insert(assets, v) end
	end
	if #assets == 0 then return end
	local force = createForceDecoders(assets)
	if #force == 0 then return end
	pcall(function()
		ContentProvider:PreloadAsync(force)   -- 屏幕 GUI 渲染驱动：等下载+解码都完成
	end)
	task.wait(0.3)   -- 首轮启动前一次性解码缓冲（只慢这一次）
	for _, f in ipairs(force) do f:Destroy() end
end

-- 预加载一批 Decal/ImageLabel 实例（已设好 Texture/Image）：等贴图内容真正就绪（下载+解码）再开始渐变。
-- Decal 贴图是按需加载的：未进入视野的面贴图可能未就绪，转头瞬间才突然显示（闪一下），
--   用屏幕强制解码标签（同一 ContentId）触发解码；Texture 与 Decal 共享纹理缓存，立即可用
local function objContentId(o)
	-- Decal/Texture 没有 Image 成员、ImageLabel 没有 Texture 成员，直接访问不存在的成员会抛错，
	-- 必须 pcall 安全读取（Roblox 属性访问对缺失成员 error 而非 nil）
	local okI, vI = pcall(function() return o.Image end)
	if okI and vI and vI ~= "" then return vI end
	local okT, vT = pcall(function() return o.Texture end)
	if okT and vT and vT ~= "" then return vT end
	return nil
end
-- 预加载一批 Decal/ImageLabel 实例（已设好 Texture/Image）：后台异步下载 + 轻量强制解码标签（task.spawn + pcall 防错），
--   不阻塞渐变启动；标签保留到下次换图替换，触发非正对相机面贴图解码，避免黑面/空白；
--   未就绪面由 imgA 旧天空兜底，解码完成自然渐显盖住
local function preloadImages(images)
	local list = {}
	local contents = {}
	for _, img in ipairs(images) do
		local cid = objContentId(img)
		if cid then
			table.insert(list, img)
			table.insert(contents, cid)
		end
	end
	if #list == 0 then return true end
	local force = createForceDecoders(contents)
	clearFadeForce()      -- 替换上一段保留的强制解码标签
	fadeForce = force     -- 本段标签保留到渐变结束：渐变期间持续渲染解码，SurfaceGui 复用纹理
	task.spawn(function()
		local ok, err = pcall(function()
			if #force > 0 then
				ContentProvider:PreloadAsync(force)
			else
				ContentProvider:PreloadAsync(list)
			end
		end)
		if not ok then
			slog("[Skybox] 贴图预加载抛错: " .. tostring(err))
		end
	end)
	return true
end

-- 从素材容器读取六面贴图表（Sky 实例优先，兜底贴图子级）；缺任一返回 nil
local function readTextures(container)
	local skySrc = readSkyFromContainer(container)
	if skySrc then
		local tex = {}
		for _, face in ipairs(SKY_FACES) do
			local v = getSkyFace(skySrc, face)
			if not v then return nil end
			tex[face] = normalizeContentId(v)
		end
		return tex
	end
	local tex = {}
	for face, kw in pairs(FACE_KEYWORDS) do
		local t = getFaceTexture(container, kw)
		if not t then return nil end
		tex[face] = normalizeContentId(t)
	end
	return tex
end

-- 常驻盒机制说明：背景天空由"常驻天空盒"（六面 SurfaceGui 薄板围盒）呈现，
-- 脚本全程不创建/修改 Lighting.Sky；渐变 = 同一盒子上 imgB(新天空) 按高度比例 1→0 单向渐显（imgA 旧天空恒不透明兜底）

-- ---------- 纯高度驱动过渡：六块薄板 SurfaceGui 包围盒单向渐显 ----------
-- 关键修正：SurfaceGui 为单面贴图，玩家从普通六面盒内部看的是贴图背面（不可见）。
--   本方案用 6 块独立薄板围成盒子，每块板挂一个 SurfaceGui（imgA=旧天空 + imgB=新天空），Face 贴在"面向盒内"的那一面
--   （顶板贴 Bottom、底板贴 Top、前板贴 Back、后板贴 Front、左板贴 Right、右板贴 Left），
--   玩家从盒内看到的是贴图正面，单面渲染也 100% 可见；
--   盒子只随相机平移、不随相机旋转（天空方向固定在世界上，转头看到对应方向的天空贴图）
-- 渐变：纯高度驱动，不按时间/速度。每段定义渐变完成高度 fadeTo，
--   玩家高度按 (h-from)/(fadeTo-from) 直接算渐变比例，超过完成高度立即切完；
--   B=新天空（全透明）→ 单向渐显，A=旧天空恒不透明兜底；
--   盒子是"常驻天空呈现器"：渐变完成不销毁（保留新天空在盒面继续呈现），
--   下次切换在同一个盒子上直接换贴图继续渐变，全程不创建/修改 Lighting.Sky
local fadeJob = nil            -- 渐变进行中标记（true=进行中，nil=无渐变；纯高度驱动，非协程）
local fadeActive = nil         -- 进行中渐变状态 { fadeFrom, fadeTo }（按高度比例推进）
local renderConn = nil         -- 盒子跟随相机的渲染连接
local skyBox = nil             -- 常驻天空盒（六面薄板，{ part, offset, rot, texK, imgA, imgB } 列表）
local lastReportedH = 0        -- 最近一次 hud 广播高度（km）；纯高度驱动渐变的输入（起飞/结束/脱舱时归 0）
local settleToken = 0          -- 2026-11-30：settle 延迟恢复天空盒的令牌（新飞行/脱舱取消）

local function setBoxPos(box, pos)
	for _, p in ipairs(box) do
		p.part.CFrame = CFrame.new(pos + p.offset) * p.rot
	end
end

-- 贴图镜像：workspace.z 素材（SKY_B 243002345 等）是"盒外视角"标准贴图，贴到盒内大面必须镜像
-- 侧四面（Ft/Bk/Lf/Rt）水平镜像；顶底（Up/Dn）垂直翻转 —— 与隔离验证脚本 1:52 版结论一致
-- 关键：负 Size 翻转时 AnchorPoint 设 0.5 后，必须把 Position 也放到画布中心 (0.5,0.5)，
--   否则控件中心被钉在左上角、整张贴图偏移半个画布（视觉 = 只看到四角）
local function applyFlip(img, k, flip)
	img.AnchorPoint = Vector2.new(0.5, 0.5)
	img.Position = UDim2.fromScale(0.5, 0.5)
	if not flip then
		img.Size = UDim2.new(1, 0, 1, 0)
		return
	end
	local h = 1
	local v = 1
	if k == "Ft" or k == "Bk" or k == "Lf" or k == "Rt" then
		h = -1 -- 侧四面：水平镜像
	else
		v = -1 -- 顶底：垂直翻转
	end
	img.Size = UDim2.new(h, 0, v, 0)
end

-- 创建 6 块薄板围盒（单盒双图层）：每块板同一个 SurfaceGui 里叠 imgA=旧天空(ZIndex1) + imgB=新天空(ZIndex2)，
-- 用 ZIndex 固定层级，六面渐变严格同步 —— 这是控制台最小验证（半宽50）确认有效的机制。
-- 禁止回到"两个独立盒子各自单层渐变"的双盒方案：两盒透明面深度排序不稳定，各方向谁画在上层不确定，
-- 部分方向直接透出新天空，视觉上就是骤变/硬切（历史实测踩坑已证实）。
-- half = 盒心到每面的距离（必须 < 相机 far clip 1000）；板厚压 0.001 且每边微扩 0.2 盖缝：消除方框边缘与板间接缝
-- 方向：薄板大面是本地 X-Y（厚度 Z=0.001），贴图贴 Front 大面，再旋转使该面朝向盒心（与已验证脚本逐行对齐）
-- flipA/flipB：贴图来自 workspace.z 素材（盒外视角标准）传 true 做镜像；来自默认天空（DEFAULT_TEXTURES）传 false
local function createBox(texA, texB, alphaA, alphaB, half, flipA, flipB)
	local box = {}
	local spec = {
		{ texK = "Ft", face = "Front", offset = Vector3.new(0, 0, half),  rot = Vector3.new(0, 0, 0) },
		{ texK = "Bk", face = "Front", offset = Vector3.new(0, 0, -half), rot = Vector3.new(0, math.rad(180), 0) },
		{ texK = "Rt", face = "Front", offset = Vector3.new(half, 0, 0),  rot = Vector3.new(0, math.rad(90), 0) },
		{ texK = "Lf", face = "Front", offset = Vector3.new(-half, 0, 0), rot = Vector3.new(0, math.rad(-90), 0) },
		{ texK = "Up", face = "Front", offset = Vector3.new(0, half, 0),  rot = Vector3.new(math.rad(-90), 0, math.rad(90)) },
		{ texK = "Dn", face = "Front", offset = Vector3.new(0, -half, 0), rot = Vector3.new(math.rad(90), 0, math.rad(-90)) },
	}
	for _, s in ipairs(spec) do
		local part = Instance.new("Part")
		part.Name = "SkyFadePanel"
		part.Size = Vector3.new(half * 2 + 0.4, half * 2 + 0.4, 0.01)  -- 板厚 0.01、重叠 0.4：与隔离验证脚本（1:52 实测正常版）完全一致
		part.Anchored = true
		part.CanCollide = false
		part.CanQuery = false
		part.CanTouch = false
		part.CastShadow = false
		part.Transparency = 1
		local rot = CFrame.Angles(s.rot.X, s.rot.Y, s.rot.Z)
		part.CFrame = CFrame.new(s.offset) * rot
		part.Parent = workspace
		local sg = Instance.new("SurfaceGui")
		sg.Name = s.texK
		sg.Face = Enum.NormalId[s.face]
		sg.CanvasSize = Vector2.new(1024, 1024)
		sg.MaxDistance = 2000   -- 关键：默认仅 500（对照实验半宽 200 斜距 283 未超出，但保留 2000 防止未来调大盒子后整盒不渲染 → 只见 Sky 硬切）
		pcall(function() sg.RenderSide = Enum.SurfaceGuiRenderSide.DoubleSided end)   -- 双面渲染：贴图朝外的面从盒内也能看到，杜绝"角落暴露"
		sg.Parent = part
		local imgA = Instance.new("ImageLabel")
		imgA.Name = "TexA_Old"
		imgA.Size = UDim2.new(1, 0, 1, 0)
		imgA.BackgroundTransparency = 1
		imgA.Image = texA[s.texK]
		imgA.ImageTransparency = alphaA
		imgA.ZIndex = 1
		imgA.ScaleType = Enum.ScaleType.Stretch
		applyFlip(imgA, s.texK, flipA)
		imgA.Parent = sg
		local imgB = Instance.new("ImageLabel")
		imgB.Name = "TexB_New"
		imgB.Size = UDim2.new(1, 0, 1, 0)
		imgB.BackgroundTransparency = 1
		imgB.Image = texB[s.texK]
		imgB.ImageTransparency = alphaB
		imgB.ZIndex = 2
		imgB.ScaleType = Enum.ScaleType.Stretch
		applyFlip(imgB, s.texK, flipB)
		imgB.Parent = sg
		box[#box + 1] = { part = part, offset = s.offset, rot = rot, texK = s.texK, imgA = imgA, imgB = imgB }
	end
	return box
end

local function destroyBox(box)
	for _, p in ipairs(box) do
		if p.part and p.part.Parent then p.part:Destroy() end
	end
end

-- 首次建盒并连接渲染跟随（抽自 fadeSky 首次分支，供 fadeSky 与默认段渐显共用）
-- 半宽 = currentBoxHalf()（按画质档位动态取值，见 SKY_BOX_HALF_BY_QUALITY 注释）：
--   盒心=相机，视野内最远盒面点为对角顶点 = half·√3，须 < far clip（half < far clip/√3），
--   且受 SurfaceGui.MaxDistance=2000 限制 half 封顶约 1000（对角 1732<2000）；
--   默认档 4（far≈1000）→ half=550：对角 952<1000 不露底；放大是为了让障碍物/火箭模型落入盒内
--   （盒内物体渲染在贴图前，不被盒面遮挡）；600 在 4 档实测露底原因：对角 1039 > far clip 1000
local function ensureBox(fromTex, toTex, alphaA, alphaB, flipA, flipB, doPreload)
	if skyBox then return skyBox end
	local box = createBox(fromTex, toTex, alphaA, alphaB, currentBoxHalf(), flipA, flipB)
	skyBox = box
	-- 先定位并连接渲染跟随：盒子必须立刻进入相机视野参与渲染，
	-- 否则 preloadImages 阻塞期间盒子停在原点、SurfaceGui 六面从未被渲染，
	-- 渐变开始那一帧才首次上屏 → 首段前几秒空白（用户实测"到第二段才看到渐变"的根因）
	-- 定位锚点：火箭优先（飞行中跟玩家火箭）；无火箭时相机优先；CurrentCamera 为 nil（无角色/相机未就绪）时兜底玩家 Character 位置，
	-- 否则盒子停在原点（出生点）不跟随，飞高后天空完全没变化（用户实测"没变化/全在出生点生成"的根因）
	local function anchorPos()
		-- 火箭优先：一上飞机盒子就跟着玩家的火箭（RocketVisualEvent 提供实例，飞行结束清空回退相机）
		if followRocket then
			local okR, posR = pcall(function() return followRocket:GetPivot().Position end)
			if okR then return posR end
		end
		local cam = workspace.CurrentCamera
		if cam then return cam.CFrame.Position end
		local lp = game.Players.LocalPlayer
		local ch = lp and lp.Character
		if ch then
			local ok, pos = pcall(function() return ch:GetPivot().Position end)
			if ok then return pos end
		end
		return nil
	end
	local first = anchorPos()
	if first then
		setBoxPos(box, first)
		slog("[Skybox] 建盒定位: 锚点=" .. tostring(first) .. "（相机=" .. tostring(workspace.CurrentCamera ~= nil) .. "）")
	else
		slog("[Skybox] 建盒定位失败: 相机与玩家角色均不可用，盒子将等 RenderStepped 首个可用帧定位")
	end
	renderConn = RunService.RenderStepped:Connect(function()
		local pos = anchorPos()
		if not pos then return end
		setBoxPos(box, pos)
	end)
	-- 预载已异步化（preloadImages 内部 task.spawn，不阻塞渐变启动）；
	-- 未就绪面由 imgA 旧天空兜底，解码完成自然渐显盖住
	if doPreload then
		local imgs = {}
		for _, p in ipairs(box) do
			imgs[#imgs + 1] = p.imgA
			imgs[#imgs + 1] = p.imgB
		end
		preloadImages(imgs)
	end
	return box
end

-- 默认段渐显：起飞后 0~DEFAULT_REVEAL_END 内，imgA（=默认天空贴图）从全透明随高度渐显到不透明，
-- 平滑盖住引擎默认天空（Lighting.Sky），消除"引擎天空 → 盒面贴图"瞬时硬切；
-- 常驻盒复用场景：重置回默认后 imgA 残留旧天空贴图，这里强制重置为默认贴图（flip 按默认=不镜像），
-- 保证渐显的是默认天空而非上一段素材
-- 到段末 imgA 已不透明，进入平流1 渐变（imgA 恒不透明兜底）时无缝衔接
local DEFAULT_REVEAL_END = 10   -- 与 STAGES 默认段结束（下一段 from=10）一致
local function applyDefaultReveal(h)
	if not skyBox then return end
	local t = math.clamp(h / DEFAULT_REVEAL_END, 0, 1)
	for _, p in ipairs(skyBox) do
		p.imgA.Image = DEFAULT_TEXTURES[p.texK]
		applyFlip(p.imgA, p.texK, false)   -- 默认天空不镜像
		p.imgA.ImageTransparency = 1 - t
		p.imgB.ImageTransparency = 1
	end
end

local function stopFade()
	fadeJob = nil
	fadeActive = nil
	if renderConn then renderConn:Disconnect() renderConn = nil end
	if skyBox then destroyBox(skyBox) skyBox = nil end
end

-- 渐变完成接棒：常驻盒方案（与 Decal 版一致）——不写 Lighting.Sky、不销毁盒面，
-- 盒子本身常驻作为背景继续呈现目标天空（imgB 已不透明），下次切换直接在同一个盒子上
-- 换贴图继续渐变（fadeSky 复用分支）。全程零 Lighting.Sky 操作，避免"直接改 Lighting"
-- 导致无法验证六面体裁剪机制、也无法验证常驻盒呈现的问题。
local function handoffSky()
	fadeActive = nil
	fadeJob = nil
end

-- 纯高度驱动推进：按高度比例 t=(h-fadeFrom)/(fadeTo-fadeFrom) 直接算六面 imgB 透明度（1→0 单向渐显，imgA 恒不透明兜底）；
-- t>=1 或 h>=fadeTo 视为渐变完成：清理 fadeActive、fadeJob=nil；盒子常驻呈现新天空（不写 Lighting、不销毁）
local function applyFadeByHeight(h)
	if not fadeActive or not skyBox then return end
	local fadeFrom, fadeTo = fadeActive.fadeFrom, fadeActive.fadeTo
	if h >= fadeTo or fadeFrom >= fadeTo then
		-- 超界立即完成
		for _, p in ipairs(skyBox) do
			p.imgB.ImageTransparency = 0
		end
		fadeActive = nil
		fadeJob = nil
		handoffSky()   -- 完成：盒子常驻呈现（不写 Lighting、不销毁）
		return
	end
	local t = (h - fadeFrom) / math.max(fadeTo - fadeFrom, 0.001)
	t = math.clamp(t, 0, 1)
	for _, p in ipairs(skyBox) do
		p.imgA.ImageTransparency = 0          -- 旧天空恒不透明兜底
		p.imgB.ImageTransparency = 1 - t      -- 新天空单向渐显
	end
end

-- 高度驱动渐变：fromTex → toTex（toIsDefault=true 表示目标为默认天空）
-- 每段定义渐变完成高度 fadeFrom→fadeTo，玩家高度按 (h-fadeFrom)/(fadeTo-fadeFrom) 直接算渐变比例；
-- 不创建任何 Tween、不按时间/速度；超过 fadeTo 视为完成直接显示新天空；fadeFrom>=fadeTo 为瞬切语义。
-- 盒子生命周期：首次创建盒子（imgA=旧天空不透明 + imgB=新天空全透明），渐变期间复用同一盒继续渐变；
-- 每次渐变 = 把 imgA 换成"当前天空"（恒不透明）、imgB 换成"目标天空"（全透明），
-- 单向渐显：imgA 全程 ImageTransparency=0 不透明、imgB 1→0 按高度比例渐显盖住；未就绪面由 imgA 兜底不黑不空；
-- 渐变完成（含瞬切）后盒子常驻呈现新天空，下次切换直接在常驻盒上复用继续渐变（不写 Lighting、不销毁）
local function fadeSky(fromTex, toTex, toIsDefault, debugName, fadeFrom, fadeTo)
	if fromTex == toTex then return end

	-- nil 兜底：fadeFrom/fadeTo 缺省时退化为瞬切语义（fadeTo 缺省=不渐变），杜绝后续 "compare number <= nil"
	if not fadeTo then fadeTo = fadeFrom end
	if not fadeFrom then fadeFrom = 0 end

	-- 立即记录"当前天空"，保证下一次切换的 fromTex 一定正确；
	-- 若等渐变完成再写，高度推进中会读到旧的 currentTextures（nil→默认天空）导致硬切
	currentTextures = toIsDefault and nil or toTex

	local box = skyBox
	if not box then
		-- 首次/盒子不存在：重建（ensureBox：建盒 + 定位 + 渲染跟随 + 异步预载）；渐变完成后盒子常驻复用，不再销毁重建
		box = ensureBox(fromTex, toTex, 0, 1, fromTex ~= DEFAULT_TEXTURES, not toIsDefault, true)
	else
		-- 渐变进行中复用当前盒：换贴图继续渐变（flip 按新贴图来源重设；imgA 旧天空不透明、imgB 新天空全透明）
		for _, p in ipairs(box) do
			p.imgA.Image = fromTex[p.texK]
			p.imgA.ImageTransparency = 0
			applyFlip(p.imgA, p.texK, fromTex ~= DEFAULT_TEXTURES)
			p.imgB.Image = toTex[p.texK]
			p.imgB.ImageTransparency = 1
			applyFlip(p.imgB, p.texK, not toIsDefault)
		end
		local imgs = {}
		for _, p in ipairs(box) do
			imgs[#imgs + 1] = p.imgA
			imgs[#imgs + 1] = p.imgB
		end
		preloadImages(imgs)
	end

	-- 记录渐变进行中状态：由 applyFadeByHeight 按高度推进（不创建 Tween、不按时间）
	fadeActive = { fadeFrom = fadeFrom, fadeTo = fadeTo }
	fadeJob = true   -- 渐变进行中标记（纯高度驱动，非协程）
	if fadeFrom >= fadeTo then
		-- 瞬切语义：直接完成（全部 imgB 不透明 = 新天空）
		for _, p in ipairs(box) do
			p.imgB.ImageTransparency = 0
		end
		fadeActive = nil
		fadeJob = nil
		handoffSky()   -- 瞬切完成：盒子常驻呈现（不写 Lighting、不销毁）
	else
		-- 立即按当前最新高度推进一次（若已超过完成高度 fadeTo 则直接完成）
		applyFadeByHeight(lastReportedH)
	end
	if debugName then slog("[Skybox] 渐变开始: " .. debugName) end
end

-- 回到默认天空（瞬切立即显示默认天空，不依赖高度推进；瞬切完成盒子常驻呈现默认天空，不写 Lighting、不销毁；
-- 修复：原 0→5 高度驱动被地面 h=0 冻结在起点 → 传送回去仍显示上段天空，下次起飞才"从旧天空渐变到默认"的 bug）
local function resetSkybox()
	if currentTextures == nil then return end
	currentObj = nil
	fadeSky(currentTextures, DEFAULT_TEXTURES, true, nil, 0, 0)   -- fadeFrom>=fadeTo 瞬切
end

-- 高度 km → 所在段（取最后一个 from <= h 的段）
local function stageForHeight(km)
	local stage = STAGES[1]
	for _, s in ipairs(STAGES) do
		if km >= s.from then stage = s else break end
	end
	return stage
end

-- 切换到某段素材：读取六面贴图 → 按高度区间 fadeFrom→fadeTo 从当前天空渐变到目标（缺素材保持现状）
local function switchTo(container, objName, fadeFrom, fadeTo)
	local toTex = readTextures(container)
	if not toTex then
		slog("[Skybox] 素材六面不齐，无法切换: " .. tostring(objName) .. "（检查 workspace.z." .. tostring(objName) .. " 内 Sky 实例六面贴图或 6 个 Decal/Texture 子级）")
		return false
	end
	currentObj = objName
	fadeSky(currentTextures or DEFAULT_TEXTURES, toTex, false, objName, fadeFrom, fadeTo)
	return true
end

-- ---------- 临时测试模式：依次时间驱动渐变演示（TEST 无真实高度，用经过时间作虚拟高度，复用正式渐变链路） ----------
local testJob = nil
local function startAutoSwitch()
	if testJob then return end
	testJob = task.spawn(function()
		-- 关键：先等 workspace.z 及全部素材容器复制到客户端，再做全量预加载。
		-- 模块启动瞬间素材可能还没同步到客户端（workspace 流式复制延迟），
		-- 此时 FindFirstChild 为空 → 预加载空跑；第一轮贴图仍在下载，表现就是"第一轮慢/前几段空白"，
		-- 后面几轮因贴图已缓存所以正常。
		local z
		for _ = 1, 100 do   -- 最多等 10 秒
			z = workspace:FindFirstChild("z")
			if z then
				local allReady = true
				for _, objName in ipairs(TEST_ORDER) do
					if not z:FindFirstChild(objName) then allReady = false break end
				end
				if allReady then break end
			end
			task.wait(0.1)
		end
		if z then
			-- 启动日志：列出 workspace.z 全部素材容器名，便于核对 TEST_ORDER 与素材对应关系
			local names = {}
			for _, c in ipairs(z:GetChildren()) do
				names[#names + 1] = c.Name
			end
			slog("[Skybox TEST] workspace.z 素材清单: " .. table.concat(names, ", "))
			-- 启动循环前一次性预加载全部素材六面贴图（PreloadAsync 阻塞等待下载完成）：
			-- 保证每一段开始贴图已在本地缓存，第一轮就不慢
			for _, objName in ipairs(TEST_ORDER) do
				local container = z:FindFirstChild(objName)
				if container then
					local tex = readTextures(container)
					if tex then
						-- 诊断：打印每个素材六面贴图 ID，便于对照检查失效资源
						local ids = {}
						for _, f in ipairs(SKY_FACES) do
							table.insert(ids, f .. "=" .. tostring(tex[f]))
						end
						slog("[Skybox TEST] 素材 " .. objName .. " 贴图: " .. table.concat(ids, " "))
						preloadTextures(tex)
					else
						slog("[Skybox TEST] 素材 " .. objName .. " 六面读取失败")
					end
				else
					slog("[Skybox TEST] 素材容器不存在: " .. objName)
				end
			end
		else
			slog("[Skybox TEST] 等待 10 秒后 workspace.z 素材仍不可用，跳过预加载")
		end
		while true do
			-- 素材按顺序演示：与正式飞天同原理（复用六面常驻盒渐变链路），TEST 无真实高度输入，
			-- 用"经过时间"作为虚拟高度驱动——switchTo 传非瞬切区间 (0, TEST_INTERVAL) 触发渐变，
			-- 之后每帧按经过时间递增虚拟高度并调用 applyFadeByHeight 推进，TEST_INTERVAL 秒完成一段；
			-- 禁止 switchTo(...,0,0) 硬切：TEST 在发射台直接生效（ensureBox 相机/角色锚点已实现）
			for i = 1, #TEST_ORDER do
				local objName = TEST_ORDER[i]
				local z = workspace:FindFirstChild("z")
				local container = z and z:FindFirstChild(objName)
				if container then
					switchTo(container, objName, 0, TEST_INTERVAL)   -- 非瞬切：渐变区间 0→TEST_INTERVAL（虚拟高度=经过时间）
				else
					slog("[Skybox TEST] 素材不存在: " .. objName)
				end
				-- 时间驱动推进：虚拟高度 = 经过时间（秒），0→TEST_INTERVAL 走完一段渐变（时长即 TEST_INTERVAL）
				local startTime = os.clock()
				local testH = 0
				while testH < TEST_INTERVAL do
					task.wait()
					testH = os.clock() - startTime
					applyFadeByHeight(testH)
				end
			end
		end
	end)
end


-- ==================== 障碍渲染停用优化（天空盒存在期遮挡的盒外障碍不渲染） ====================
-- 背景：天空盒薄板盒半宽随画质档位变化（260~1000，默认 550），盒面不透明时盒外障碍被贴图遮挡、
--       玩家不可见却仍参与渲染（draw call）。
-- 方案：仅当天空盒存在（skyBox ~= nil）且盒面已完全不透明（默认段 imgA 渐显完成）时，
--       按"相对盒心的轴向 AABB"判定盒外并停渲染——任一轴分量 > half+50 停渲染、全部 ≤ half 恢复
--       （余量 50 防边界抖动，阈值随画质档位联动见 obstacleThresholds）。常驻盒方案下天空盒不销毁，恢复渲染由监听回调
--       （settle/deboarded/flying_start → restoreObstacles）统一处理。
--       判据必须用轴向分量而非球面距离：盒心=相机，球面距离会把对角方向盒内障碍
--       （各轴≤550、距离可 >600）误判为盒外藏掉（穿帮），轴向盒外（单轴刚出 550）反而漏藏。
--       Part 没有 CanRender 属性（Studio 报 "CanRender is not a valid member of Part"），改用 Transparency=1 停用渲染：
--       Transparency=1 的部件不进绘制列表，效果等同停渲染；Transparency 是客户端本地可改的复制属性，
--       只影响本机显示、不影响服务端 AABB/Touched 接触检测与碰撞。
-- 云朵护体冲突处理：服务端对 Cloud 命中时设 Transparency=1 并 3 秒后写回原值；客户端恢复渲染时若发现
--       当前值仍为 1（可能正处护体期），则不写、保持透明，等护体结束后下一轮循环自然恢复原值，
--       避免"撞云后云朵提前重新显示"的穿帮。
-- 隐藏阈值与盒半宽联动（盒半宽随画质档位 260~1000 变化）：盒外=任一轴>half+50，盒内=全部≤half
local function obstacleThresholds()
	local half = currentBoxHalf()
	return half + 50, half
end
local OBST_SCAN_INTERVAL = 30 -- 定期重扫新增障碍（飞行中场景基本静态，兜底流式复制晚到/新放置）
local obstParts = {}          -- 收集到的障碍 BasePart 列表
local obstBase = {}           -- 各障碍的基础透明度（扫描时记录，恢复渲染时写回）
local obstScannedAt = 0
local obstJob = nil

-- 与服务端 collectObstacles 一致：递归下钻（BasePart 直接收集；Model 展开全部 BasePart；Folder 只下钻）。
-- 渲染管理只关心可见部件：跳过 Hitbox（透明检测盒），避免无意义遍历。
local function collectObstacleParts(folder, out)
	for _, inst in ipairs(folder:GetChildren()) do
		if inst:IsA("BasePart") then
			if inst.Name ~= "Hitbox" then out[#out + 1] = inst end
		elseif inst:IsA("Model") then
			for _, p in ipairs(inst:GetDescendants()) do
				if p:IsA("BasePart") and p.Name ~= "Hitbox" then out[#out + 1] = p end
			end
		elseif inst:IsA("Folder") then
			collectObstacleParts(inst, out)
		end
	end
end

local function scanObstacles()
	local list = {}
	-- 目录统一：只管理 GeneratedObstacles（Terrain 运行时生成）；旧 Obstacles 仅作模板源不参与渲染管理
	local folder = workspace:FindFirstChild("GeneratedObstacles")
	if folder then collectObstacleParts(folder, list) end
	obstParts = list
	for i = 1, #list do
		local p = list[i]
		obstBase[p] = p.Transparency
	end
end

local function setObstacleRender(v)
	for i = 1, #obstParts do
		local p = obstParts[i]
		if p and p.Parent then
			if v then
				-- 恢复：当前仍透明（可能服务端云朵护体中）则不动，护体结束后由循环自然恢复
				if p.Transparency < 0.999 then
					p.Transparency = obstBase[p] or 0
				end
			else
				p.Transparency = 1
			end
		end
	end
end

-- 恢复全部障碍渲染并停止管理（飞行结束/脱舱回大厅/起飞兜底）
local function restoreObstacles()
	if obstJob then
		task.cancel(obstJob)
		obstJob = nil
	end
	setObstacleRender(true)
end

-- 飞行期间循环：按距离停用/恢复渲染（节流 0.25s，遍历开销可忽略）
local function startObstacleRenderManager()
	if obstJob then return end
	scanObstacles()
	obstScannedAt = 0
	obstJob = task.spawn(function()
		while true do
			task.wait(0.25)
			-- 常驻盒方案：盒子不销毁（无 Lighting 接管），障碍恢复由监听回调统一处理；
			-- 此循环仅在飞行期间管理盒外障碍渲染
			if not skyBox then
				restoreObstacles()
				return
			end
			-- 默认段（0~DEFAULT_REVEAL_END）盒面从透明渐显到不透明：半透明期盒外障碍本可见，不隐藏
			if lastReportedH < DEFAULT_REVEAL_END then
				setObstacleRender(true)
			else
				local cam = workspace.CurrentCamera
				if cam then
					local offV, onV = obstacleThresholds()
					local origin = cam.CFrame.Position
					for i = 1, #obstParts do
						local p = obstParts[i]
						if p and p.Parent then
							local d = p.Position - origin
							local outBox = math.abs(d.X) > offV or math.abs(d.Y) > offV or math.abs(d.Z) > offV
							local inBox = math.abs(d.X) <= onV and math.abs(d.Y) <= onV and math.abs(d.Z) <= onV
							if outBox then
								p.Transparency = 1
							elseif inBox then
								if p.Transparency < 0.999 then
									p.Transparency = obstBase[p] or 0
								end
							end
						end
					end
					obstScannedAt = obstScannedAt + 0.25
					if obstScannedAt >= OBST_SCAN_INTERVAL then
						obstScannedAt = 0
						scanObstacles()
					end
				end
			end
		end
	end)
end

-- ---------- 监听 UI 广播（纯高度驱动渐变） ----------
M.NotifyEvent.OnClientEvent:Connect(function(data)
	-- 临时测试模式：不响应高度广播，由 startAutoSwitch 自动循环
	if TEST_AUTO_SWITCH then return end
	local t = data.type

	-- v75：服务端下发当前世界的天空盒分段 → 替换内置表（多世界适配，不改代码只换配置）
	if t == "init" and type(data.skyboxStages) == "table" and #data.skyboxStages > 0 then
		STAGES = data.skyboxStages
		return
	end

	-- 飞行结束（结算 / 脱舱回大厅）→ 恢复引擎天空；起飞也兜底复位一次
	-- 2026-11-30（用户要求）：settle 不能立即销毁天空盒——火箭还在坠落、相机还跟着，
	-- 等 fallSeconds 坠完再恢复；deboarded 立即恢复。
	if t == "deboarded" then
		lastReportedH = 0
		followRocket = nil
		stopFade()
		currentTextures = nil
		currentObj = nil
		restoreObstacles()
		return
	end
	if t == "settle" then
		settleToken = (settleToken or 0) + 1
		local tok = settleToken
		local fallS = tonumber(data and data.fallSeconds) or 1.8
		task.delay(fallS, function()
			if tok ~= settleToken then return end
			lastReportedH = 0
			followRocket = nil
			stopFade()
			currentTextures = nil
			currentObj = nil
			restoreObstacles()
		end)
		return
	end
	if t == "flying_start" then
		settleToken = (settleToken or 0) + 1
		lastReportedH = 0
		followRocket = nil
		resetSkybox()        -- 起飞兜底：若残留天空贴图先切默认（盒子由后续 hud 在 0~10km 淡入）
		restoreObstacles()
		return
	end
	if t ~= "hud" then return end

	-- 障碍渲染停用优化：临时关闭（用户实测怀疑与"未撞障碍却减速"有关，先关掉排查）。
	-- 隐藏只改客户端 Transparency，理论上不影响服务端 AABB/Touched 碰撞检测；
	-- 此处改为每帧广播兜底恢复全部渲染，不再启动隐藏循环。
	restoreObstacles()
	-- startObstacleRenderManager()

	local h = data.height or 0
	-- 纯高度驱动：先记录最新高度并按当前渐变状态推进一次，再判是否跨段触发新渐变
	lastReportedH = h
	applyFadeByHeight(h)

	local stage = stageForHeight(h)

	-- 默认段：引擎默认天空（Lighting.Sky）非六面体，直接建盒会瞬时覆盖 → 硬切。
	-- 起飞后 0~DEFAULT_REVEAL_END 内建盒，imgA（=默认天空贴图）从全透明随高度渐显到不透明，
	-- 平滑盖住引擎天空；到段末 imgA 已不透明，进入平流1 渐变（imgA 恒不透明兜底）时无缝衔接
	-- 注意：默认段必须放在"同段不重复切换"之前——stage.obj==nil 与初始 currentObj==nil 相等会被提前拦截
	if stage.obj == nil then
		if currentTextures ~= nil then
			resetSkybox()
			return
		end
		if skyBox == nil then
			ensureBox(DEFAULT_TEXTURES, DEFAULT_TEXTURES, 1, 1, false, false, false)
		end
		applyDefaultReveal(h)
		return
	end

	if stage.obj == currentObj then return end   -- 同段不重复切换

	local z = workspace:FindFirstChild("z")
	local container = z and z:FindFirstChild(stage.obj)
	-- 每段两个天空各占 50%：渐变起点 = 段中点（旧天空完整呈现的前半段结束点），渐变完成高度上限 = 段末 fadeTo（下一段 from）。
	--   实际完成高度按真实速度动态伸缩：fadeTo_dyn = min(段末, 段中点 + realSpeedKmS × FADE_TARGET_SECONDS)，
	--   低速段渐变在"段中点→段末"内提前完成（区间窄、推进慢，肉眼可见）、高速段渐变拉到段末为止（区间最宽且不越界），
	--   仍纯高度驱动推进，超过完成高度立即切完（不按时间/速度推进）
	local heightStuds = data.heightStuds or 0
	local scaleStudsPerKm = (h > 0 and heightStuds > 0) and (heightStuds / h) or 100
	local realKmS = (data.realSpeedStuds or 0) / math.max(scaleStudsPerKm, 1)
	local fadeFrom = (stage.from + stage.fadeTo) / 2   -- 段中点：前半段旧天空完整、后半段新天空渐显接管
	local dynFadeTo = math.min(stage.fadeTo, math.max(fadeFrom, fadeFrom + realKmS * FADE_TARGET_SECONDS))
	if container and switchTo(container, stage.obj, fadeFrom, dynFadeTo) then
		-- 渐变切换已触发（高度区间内按比例渐显）
	else
		if warnCount < 5 then
			slog("[RocketIncremental] Skybox 素材未就绪: " .. tostring(stage.obj) .. "（需 6 面贴图 Up/Down/Left/Right/Back/Front）")
			warnCount = warnCount + 1
		end
	end
end)

-- 跟随锚点：RocketVisualEvent（服务端 FireAllClients）kind="start" 携带玩家火箭实例，
-- 盒子锚点从"相机优先"改为"火箭优先"——一上飞机盒子就跟着玩家的火箭（自由视角/相机滞后也不会跟丢）；
-- kind="end" 飞行结束清空；找不到事件则保持相机锚点（功能不受影响）
local function bindRocketFollow()
	local RocketVisualEvent = nil
	local deadline = os.clock() + 10
	while not RocketVisualEvent and os.clock() < deadline do
		RocketVisualEvent = ReplicatedStorage:FindFirstChild("RocketVisualEvent")
		if not RocketVisualEvent then task.wait(0.5) end
	end
	if not RocketVisualEvent then
		slog("[Skybox] 10s 内未找到 RocketVisualEvent：盒子保持相机锚点跟随")
		return
	end
	RocketVisualEvent.OnClientEvent:Connect(function(data)
		if not data or not data.rocket then return end
		if data.kind == "start" then
			followRocket = data.rocket
		elseif data.kind == "end" then
			followRocket = nil
		end
	end)
end
bindRocketFollow()

-- 临时测试模式启动（TEST_AUTO_SWITCH=true 时自动循环切换，便于观察渐变）
if TEST_AUTO_SWITCH then
	task.spawn(startAutoSwitch)
end

return M
