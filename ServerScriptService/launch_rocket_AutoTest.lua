-- ============================================================
-- launch_rocket_AutoTest  （ModuleScript，ServerScriptService）
-- 2026-11-12 世界1：公式对表 + 障碍几何统计（auto 直飞，不躲）
-- 按“每局真实配置”锁型号/推力/燃料/等级：命中体积随视觉档缩放，速度按该局公式。
-- 用法：
--   local T = require(game.ServerScriptService.launch_rocket_AutoTest)
--   T.checkConfig() / T.checkHeights() / T.runStage(2,200,1000) / T.runAll(200,1000)
-- ============================================================
local Config = require(script.Parent.launch_rocket_Config)
local TerrainGen = require(script.Parent.launch_rocket_TerrainGen)

local T = {}
local SCALE = Config.scaleStudsPerKm or 50
local COOLDOWN = 0.3
local HIT_WINDOW = 1.2
local PATH_R = 51
local BANDS = { {0,20}, {20,48}, {48,110}, {110,220}, {220,400} }
local BOUNDS = {20, 48, 110, 220, 400}
local ROUND_RANGE = { {1,4}, {5,11}, {12,23}, {24,39}, {40,57} }
local TARGET_HITS = {0.30, 0.257, 0.25, 0.225, 0.233}
local TARGET_LOSS = {0.50, 0.69, 0.92, 1.38, 2.22}

local TIER  = {1,2,2,3,3,4,4,4,4,4,5,5,5,6,6,6,7,7,7,7,7,7,7,8,8,8,8,8,9,9,9,9,9,9,9,9,9,9,9,9,9,9,9,9,9,9,9,9,10,10,10,10,10,10,10,10,10}
local FUEL  = {1,1,2,2,2,2,2,2,3,3,3,3,3,3,3,3,3,3,4,4,4,4,4,4,4,5,5,5,5,5,6,6,6,6,6,6,6,6,6,7,7,7,7,7,7,7,7,7,7,7,7,7,7,7,7,7,7}
local LEVEL = {1,2,2,2,2,2,3,3,3,4,4,4,4,4,4,5,5,5,5,5,5,6,6,6,6,6,6,7,7,7,7,7,8,8,8,8,8,9,9,9,9,9,9,9,9,9,1,5,6,6,7,8,9,9,9,9,10}
local EXPECT_H = {3.55,7.15,12.72,20.5,20.5,26.77,28.38,28.38,35.91,38.07,44.84,44.84,44.84,51.55,51.55,54.64,64.45,64.45,80.38,80.38,80.38,93.32,93.32,119.48,119.48,135.74,135.74,138.59,145.41,145.41,160.44,160.44,164.39,164.39,164.39,164.39,164.39,168.57,168.57,185.35,185.35,185.35,185.35,185.35,185.35,185.35,153.96,167.83,238.23,238.23,246.46,255.18,264.42,264.42,264.42,264.42,274.22}

local function modelOf(tier)
  return (Config.rocketModelByThrust and Config.rocketModelByThrust[tier]) or 1
end

local function heightOf(tier, fuel, level, tOverride)
  local thr = Config.rocketThrust[tier]
  local T0 = tOverride or Config.fuelTime[fuel]
  local mult = Config.levelMult[level] or 1
  local eff = thr * mult * 1.1
  local vMax = eff * T0
  local GATE = Config.gateSpeed / SCALE
  local mc = Config.modelCurves and Config.modelCurves[modelOf(tier)]
  local a = (mc and mc.a) or 2.5
  local d = (mc and mc.d) or 0.8
  local pa = (mc and mc.pa) or 0.4
  local pd = (mc and mc.pd) or 0.25
  local c = (mc and mc.c) or 1.1
  if vMax > GATE then
    local kv = vMax - GATE
    local sv = 1
    if kv < 2 then
      local x = math.clamp(kv / 2, 0, 1)
      sv = x * x * (3 - 2 * x)
    end
    local t0 = (1 - pa * sv) * T0
    local ta = pa * T0 * sv
    local Td = c * T0
    local th = Td * pd * sv
    local tl = Td - th
    return GATE * t0 / (a + 1) + ta * (GATE + kv / 2) + th * (vMax - kv / 2) + tl * GATE / (d + 1)
  end
  return eff * T0 * T0 * (1 / (a + 1) + c / (d + 1))
end

-- 视觉档缩放（与 Server_Scene.visualScaleForLevels 同公式）
local function easeLevel(level, n)
  if n <= 1 then return 1 end
  local mn = (Config.rocketVisual and Config.rocketVisual.minScale) or 0.5
  local p = (Config.rocketVisual and Config.rocketVisual.curvePower) or 2
  local t = (math.max(1, math.min(level, n)) - 1) / (n - 1)
  return mn + (1 - mn) * (1 - (1 - t) ^ p)
