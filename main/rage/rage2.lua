--!nonstrict
--[[
	rage2.lua - Rapid Fire and Bullet TP for the web panel (webbasedfrostclient/main/rage/rage2.lua).
	Fetched and started by frost_client.lua; it does nothing on its own. Every setting comes from the web panel.

	Returns function(api) -> { Apply(settings), Status(), Unload() }
		api.makeBind(onActive)  key binding helper from the main script (Hold / Toggle / Always)
		api.shared              table shared with rage1.lua; Bullet TP reads shared.shot, which Silent Aim publishes,
														so Bullet TP only rewrites shots while Silent Aim is running

	Panel settings used (names as in lib/schema.js):
		rapid.enabled, rapid.key, rapid.mode, rapid.rateMultiplier, rapid.minIntervalMs, rapid.shotsPerCheck,
		rapid.holdToFire, rapid.clearCooldownAttribute
		bullet.enabled   (no keybind and no other option; the origin offset stays at its default of 3 studs)

	Ported from tabs/rage/rage2.lua of the FrostClient UI (Rapid Fire cooldown patch + hold-to-fire, Bullet Teleport
	FireServer origin rewrite) with the same game names. Auto Use, teleport and HvH are not part of this module.

	Game-specific names carried over from the supplied script (NOT re-measured here):
		GunHandler.GetCanShoot; tool children ShootingCooldown / Ammo / Damage / Range; tool attributes "Cooldown" /
		"Reloading"; the Activated handler's script source contains "GunClient";
		ReplicatedStorage.MainRemotes.MainRemoteEvent:FireServer("ShootGun", _, origin, list, hitPos, hitInstance)
	Not measured: how far the server lets a shot's origin move, anti-cheat reaction.

	Bullet TP uses one __namecall hook for the whole executor session. A hook cannot be removed, so after Unload it
	stays in the game's metatable as a pass-through (env.FrostWebRewrite = nil) and the module's closure stays alive.
]]
return function(api)
	local Players = game:GetService("Players")
	local UserInputService = game:GetService("UserInputService")
	local ReplicatedStorage = game:GetService("ReplicatedStorage")
	local RunService = game:GetService("RunService")

	local env = getgenv()
	local shared = api.shared
	local player = Players.LocalPlayer

	local CONFIG = {
		RapidFire = {
			RateMultiplier = 2, MinInterval = 0.04, HoldToFire = false, IgnoreCooldownAttribute = false,
			Burst = 1, -- Activates per due check (1-4); the game's own handler may still reject extras in the same instant
		},
		BulletTeleport = { Distance = 3 },
	}

	local canPatch = type(getconnections) == "function"
		and type(debug.getupvalues) == "function"
		and type(debug.setupvalue) == "function"
		and type(debug.info) == "function"

	local rapid = nil -- non-nil while Rapid Fire is installed
	local GunHandler, originalCanShoot
	local patched = {} -- [handler function] = { tool, index, base }
	local scannedTools = setmetatable({}, { __mode = "k" })
	local holding, lastActivate = false, 0

	-- ====== Rapid Fire ======
	local function equippedGun()
		local character = player.Character
		local tool = character and character:FindFirstChildOfClass("Tool")
		if tool and tool:FindFirstChild("Ammo") and tool:FindFirstChild("Damage") and tool:FindFirstChild("Range") then
			return tool
		end
		return nil
	end

	local function baseCooldown(tool)
		local value = tool:FindFirstChild("ShootingCooldown")
		return value and tonumber(value.Value)
	end

	local function effectiveCooldown(base)
		local cfg = CONFIG.RapidFire
		if not canPatch then return base end
		return math.min(base, math.max(cfg.MinInterval, base / math.max(cfg.RateMultiplier, 1)))
	end

	local function fireTool(tool)
		local count = math.clamp(math.floor(CONFIG.RapidFire.Burst), 1, 4)
		for _ = 1, count do
			if tool.Ammo.Value <= 0 then break end
			tool:Activate()
		end
	end

	local function applyCooldowns()
		for fn, entry in pairs(patched) do
			if entry.tool.Parent then
				pcall(debug.setupvalue, fn, entry.index, effectiveCooldown(entry.base))
			else
				patched[fn] = nil
			end
		end
	end

	-- Finds the game's Activated handler of a gun and the upvalue that holds its captured ShootingCooldown.
	local function patchTool(tool)
		if scannedTools[tool] then return false end
		local base = baseCooldown(tool)
		if not base then return false end
		local okList, list = pcall(getconnections, tool.Activated)
		if not okList then return false end
		for _, connection in ipairs(list) do
			local fn = connection.Function
			if type(fn) == "function" and not patched[fn] then
				local source = debug.info(fn, "s")
				if type(source) == "string" and string.find(source, "GunClient", 1, true) then
					local okUp, upvalues = pcall(debug.getupvalues, fn)
					if okUp and type(upvalues) == "table" then
						local found = nil
						for index, value in pairs(upvalues) do
							if value == base and (not found or index < found) then found = index end
						end
						if found then
							patched[fn] = { tool = tool, index = found, base = base }
							scannedTools[tool] = true
							return true
						end
					end
				end
			end
		end
		return false
	end

	local function scanContainer(container)
		if not container then return false end
		local added = false
		for _, child in ipairs(container:GetChildren()) do
			if child:IsA("Tool") and patchTool(child) then added = true end
		end
		return added
	end

	local function scanTools()
		local addedBackpack = scanContainer(player:FindFirstChildOfClass("Backpack"))
		local addedCharacter = scanContainer(player.Character)
		if addedBackpack or addedCharacter then applyCooldowns() end
	end

	local function wrappedGetCanShoot(character, tool, ...)
		if rapid and CONFIG.RapidFire.IgnoreCooldownAttribute and typeof(character) == "Instance" then
			local gun = tool or character:FindFirstChildWhichIsA("Tool")
			if gun and gun:GetAttribute("Cooldown") then gun:SetAttribute("Cooldown", nil) end
		end
		return originalCanShoot(character, tool, ...)
	end

	local function uninstallRapid()
		local current = rapid
		if not current then return end
		rapid = nil
		holding = false
		for _, connection in ipairs(current.connections) do connection:Disconnect() end
		if GunHandler.GetCanShoot == wrappedGetCanShoot then GunHandler.GetCanShoot = originalCanShoot end
		for fn, entry in pairs(patched) do pcall(debug.setupvalue, fn, entry.index, entry.base) end
		table.clear(patched)
		table.clear(scannedTools)
	end

	local function installRapid()
		if rapid then return true end
		local modules = ReplicatedStorage:FindFirstChild("Modules")
		local gunScript = modules and modules:FindFirstChild("GunHandler")
		local okGun, gun = false, nil
		if gunScript then okGun, gun = pcall(require, gunScript) end
		if not (okGun and type(gun) == "table" and type(gun.GetCanShoot) == "function") then
			warn("[Frost/Rapid] could not load GunHandler.GetCanShoot; rapid fire was not installed")
			return false
		end
		if not canPatch then
			warn("[Frost/Rapid] getconnections/debug.getupvalues/debug.setupvalue/debug.info missing: cooldown patch is off, hold-to-fire runs at the gun's own rate")
		end
		GunHandler, originalCanShoot = gun, gun.GetCanShoot

		local current = { connections = {} }
		rapid = current
		GunHandler.GetCanShoot = wrappedGetCanShoot

		table.insert(current.connections, UserInputService.InputBegan:Connect(function(input, processed)
			if input.UserInputType == Enum.UserInputType.MouseButton1 and not processed then holding = true end
		end))
		table.insert(current.connections, UserInputService.InputEnded:Connect(function(input)
			if input.UserInputType == Enum.UserInputType.MouseButton1 then holding = false end
		end))
		table.insert(current.connections, UserInputService.WindowFocusReleased:Connect(function()
			holding = false
		end))
		local function holdStep()
			if not (CONFIG.RapidFire.HoldToFire and holding) then return end
			local tool = equippedGun()
			local base = tool and baseCooldown(tool)
			if not base or tool.Ammo.Value <= 0 or tool:GetAttribute("Reloading") == true then return end
			local now = os.clock()
			if now - lastActivate >= effectiveCooldown(base) then
				lastActivate = now
				fireTool(tool)
			end
		end
		-- three checks per frame instead of one: the next shot waits at most a third of a frame once the cooldown ends
		table.insert(current.connections, RunService.Heartbeat:Connect(holdStep))
		table.insert(current.connections, RunService.Stepped:Connect(holdStep))
		table.insert(current.connections, RunService.RenderStepped:Connect(holdStep))

		task.spawn(function()
			while rapid == current do
				if canPatch then pcall(scanTools) end
				task.wait(1)
			end
		end)
		return true
	end

	-- ====== Bullet TP ======
	-- Called from the FireServer hook. Must not make colon calls: they would overwrite the pending namecall method.
	local function rewriteShot(args)
		local cfg = CONFIG.BulletTeleport
		local shot = shared.shot
		if not (shot and shot.part.Parent and os.clock() - shot.time < 0.25) then return false end
		if args[1] ~= "ShootGun" or typeof(args[3]) ~= "Vector3" then return false end
		local hitPosition = args[5]
		local list = args[4]
		if type(list) == "table" and list[1] then hitPosition = list[1].Result1 end
		if typeof(hitPosition) ~= "Vector3" then return false end
		local origin = args[3]
		local delta = hitPosition - origin
		local distance = delta.Magnitude
		if distance <= cfg.Distance + 1 then return false end
		args[3] = hitPosition - delta.Unit * math.min(cfg.Distance, distance - 1)
		return true
	end

	local function ensureHook()
		if env.FrostWebHookInstalled then return true end
		if not (hookmetamethod and getnamecallmethod and setnamecallmethod and newcclosure) then
			warn("[Frost/Bullet] hookmetamethod/getnamecallmethod/setnamecallmethod/newcclosure missing: bullet tp is unavailable")
			return false
		end
		local remotes = ReplicatedStorage:FindFirstChild("MainRemotes")
		local remote = remotes and remotes:FindFirstChild("MainRemoteEvent")
		if not remote then
			warn("[Frost/Bullet] ReplicatedStorage.MainRemotes.MainRemoteEvent not found: bullet tp is unavailable")
			return false
		end
		local oldNamecall
		oldNamecall = hookmetamethod(game, "__namecall", newcclosure(function(self, ...)
			local method = getnamecallmethod()
			local rewrite = env.FrostWebRewrite
			if rewrite and self == remote and method == "FireServer" then
				local args = table.pack(...)
				local okRewrite, changed = pcall(rewrite, args)
				if okRewrite and changed then
					setnamecallmethod(method)
					return oldNamecall(self, table.unpack(args, 1, args.n))
				end
			end
			setnamecallmethod(method)
			return oldNamecall(self, ...)
		end))
		env.FrostWebHookInstalled = true
		return true
	end

	local function setTeleport(on)
		if on then
			if ensureHook() then env.FrostWebRewrite = rewriteShot end
		elseif env.FrostWebRewrite == rewriteShot then
			env.FrostWebRewrite = nil
		end
	end

	-- ====== module ======
	local rapidBind = api.makeBind(function(active)
		if active then installRapid() else uninstallRapid() end
	end)

	local module = {}

	function module.Apply(s)
		local cfg = CONFIG.RapidFire
		cfg.RateMultiplier = s["rapid.rateMultiplier"]
		cfg.MinInterval = s["rapid.minIntervalMs"] / 1000
		cfg.Burst = s["rapid.shotsPerCheck"]
		cfg.HoldToFire = s["rapid.holdToFire"] == true
		cfg.IgnoreCooldownAttribute = s["rapid.clearCooldownAttribute"] == true
		if rapid then applyCooldowns() end
		rapidBind.Set(s["rapid.enabled"] == true, s["rapid.key"], s["rapid.mode"])
		setTeleport(s["bullet.enabled"] == true)
	end

	function module.Status()
		return { rapid = rapid ~= nil, bullet = env.FrostWebRewrite == rewriteShot }
	end

	function module.Unload()
		rapidBind.Destroy()
		uninstallRapid()
		setTeleport(false)
	end

	return module
end
