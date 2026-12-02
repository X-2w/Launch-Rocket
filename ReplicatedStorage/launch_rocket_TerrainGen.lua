local DEBUG_TERRAIN = false
local _rawPrint, _rawWarn = print, warn
local function tprint(...) if DEBUG_TERRAIN then _rawPrint(...) end end
local function twarn(...) if DEBUG_TERRAIN then _rawWarn(...) end end
-- ============================================================
-- launch_rocket_TerrainGen  （ModuleScript）
-- 障碍地形生成器（纯逻辑，无 IsServer 依赖）：
--   服务端开房：launch_rocket_Server_Terrain require 本模块后 generate(Config.terrainGen, workspace)
--   编辑器测试：Studio 命令栏（视图→命令栏）粘贴：
--       local gen = assert(loadstring(game.ServerScriptService.launch_rocket_TerrainGen.Source))()
--       local Config = assert(loadstring(game.ServerScriptService.launch_rocket_Config.Source))()
--       gen.generate(Config.terrainGen, workspace)
--     生成到 workspace.GeneratedObstacles；测试完删除该文件夹即可（否则会随保存进工程）。
-- 配置来源：ServerScriptService.launch_rocket_Config.terrainGen（飞书 FuWJOZ）
-- ============================================================
local TerrainGen = {}
-- 解析模板路径（如 Obstacles.Cloud）
local function resolvePath(root, path)
	local node = root
	for part in path:gmatch("[^.]+") do
		node = node:FindFirstChild(part)
		if not node then return nil end
	end
	return node
end
-- FileMesh 固有尺寸表（MeshPart.Size 引擎实测，单位 studs）：id -> 固有尺寸
local MESH_SIZES = {
	["88760425"] = Vector3.new(6.733, 1.856, 3.303),      -- Satellite
	["115983648"] = Vector3.new(21.815, 30.000, 21.815),  -- Hot Air Baloon
	["3270017"] = Vector3.new(1.160, 1.160, 0.160),       -- Ring prop
	["10207677"] = Vector3.new(4.970, 19.447, 4.970),     -- Artillery Shell wing
	["1091603"] = Vector3.new(1.477, 1.294, 1.477),       -- Lampshade handle
	["18430887"] = Vector3.new(0.780, 0.780, 0.047),      -- AirPlane main (文件解析×0.5 校准)
}
-- 单部件视觉尺寸：MeshPart 读 Size；FileMesh 用固有尺寸表×Scale；其他 SpecialMesh 保持 Size×Scale
local function visualSizeOf(o)
	if o:IsA("MeshPart") then
		return o.Size
	end
	if o:IsA("BasePart") then
		local m = o:FindFirstChildOfClass("SpecialMesh")
		if m then
			if m.MeshType == Enum.MeshType.FileMesh and m.MeshId ~= "" then
				local id = m.MeshId:match("(%d+)")
				local base = id and MESH_SIZES[id]
				if base then
					return base * m.Scale
				end
			end
			return o.Size * m.Scale
		end
		return o.Size
	end
	return Vector3.new(0, 0, 0)
end
local function scalePart(p, k)
	if p:IsA("BasePart") then
		local m = p:FindFirstChildOfClass("SpecialMesh")
		if m then
			m.Scale = m.Scale * k
		else
			p.Size = p.Size * k
		end
	end
end
local function scaleObj(ob, k)
	scalePart(ob, k)
	for _, d in ipairs(ob:GetDescendants()) do
		scalePart(d, k)
	end