end
local function visualScale(tier, fuel)
  local nT = (Config.rocketVisual and Config.rocketVisual.thrustLevels) or 10
  local nF = (Config.rocketVisual and Config.rocketVisual.fuelLevels) or 7
  local base = (Config.rocketVisual and Config.rocketVisual.base) or 1
  return base * (easeLevel(tier, nT) + easeLevel(fuel, nF)) * 0.5
end

-- 满档模型横向半径（ServerStorage 模板实测）
local BASE_R = {}
do
  local names = { [1] = "Rocket1_STS", [2] = "Rocket2_SLS" }
  for m, nm in pairs(names) do
    local t = game.ServerStorage:FindFirstChild(nm)
    if t then
      local ok, cf, size = pcall(function() return t:GetBoundingBox() end)
      if ok and size then BASE_R[m] = math.max(size.X, size.Z) * 0.5 end
    end
    BASE_R[m] = BASE_R[m] or (m == 1 and 7.3 or 5.2)
  end
end

local function roundRadius(tier, fuel)
  return (BASE_R[modelOf(tier)] or 5) * visualScale(tier, fuel)
end
local function roundAvgV(tier, fuel, level)
  local h = heightOf(tier, fuel, level)
  local T0 = Config.fuelTime[fuel]
  local mc = Config.modelCurves and Config.modelCurves[modelOf(tier)]
  local c = (mc and mc.c) or 1.1
  return h / (T0 * (1 + c))
end

