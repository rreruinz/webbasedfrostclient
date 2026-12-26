--[[
	Frost Client - main/moddetection.lua
	Watches for players who hold a high rank in the Z ZHD STARS group
	(https://www.roblox.com/communities/1099600954). Fetched by frost_client.lua.

	local mods = factory({ Notify = function(title, message, seconds, kind) end, OnChange = function(present) end })
	mods:SetEnabled(bool)   mods:SetMinRank(1..255)   mods:Unload()

	OnChange is called only when "at least one mod is in the server" flips. With detection off it reads false.
	The roles of the group were not checked: the notification shows each player's role and rank number, so set the
	panel's Minimum Mod Rank to the lowest rank you want to be warned about.
]]

local Players = game:GetService("Players")

local GROUP_ID = 1099600954
local NOTIFY_SECONDS = 10
local ATTEMPTS = 3

return function(ctx)
	local player = Players.LocalPlayer
	local enabled, running = true, true
	local minRank = 100 -- group ranks run 1-255
	local conns = {}
	local info = {} -- [Player] = { rank, role }
	local alerted = {} -- [Player] = true while they count as a mod and have been announced
	local present = false

	local function notify(title, message, kind)
		print("[Frost mod detection] " .. title .. ": " .. message)
		local ok, err = pcall(ctx.Notify, title, message, NOTIFY_SECONDS, kind)
		if not ok then warn("[Frost mod detection] notification failed: " .. tostring(err)) end
	end

	local function refresh()
		if not running then return end
		local now = false
		for plr, data in pairs(info) do
			if enabled and data.rank >= minRank then
				now = true
				if not alerted[plr] then
					alerted[plr] = true
					notify("Mod joined", ("%s (@%s) - %s, rank %d"):format(plr.DisplayName, plr.Name, data.role, data.rank), "alert")
				end
			else
				alerted[plr] = nil
			end
		end
		if now ~= present then
			present = now
			local ok, err = pcall(ctx.OnChange, present)
			if not ok then warn("[Frost mod detection] change handler failed: " .. tostring(err)) end
		end
	end

	local function check(plr)
		if plr == player then return end
		task.spawn(function()
			for attempt = 1, ATTEMPTS do
				local okRank, rank = pcall(plr.GetRankInGroup, plr, GROUP_ID) -- yields; 0 = not in the group
				if not running or plr.Parent ~= Players then return end
				if okRank and type(rank) == "number" then
					local okRole, role = pcall(plr.GetRoleInGroup, plr, GROUP_ID)
					if not running or plr.Parent ~= Players then return end
					info[plr] = { rank = rank, role = okRole and type(role) == "string" and role or "Member" }
					refresh()
					return
				end
				task.wait(2 * attempt)
			end
			warn("[Frost mod detection] could not read the group rank of " .. plr.Name)
		end)
	end

	conns[#conns + 1] = Players.PlayerAdded:Connect(check)
	conns[#conns + 1] = Players.PlayerRemoving:Connect(function(plr)
		if alerted[plr] then notify("Mod left", plr.DisplayName .. " (@" .. plr.Name .. ")", "ok") end
		info[plr], alerted[plr] = nil, nil
		refresh()
	end)
	for _, plr in ipairs(Players:GetPlayers()) do check(plr) end

	local api = {}

	function api:SetEnabled(on)
		on = on == true
		if on == enabled then return end
		enabled = on
		refresh()
	end

	function api:SetMinRank(rank)
		if type(rank) ~= "number" or rank == minRank then return end
		minRank = rank
		refresh()
	end

	function api:Unload()
		running = false
		for _, c in ipairs(conns) do c:Disconnect() end
		table.clear(conns)
		table.clear(info)
		table.clear(alerted)
	end

	return api
end