end
-- 局部视觉包围盒（相对根 CFrame 的 AABB）
local function getLocalVisualBox(ob)
	local pivot = ob:IsA("Model") and ob:GetPivot() or ob.CFrame
	local minV = Vector3.new(math.huge, math.huge, math.huge)
	local maxV = Vector3.new(-math.huge, -math.huge, -math.huge)
	local function consider(o)
		local size = visualSizeOf(o)
		if size.Magnitude < 0.001 then return end
		local m = o:FindFirstChildOfClass("SpecialMesh")
		local offset = m and m.Offset or Vector3.new(0, 0, 0)
		local localCF = pivot:Inverse() * o.CFrame
		local half = size / 2
		local corners = {
			localCF * (offset + Vector3.new(-half.X, -half.Y, -half.Z)),
			localCF * (offset + Vector3.new( half.X, -half.Y, -half.Z)),
			localCF * (offset + Vector3.new(-half.X,  half.Y, -half.Z)),
			localCF * (offset + Vector3.new( half.X,  half.Y, -half.Z)),
			localCF * (offset + Vector3.new(-half.X, -half.Y,  half.Z)),
			localCF * (offset + Vector3.new( half.X, -half.Y,  half.Z)),
			localCF * (offset + Vector3.new(-half.X,  half.Y,  half.Z)),
			localCF * (offset + Vector3.new( half.X,  half.Y,  half.Z)),
		}
		for _, c in ipairs(corners) do
			minV = Vector3.new(math.min(minV.X, c.X), math.min(minV.Y, c.Y), math.min(minV.Z, c.Z))
			maxV = Vector3.new(math.max(maxV.X, c.X), math.max(maxV.Y, c.Y), math.max(maxV.Z, c.Z))
		end
	end
	local function scan(o)
		consider(o)
		for _, c in ipairs(o:GetChildren()) do scan(c) end
	end
	scan(ob)
	return (minV + maxV) / 2, maxV - minV
end
-- 缩放后局部视觉盒（不实际缩放实例）：scalePart 只缩放 mesh.Scale/Size，SpecialMesh.Offset 与部件 CFrame 不变，
-- 因此缩放后视觉盒中心 ~= tpl.center*k（带 offset 模型偏差大），须按 offset 不变、half 乘 k 重算角落点。
local function getScaledVisualBox(ob, k)
	local pivot = ob:IsA("Model") and ob:GetPivot() or ob.CFrame
	local minV = Vector3.new(math.huge, math.huge, math.huge)
	local maxV = Vector3.new(-math.huge, -math.huge, -math.huge)
	local function consider(o)
		local size = visualSizeOf(o)
		if size.Magnitude < 0.001 then return end
		local m = o:FindFirstChildOfClass("SpecialMesh")
		local offset = m and m.Offset or Vector3.new(0, 0, 0)
		local localCF = pivot:Inverse() * o.CFrame
		local half = size * k / 2
		local corners = {
			localCF * (offset + Vector3.new(-half.X, -half.Y, -half.Z)),
			localCF * (offset + Vector3.new( half.X, -half.Y, -half.Z)),
			localCF * (offset + Vector3.new(-half.X,  half.Y, -half.Z)),
			localCF * (offset + Vector3.new( half.X,  half.Y, -half.Z)),
			localCF * (offset + Vector3.new(-half.X, -half.Y,  half.Z)),
			localCF * (offset + Vector3.new( half.X, -half.Y,  half.Z)),
			localCF * (offset + Vector3.new(-half.X,  half.Y,  half.Z)),
			localCF * (offset + Vector3.new( half.X,  half.Y,  half.Z)),
		}
		for _, c in ipairs(corners) do
			minV = Vector3.new(math.min(minV.X, c.X), math.min(minV.Y, c.Y), math.min(minV.Z, c.Z))
			maxV = Vector3.new(math.max(maxV.X, c.X), math.max(maxV.Y, c.Y), math.max(maxV.Z, c.Z))
		end
	end
	local function scan(o)
		consider(o)
		for _, c in ipairs(o:GetChildren()) do scan(c) end
	end
	scan(ob)
	return (minV + maxV) / 2, maxV - minV