function T.checkConfig()
  local ok = true
  local function eq(name, got, want)
    if got ~= want then
      ok = false
      print(string.format("[AT-CFG] %s got=%s want=%s FAIL", name, tostring(got), tostring(want)))
    end
  end
  eq("thrustN", #Config.rocketThrust, 10)
  eq("thrust10", Config.rocketThrust[10], 1.761)
  eq("price10", Config.rocketPrice[10], 900)
  eq("fuelPrice7", Config.fuelPrice[7], 1500)
  eq("maxLevel", Config.maxLevel, 10)
  eq("exp10", Config.levelExp[10], 6711.54)
  eq("cloud", Config.obstacleTypes.Cloud, "hard")
  eq("rebirthLevel", Config.rebirth.requireLevel[1], 10)
  eq("bands", #Config.terrainGen.bands, 89)
  print(ok and "[AT-CFG] PASS" or "[AT-CFG] FAIL")
  return ok
end

function T.checkHeights()
  local bad = 0
  for i = 1, 57 do
    local h = heightOf(TIER[i], FUEL[i], LEVEL[i])
    if math.abs(h - EXPECT_H[i]) > 0.05 then
      bad = bad + 1
      if bad <= 10 then
        print(string.format("[AT-H] round=%d got=%.2f want=%.2f FAIL", i, h, EXPECT_H[i]))
      end
    end
  end
  print(string.format("[AT-H] %d/57 PASS", 57 - bad))
  return bad == 0
end

-- ==================== 障碍几何 + 飞行积分（按演示 V3 的事件模型） ====================
local function ensureTerrain(seed)
  math.randomseed(seed or 12345)
  local ok, err = pcall(function() TerrainGen.generate(Config.terrainGen, workspace, SCALE) end)
  if not ok then warn("[AT] terrain generate failed: " .. tostring(err)) return false end
  return true
end

local function boxesOf(ob)
  local out = {}
  for _, d in ipairs(ob:GetDescendants()) do
    if d:IsA("BasePart") and d.Name:sub(1, 6) == "Hitbox" then
      out[#out + 1] = { c = d.Position, s = d.Size }
    end
  end
  if #out == 0 then
    local ok, cf, size = pcall(function() return ob:GetBoundingBox() end)
    if ok and cf then out[1] = { c = cf.Position, s = size } end
  end
  return out
end

local function distXZ(px, pz, c, s)
  local dx = math.max(0, math.abs(px - c.X) - s.X * 0.5)
  local dz = math.max(0, math.abs(pz - c.Z) - s.Z * 0.5)
  return math.sqrt(dx * dx + dz * dz)
end

local function isNearBoundary(yKm)
  for _, b in ipairs(BOUNDS) do
    if math.abs(yKm - b) <= 1.0 then return true end
  end
  return false
end

local function newHp(model)
  local arr = (Config.stageMaxHitsByModel and Config.stageMaxHitsByModel[model]) or { 2, 2 }
  return { arr = arr, idx = 1, hits = 0, total = #arr + 1, model = model }
end

local function slowPct(hpState)
  local remaining = math.max(1, math.min(4, hpState.total - (hpState.idx - 1)))
  local factors = Config.obstacleSlowFactorByModel and Config.obstacleSlowFactorByModel[hpState.model or 1]
  local factor = (factors and factors[remaining]) or 1
  local pct = (Config.obstacleSlowPct or 0.15) * factor
  local cl = Config.obstacleSlowClamp or { min = 0.03, max = 0.15 }
  return math.clamp(pct, cl.min, cl.max)
end

local function collectBand(stage)
  local folder = workspace:FindFirstChild("GeneratedObstacles")
  if not folder then return {}, {} end
  local lo, hi = BANDS[stage][1], BANDS[stage][2]
  local band, traps = {}, {}
  for _, ob in ipairs(folder:GetChildren()) do
    for _, b in ipairs(boxesOf(ob)) do
      local yKm = b.c.Y / SCALE
      if yKm >= lo and yKm <= hi then
        local item = { y = b.c.Y, c = b.c, s = b.s, name = ob.Name }
        if isNearBoundary(yKm) then traps[#traps + 1] = item else band[#band + 1] = item end
      end
    end
  end
  table.sort(band, function(a, b) return a.y < b.y end)
  return band, traps
end

local function sceneOf(tier, fuel, level)
  local thr = Config.rocketThrust[tier]
  local T0 = Config.fuelTime[fuel]
  local eff = thr * (Config.levelMult[level] or 1) * 1.1
  local vMax = eff * T0
  local GATE = Config.gateSpeed / SCALE
  local mc = Config.modelCurves[modelOf(tier)]
  local a, d, pa, pd, c = mc.a, mc.d, mc.pa, mc.pd, mc.c
  local isLow = vMax <= GATE
  local sv = 0
  if not isLow then
    local kv = vMax - GATE
    sv = 1
    if kv < 2 then local x = math.clamp(kv / 2, 0, 1); sv = x * x * (3 - 2 * x) end
  end
  return {
    vMax = vMax, GATE = GATE, a = a, d = d, T = T0,
    t0 = (1 - pa * sv) * T0, tauHa = pa * T0 * sv,
    Tdec = c * T0, tauHd = c * T0 * pd * sv, tauL = c * T0 * (1 - pd * sv),
    isLow = isLow,
  }
end

local function hitHeightsFor(theta, band, radius)
  local px = math.cos(theta) * PATH_R
  local pz = math.sin(theta) * PATH_R
  local hs = {}
  for _, ob in ipairs(band) do
    if distXZ(px, pz, ob.c, ob.s) <= radius then
      hs[#hs + 1] = ob.y / SCALE
    end
  end
  table.sort(hs)
  return hs
end

-- 按演示 V3：撞击瞬时扣当前速度的 pct，之后按当前时间所在段继续推进；速度 deficit 留到飞行结束
local function simulate(sc, heightsKm, tier)
  local dt = 0.01
  local t, v, h = 0, 0, 0
  local phase = "accel"
  local hp = newHp(modelOf(tier))
  local hits, lastHitT = 0, -1e9
  local idx = 1
  local endT = sc.T + sc.Tdec + 1
  while t < endT do
    local aKm
    if phase == "accel" then
      local vFirst = sc.isLow and (sc.vMax * (dt / sc.T) ^ sc.a) or (sc.GATE * (dt / math.max(sc.t0, 1e-6)) ^ sc.a)
      if v < vFirst then
        v = vFirst
        aKm = vFirst / dt
      elseif sc.isLow then
        aKm = (sc.a / sc.T) * (sc.vMax ^ (1 / sc.a)) * (v ^ (1 - 1 / sc.a))
      elseif v < sc.GATE then
        aKm = (sc.a / math.max(sc.t0, 1e-6)) * (sc.GATE ^ (1 / sc.a)) * (v ^ (1 - 1 / sc.a))
      else
        aKm = (sc.vMax - sc.GATE) / math.max(sc.tauHa, 1e-6)
      end
      v = math.min(sc.vMax, math.max(0, v + aKm * dt))
    else
      if sc.isLow then
        aKm = v > 1e-6 and -(sc.d / math.max(sc.Tdec, 1e-6)) * (sc.vMax ^ (1 / sc.d)) * (v ^ (1 - 1 / sc.d)) or 0
      elseif v > sc.GATE then
        aKm = -(sc.vMax - sc.GATE) / math.max(sc.tauHd, 1e-6)
      else
        aKm = v > 1e-6 and -(sc.d / math.max(sc.tauL, 1e-6)) * (sc.GATE ^ (1 / sc.d)) * (v ^ (1 - 1 / sc.d)) or 0
      end
      v = math.max(0, v + aKm * dt)
    end
    h = h + v * dt
    t = t + dt
    if phase == "accel" and t >= sc.T then phase = "decel" end
    while idx <= #heightsKm and heightsKm[idx] <= h do
      if t - lastHitT >= COOLDOWN then
        hits = hits + 1
        v = v * (1 - slowPct(hp))
        lastHitT = t
        hp.hits = hp.hits + 1
        if hp.idx < hp.total and hp.hits >= hp.arr[hp.idx] then
          hp.idx = hp.idx + 1
          hp.hits = 0
        end
      end
      idx = idx + 1
    end
    if phase == "decel" and v <= 1e-4 and t > sc.T + 0.2 then break end
  end
  return h, hits
end

function T.runStage(stage, n, seed0)
  -- 2026-11-13：testRun 实测时不要跑 AutoTest（ensureTerrain 会重建世界地形，覆盖测试障碍）
  if Config.testRun and Config.testRun.enabled then
    warn("[AT] testRun 实测模式开启：AutoTest 会重建地形，已跳过")
    return false
  end
  n = n or 200
  seed0 = seed0 or 1000
  if not BANDS[stage] then return false end
  ensureTerrain(seed0)
  local band, traps = collectBand(stage)
  local a, b = ROUND_RANGE[stage][1], ROUND_RANGE[stage][2]
  local rounds = b - a + 1
  local per = math.max(1, math.floor(n / rounds))
  print(string.format("[AT] stage=%d obstacles=%d traps=%d rounds=%d perRound=%d", stage, #band, #traps, rounds, per))
  local sumHits, sumLoss, sumTrap = 0, 0, 0
  local cnt = 0
  for r = a, b do
    local tier, fuel, level = TIER[r], FUEL[r], LEVEL[r]
    local radius = roundRadius(tier, fuel)
    local sc = sceneOf(tier, fuel, level)
    local h0 = heightOf(tier, fuel, level)
    local rh, rl, rt = 0, 0, 0
    for i = 1, per do
      local theta = (i - 1) / per * math.pi * 2 + (seed0 + r) * 0.01
      local hs = hitHeightsFor(theta, band, radius)
      local hF, hits = simulate(sc, hs, tier)
      rh = rh + hits
      rl = rl + math.max(0, h0 - hF)
      local px = math.cos(theta) * PATH_R
      local pz = math.sin(theta) * PATH_R
      local tc = 0
      for _, ob in ipairs(traps) do
        if distXZ(px, pz, ob.c, ob.s) <= radius then tc = tc + 1 end
      end
      rt = rt + tc
    end
    rh = rh / per; rl = rl / per; rt = rt / per
    print(string.format("[AT-R] stage=%d round=%d tier=%d fuel=%d L%d radius=%.1f hits=%.2f loss=%.2f trap=%.2f", stage, r, tier, fuel, level, radius, rh, rl, rt))
    sumHits = sumHits + rh; sumLoss = sumLoss + rl; sumTrap = sumTrap + rt; cnt = cnt + 1
  end
  local mHits = sumHits / cnt
  local mLoss = sumLoss / cnt
  local mTrap = sumTrap / cnt
  local th, tl = TARGET_HITS[stage], TARGET_LOSS[stage]
  local okHits = (mHits >= th) and (mHits <= th * 8)
  local okLoss = (mLoss >= tl * 0.5) and (mLoss <= tl * 8)
  print(string.format("[AT-SUM] stage=%d n=%d hits=%.2f design=%.2f band=[%.2f,%.2f] %s", stage, n, mHits, th, th, th * 8, okHits and "PASS" or "FAIL"))
  print(string.format("[AT-SUM] stage=%d n=%d loss=%.2f design=%.2f band=[%.2f,%.2f] %s", stage, n, mLoss, tl, tl * 0.5, tl * 8, okLoss and "PASS" or "FAIL"))
  print(string.format("[AT-SUM] stage=%d n=%d trap=%.2f", stage, n, mTrap))
  if not okHits then print(string.format("[AT-FAIL] stage=%d metric=hits got=%.2f want=%.2f", stage, mHits, th)) end
  if not okLoss then print(string.format("[AT-FAIL] stage=%d metric=loss got=%.2f want=%.2f", stage, mLoss, tl)) end
  return okHits and okLoss
end

function T.runAll(n, seed0)
  local allOk = true
  for stage = 1, 5 do
    if not T.runStage(stage, n, seed0) then allOk = false end
  end
  print("[AT-ALL] " .. (allOk and "PASS" or "FAIL"))
  return allOk
end

return T
