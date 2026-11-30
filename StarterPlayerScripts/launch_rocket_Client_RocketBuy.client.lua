-- ============================================================
-- launch_rocket_Client_RocketBuy.lua （LocalScript）
-- 机库/背景机库火箭的购买提示由服务端创建（ProximityPrompt，价格写在 ObjectText）；
-- 客户端只按“是否自己的/是否已拥有/是否靠近”切换 Enabled。
-- 距离用“到火箭最近零件的距离”，不用几何中心（大火箭中心太高）。
-- ============================================================
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local player = Players.LocalPlayer
local NotifyEvent = ReplicatedStorage:WaitForChild("NotifyEvent")

local owned = { [1] = true }
NotifyEvent.OnClientEvent:Connect(function(data)
	if data and data.type == "init" and type(data.ownedRockets) == "table" then
		local s = {}
		for k in pairs(data.ownedRockets) do
			local n = tonumber(k) or k
			s[n] = true
		end
		owned = s
	end
end)

local BUY_DISTANCE = 16
local function playerRoot()
	local c = player.Character
	return c and c:FindFirstChild("HumanoidRootPart")
end

local function nearEnough(rk, root)
	local best = math.huge
	for _, d in ipairs(rk:GetDescendants()) do
		if d:IsA("BasePart") then
			local dd = (d.Position - root.Position).Magnitude
			if dd < best then best = dd end
		end
	end
	return best <= BUY_DISTANCE
end

task.spawn(function()
	while true do
		task.wait(0.25)
		local root = playerRoot()
		if root then
			for _, rk in ipairs(workspace:GetDescendants()) do
				if rk:IsA("Model") and rk:GetAttribute("RocketBackground") == true then
					local typeId = tonumber(rk:GetAttribute("RocketId")) or 0
					local price = tonumber(rk:GetAttribute("RocketTypePrice")) or 0
					local canBuy = (not owned[typeId]) and price > 0 and nearEnough(rk, root)
					for _, d in ipairs(rk:GetDescendants()) do
						if d:IsA("ProximityPrompt") then
							if d.Name == "BuyRocketPrompt" then
								if owned[typeId] then
									d:Destroy()   -- 买过/已拥有：直接去掉提示
								else
									d.Enabled = canBuy
								end
							else
								d.Enabled = false
							end
						end
					end
				elseif rk:IsA("Model") and rk:GetAttribute("OwnerUserId") ~= nil then
					local isMine = (rk:GetAttribute("OwnerUserId") == player.UserId)
					local isHangar = rk:GetAttribute("RocketSlot") ~= nil
					local typeId = tonumber(rk:GetAttribute("RocketId")) or 0
					local price = tonumber(rk:GetAttribute("RocketTypePrice")) or 0
					local canBuy = isHangar and (not isMine) and (not owned[typeId]) and price > 0 and nearEnough(rk, root)
					for _, d in ipairs(rk:GetDescendants()) do
						if d:IsA("ProximityPrompt") then
							if d.Name == "BuyRocketPrompt" then
								if isMine or owned[typeId] then
									d:Destroy()   -- 自己的/已拥有：直接去掉提示
								else
									d.Enabled = canBuy
								end
							else
								if not isMine then d.Enabled = false end
							end
						end
					end
				end
			end
		end
	end
end)