end
-- 一次性生成障碍地形：cfg=Config.terrainGen（bands/tryTimes），root=workspace
function TerrainGen.generate(cfg, root, scaleStudsPerKm)
	local SCALE = scaleStudsPerKm or 50   -- yMin/yMax 单位 km，×SCALE 转 studs 摆放（映射统一调用 Config.scaleStudsPerKm）
	local bands = cfg and cfg.bands or {}
	if #bands == 0 then
		twarn("[Terrain] Config.terrainGen 为空，跳过生成")
		return
	end
	local TRY_TIMES = cfg.tryTimes or 40
	-- 收集有效模板（weight 比例权重；兼容旧 count 字段）
	local templates = {}
	for _, b in ipairs(bands) do
		if b.template and b.template ~= "" and (b.weight or b.count or 0) > 0 then
			local tplRoot = resolvePath(root, b.template)
			if tplRoot then
				local tplCenter, tplSize = getLocalVisualBox(tplRoot)
				local tplSpan = math.max(tplSize.X, tplSize.Y, tplSize.Z)
				table.insert(templates, {
					root = tplRoot,
					name = tplRoot.Name,
					weight = b.weight or b.count or 1,
					yMin = b.yMin,
					yMax = b.yMax,
					kMin = b.kMin or 1,
					kMax = b.kMax or 1,
					gapFactor = b.gap or 10,
					rMin = b.rMin or 50,
					rMax = b.rMax or 52,
					hb = b.hb or -3,
					span = tplSpan,
					center = tplCenter,
				})
			else
				twarn("[Terrain] 模板不存在，已跳过：" .. b.template)
			end
		end
	end
	if #templates == 0 then
		twarn("[Terrain] 没有有效模板，跳过生成")
		return
	end
	-- 按 高度带×半径环 分组：同组共享圆柱带容量，组内按 weight 比例分配数量
	local FILL_RATE = cfg.fillRate or 0.6
	local groups = {}
	local groupOrder = {}
	local function groupKey(tpl)
		return tpl.yMin .. "_" .. tpl.yMax .. "_" .. tpl.rMin .. "_" .. tpl.rMax
	end
	for _, tpl in ipairs(templates) do
		local key = groupKey(tpl)
		local g = groups[key]
		if not g then
			g = {
				yMin = tpl.yMin, yMax = tpl.yMax,
				rMin = tpl.rMin, rMax = tpl.rMax,
				templates = {}, counts = {},
				sumWeight = 0, kSum = 0, gapSum = 0, spanSum = 0, planned = 0,
				placed = {},
			}
			groups[key] = g
			table.insert(groupOrder, g)
		end
		g.templates[#g.templates + 1] = tpl
		g.sumWeight = g.sumWeight + tpl.weight
		g.kSum = g.kSum + (tpl.kMin + tpl.kMax) / 2
		g.gapSum = g.gapSum + tpl.gapFactor
		g.spanSum = g.spanSum + tpl.span
	end
	local plannedTotal = 0
	for _, g in ipairs(groupOrder) do
		local rBar = (g.rMin + g.rMax) / 2
		local H = math.max(g.yMax - g.yMin, 1) * SCALE   -- yMin/yMax 为 km，×SCALE 得 studs 带高
		local kBar = g.kSum / #g.templates
		local gapBar = g.gapSum / #g.templates
		local spanBar = g.spanSum / #g.templates
		local d = math.max(gapBar + spanBar, 1)            -- 单障占位直径（最近点判定：中心距≈gap+跨度）
		local area = 2 * math.pi * rBar * H       -- 圆柱带侧面积
		-- 特点层（极密 gap<15 或 大半径装饰 rMin>100）：weight 即数量，原样保留
		-- 2026-11-12：cfg.useCount = true 时所有带按 weight 当数量（不再按面积算）
		local skipSpacing = gapBar < 15 or g.rMin > 100
		local countMode = (cfg.useCount == true) or skipSpacing
		g.isSpecial = skipSpacing
		local N = countMode and g.sumWeight or math.max(math.floor(area / (d * d) * FILL_RATE), 1)
		g.planned = N
		-- largest remainder 分配
		local floorSum = 0
		local rems = {}
		for i, tpl in ipairs(g.templates) do
			local exact = N * tpl.weight / g.sumWeight
			local c = math.floor(exact)
			g.counts[tpl] = c
			floorSum = floorSum + c
			rems[i] = { idx = i, frac = exact - c }
		end
		table.sort(rems, function(a, b) return a.frac > b.frac end)
		for i = 1, math.min(N - floorSum, #rems) do
			g.counts[g.templates[rems[i].idx]] = g.counts[g.templates[rems[i].idx]] + 1
		end
		plannedTotal = plannedTotal + N
	end
	tprint("[Terrain] 可用模板：", #templates, "，按容量计划总量：", plannedTotal)
	-- 生成目标文件夹（重复运行自动清理旧目录；服务端运行时存在不保存，编辑器测试保存前需手动删除）
	local genFolder = root:FindFirstChild("GeneratedObstacles")
	if genFolder then
		genFolder:Destroy()
	end
	genFolder = Instance.new("Folder")
	genFolder.Name = "GeneratedObstacles"
	genFolder.Parent = root
	local counts = {}
	local seq = 0
	local placedTotal = 0
	local frameStart = os.clock()
	-- 跨组共享排斥列表（isSpecial 装饰组不参与）：不同 band 障碍互斥，否则重叠/贴脸
	local allPlaced = {}
	-- 组内模板打乱：避免固定顺序导致先放类型占满位置、后放类型被挤掉
	local function shuffleList(t)
		for i = #t, 2, -1 do
			local j = math.random(i)
			t[i], t[j] = t[j], t[i]
		end
		return t
	end
	for _, g in ipairs(groupOrder) do
		local order = shuffleList({ table.unpack(g.templates) })
		local maxC = 0
		for _, tpl in ipairs(order) do
			if g.counts[tpl] > maxC then maxC = g.counts[tpl] end
		end
		-- 轮转放置：每模板一次放一个，多轮循环，避免某类型先占满空间把别的挤出
		for rnd = 1, maxC do
			for _, tpl in ipairs(order) do
				if g.counts[tpl] >= rnd then
					seq = seq + 1
			local ob = tpl.root:Clone()
			-- 命名带模板类型前缀（Gen_模板名_序号）：服务端检测按目录+名字前缀区分软硬/云朵护体
			ob.Name = "Gen_" .. tpl.name .. "_" .. seq
			-- 所有部件物理碰撞全关，撞击由 AABB 代码检测
			local function walk(o)
				if o:IsA("BasePart") then
					o.Anchored = true
					o.CanCollide = false
					o.CanTouch = false
					o.CanQuery = false
					o.Massless = true
					o.CastShadow = false
				end
				if o:IsA("Light") then
					o.Enabled = false
				end
				for _, c in ipairs(o:GetChildren()) do walk(c) end
			end
			walk(ob)
			-- 找位置：三维距离小于最小间距则重抽
			local x, z, y, r, k, rotY, offR, spanReal
			local ok = false
			for _ = 1, TRY_TIMES do
				if tpl.rMin == tpl.rMax then
					r = tpl.rMin
				else
					r = tpl.rMin + math.random() * (tpl.rMax - tpl.rMin)
				end
				k = tpl.kMin + math.random() * (tpl.kMax - tpl.kMin)
				local theta = math.random() * math.pi * 2
				x, z = math.cos(theta) * r, math.sin(theta) * r
			y = (tpl.yMin + math.random() * (tpl.yMax - tpl.yMin)) * SCALE   -- km→studs
				rotY = math.random() * math.pi * 2
				local pos3 = Vector3.new(x, y, z)
				-- 障碍实际中心 = pivot + 旋转后的局部视觉盒中心偏移（避免 pivot 偏移导致判定失真）
				local lcR, lsR = getScaledVisualBox(ob, k)
				spanReal = math.max(lsR.X, lsR.Y, lsR.Z)
				offR = Vector3.new(lcR.X * math.cos(rotY) + lcR.Z * math.sin(rotY), lcR.Y, -lcR.X * math.sin(rotY) + lcR.Z * math.cos(rotY))
local c3 = pos3 + offR
				ok = true
				for _, p in ipairs(allPlaced) do
					local gap = (p.gapFactor + tpl.gapFactor) / 2
					-- Y 粗筛：高度差超出半径+间隙即不相交，跳过精确计算提速
					if math.abs(c3.Y - p.cy) <= (p.span / 2 + spanReal / 2 + gap + 10) then
						local d3 = (c3 - Vector3.new(p.cx, p.cy, p.cz)).Magnitude
						local clearance = d3 - (p.span + spanReal) / 2
						if (not g.isSpecial) and clearance < gap then
							ok = false
							break
						end
					end
				end
				if ok then break end
			end
			if not ok then
				ob:Destroy()
				continue
			end
			-- 记录真实缩放视觉盒中心与跨度（与判定一致）
			
			local cFinal = Vector3.new(x, y, z) + offR
			if not g.isSpecial then
				table.insert(allPlaced, { cx = cFinal.X, cy = cFinal.Y, cz = cFinal.Z, k = k, gapFactor = tpl.gapFactor, span = spanReal })
			end
			scaleObj(ob, k)
			local newCF = CFrame.new(x, y, z) * CFrame.Angles(0, rotY, 0)
			if ob:IsA("Model") then
				ob:PivotTo(newCF)
			else
				-- v42 修复（云朵/陨石永远撞不到的根因）：非 Model 根（MeshPart）直接写 ob.CFrame
				-- 只移动本体，子级 Hitbox 留在模板原位（实测模型在 y=318，Hitbox 却在 y=4.5 地面），
				-- 检测盒全部堆在地面 → 空中永远不命中。改为按同一 delta 变换所有零件，保留相对偏移。
				-- 注意：GetDescendants() 不含根自身，必须先把根摆到 newCF，再用旧→新的 delta 变换子级
				local deltaCF = newCF * ob.CFrame:Inverse()
				ob.CFrame = newCF
				for _, d in ipairs(ob:GetDescendants()) do
					if d:IsA("BasePart") then
						d.CFrame = deltaCF * d.CFrame
					end
				end
			end
		-- v40：模板自带 Hitbox*（多碰撞箱）时跳过默认整模盒，避免双盒叠加；检测端按 Hitbox* 前缀收集多盒
		local ownHitboxes = false
		for _, d in ipairs(ob:GetDescendants()) do
			if d:IsA("BasePart") and d.Name:sub(1, 6) == "Hitbox" then ownHitboxes = true break end
		end
		if not ownHitboxes then
		-- Hitbox：局部视觉盒 + 继承旋转 CFrame；碰撞全关（服务端 AABB 检测用权威盒）
		local lCenter, lSize = getLocalVisualBox(ob)
		local hb = Instance.new("Part")
		hb.Name = "Hitbox"
		hb.Anchored = true
		hb.Transparency = 1
		hb.CanCollide = false
		hb.CanTouch = false
		hb.CanQuery = false
		hb.Massless = true
		hb.CastShadow = false
		hb.Size = lSize + Vector3.new(tpl.hb * 2, tpl.hb * 2, tpl.hb * 2)
		-- 小模型保护：缩小余量不能把轴吃成 0，至少保留视觉的 70% 且不小于 0.5
		local function padAxis(v, hb)
			local s = v + hb * 2
			if s < 0.5 then s = math.max(v * 0.7, 0.5) end
			return s
		end
		hb.Size = Vector3.new(padAxis(lSize.X, tpl.hb or 0), padAxis(lSize.Y, tpl.hb or 0), padAxis(lSize.Z, tpl.hb or 0))
		hb.CFrame = newCF * CFrame.new(lCenter)
		hb.Parent = ob
		end
		ob.Parent = genFolder
			placedTotal = placedTotal + 1
			counts[tpl.name] = (counts[tpl.name] or 0) + 1
					-- 每批让出主线程，避免卡住开房流程
					if os.clock() - frameStart > 0.004 then
						task.wait()
						frameStart = os.clock()
					end
				end
			end
		end
	end
	tprint("[Terrain] 生成完毕，实际放置：", placedTotal, "个")
	for name, n in pairs(counts) do
		tprint("  种类 " .. name .. "：" .. n .. " 个")
	end
end
return TerrainGen