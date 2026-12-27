--!nonstrict
--[[
	rage2.lua - Rapid Fire, Bullet TP and Auto Use for the web panel (webbasedfrostclient/main/rage/rage2.lua).
	Fetched and started by frost_client.lua; it does nothing on its own. Every setting comes from the web panel.

	Returns function(api) -> { Apply(settings), Status(), Unload() }
		api.makeBind(onActive)  key binding helper from the main script (Hold / Toggle / Always)
		api.shared              table shared with frost_client.lua and rage1.lua (contract below)

	Cross-file contract on api.shared (replaces getgenv().FrostRage of the UI version):
		shared.shot          rage1: { part, time, position } of the last silent-aim shot; read here by Bullet TP
		shared.aimOn         rage1: true while Silent Aim is installed
		shared.pickMarked    rage1: function(origin, range) -> BasePart or nil, set while Silent Aim is installed
		shared.velocityOf    rage1: function(part) -> Vector3, set while Silent Aim is installed
		shared.select        rage1: the live { Mode, RotateInterval } table of the multi-target pick; written here
		shared.marks         frost_client.lua: [userId string] = "friendly" | "target" from the panel's Players tab
		shared.autoOn        set here: true only while Auto Use is engaged; rage1 then prefers the marked-target pick
		shared.getTargets    set here: function() -> array of Player (the players Auto Use shoots at)

	Panel settings used (names as in lib/schema.js):
		rapid.enabled, rapid.key, rapid.mode, rapid.rateMultiplier, rapid.minIntervalMs, rapid.shotsPerCheck,
		rapid.holdToFire, rapid.clearCooldownAttribute
		bullet.enabled   (no keybind and no other option; the origin offset stays at its default of 3 studs)
		auto.enabled, auto.targetSource ("Marked" | "Manual"), auto.manualNames (comma separated usernames),
		auto.selectMode, auto.rotateIntervalMs, auto.switchWeapons, auto.skipEmpty, auto.autoReload, auto.lookaheadMs,
		auto.hysteresis, auto.switchIntervalMs, auto.rangeTactical, auto.rangeDoubleBarrel, auto.rangeRevolver

	Ported from tabs/rage/rage2.lua of the FrostClient UI (Rapid Fire cooldown patch + hold-to-fire, Bullet Teleport
	FireServer origin rewrite, Auto Use) with the same game names. NOT ported: Auto Use's Teleport, HvH mode, Roam,
	Void Spam, Pre-Position, and the medic features (Auto Use Stims / Auto Buy Armor / Auto Buy Stims).

	Auto Use gating: the panel switch only records what you want ("requested"). A Heartbeat monitor engages the real
	effect once Silent Aim, Rapid Fire and Bullet TP are all running (any key mode) and disengages the instant one stops.
	While engaged it shares Rapid Fire's cooldown clock (lastActivate), so holding the mouse and Auto Use never double the rate.
	Each frame: pick the nearest / lowest-health / sticky / rotating marked target within the longest weapon range,
	choose the gun whose range fits (predictively, using the target's velocity from rage1), equip it, fire it. No movement
	of the character at all.

	Auto Reload (auto.autoReload, same steps as hvh.lua): a gun of the ladder with Ammo at 0 is reloaded by equipping it,
	pressing R and putting it away, but only while Auto Use has nothing it can fire (no target in range, or no usable gun
	for the target). With Switch Weapons off only the gun in your hand is reloaded (R pressed, nothing equipped or
	unequipped). A reload that has started finishes first (about a third of a second), so a target that appears
	meanwhile waits for it. An unfinished reload is tried again after 3 seconds.

	Weapon ladder (tools in the Backpack, names include the brackets): the smallest range that still covers the distance wins:
		distance <= 65 -> [TacticalShotgun]   <= 95 -> [Double-Barrel SG]   <= 250 -> [Revolver]   (ranges from the panel)

	Game-specific names carried over from the supplied script (NOT re-measured here):
		GunHandler.GetCanShoot; tool children ShootingCooldown / Ammo / MaxAmmo / Damage / Range; tool attributes "Cooldown" /
		"Reloading"; the Activated handler's script source contains "GunClient"; R is the reload key;
		ReplicatedStorage.MainRemotes.MainRemoteEvent:FireServer("ShootGun", _, origin, list, hitPos, hitInstance);
		the three weapon names above
	Not measured: how far the server lets a shot's origin move, anti-cheat reaction, the guns' real ranges.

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
		AutoUse = {
			UseMarkedStatus = true,
			ManualNames = {},       -- set [lowercased username] = true, filled from the panel's text
			SwitchWeapons = true,
			SwitchInterval = 0.15,
			Lookahead = 0.3,
			Hysteresis = 5,
			SkipEmpty = true,
			AutoReload = false,     -- reload an empty gun while there is nothing to fire
			Weapons = {
				{ name = "[TacticalShotgun]", range = 65 },
				{ name = "[Double-Barrel SG]", range = 95 },
				{ name = "[Revolver]", range = 250 },
			},
		},
	}

	local RELOAD_EQUIP = 0.1   -- s between equipping a gun and pressing R
	local RELOAD_HOLD = 0.15   -- s the gun stays equipped after R
	local RELOAD_TIMEOUT = 3   -- s before an unfinished reload is tried again
	local KEY_HOLD = 0.1       -- s the simulated R key stays down

	local canPatch = type(getconnections) == "function"
		and type(debug.getupvalues) == "function"
		and type(debug.setupvalue) == "function"
		and type(debug.info) == "function"

	local rapid = nil -- non-nil while Rapid Fire is installed
	local GunHandler, originalCanShoot
	local patched = {} -- [handler function] = { tool, index, base }
	local scannedTools = setmetatable({}, { __mode = "k" })
	local holding, lastActivate = false, 0 -- lastActivate is shared with Auto Use so the two can't double-fire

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

	local function fireTool(tool) -- one place that fires: Rapid Fire hold-to-fire and Auto Use both use it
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

	-- ====== Auto Use ======
	-- Players to shoot at: the ones marked "target" on the panel's Players tab, or the usernames typed in the panel.
	local function currentTargets()
		local list = {}
		local cfg = CONFIG.AutoUse
		if cfg.UseMarkedStatus then
			local marks = shared.marks
			if type(marks) == "table" then
				for _, plr in ipairs(Players:GetPlayers()) do
					if marks[tostring(plr.UserId)] == "target" then list[#list + 1] = plr end
				end
			end
		else
			for _, plr in ipairs(Players:GetPlayers()) do
				if cfg.ManualNames[plr.Name:lower()] then list[#list + 1] = plr end
			end
		end
		return list
	end
	shared.getTargets = currentTargets

	local function dependenciesMet()
		return shared.aimOn == true and rapid ~= nil and env.FrostWebRewrite == rewriteShot
	end

	local requestedAuto, engagedAuto = false, false
	local reloadJob = nil  -- { name, start, pressed, keepHeld } while Auto Reload is working on a gun
	local reloadRetry = {} -- [gun name] = os.clock() when it may be tried again

	local function disengageAuto(reason)
		if not engagedAuto then return end
		engagedAuto, shared.autoOn = false, false
		reloadJob = nil
		if reason then warn("[Frost/Auto] Auto Use stopped: " .. reason) end
	end

	local function engageAuto()
		if engagedAuto then return end
		engagedAuto, shared.autoOn = true, true
		print("[Frost/Auto] Auto Use engaged")
	end

	-- ---- weapon ladder ----
	local ladder = {}
	local function rebuildLadder()
		ladder = table.clone(CONFIG.AutoUse.Weapons)
		table.sort(ladder, function(a, b) return a.range < b.range end)
	end
	rebuildLadder()

	local function maxWeaponRange()
		local value = 0
		for _, weapon in ipairs(CONFIG.AutoUse.Weapons) do value = math.max(value, weapon.range) end
		return value
	end

	local function findTool(name)
		local character = player.Character
		local tool = character and character:FindFirstChild(name)
		if not (tool and tool:IsA("Tool")) then
			local backpack = player:FindFirstChildOfClass("Backpack")
			tool = backpack and backpack:FindFirstChild(name)
		end
		if tool and tool:IsA("Tool") then return tool end
		return nil
	end

	local function toolUsable(tool)
		if not tool then return false end
		local ammo = tool:FindFirstChild("Ammo")
		return ammo ~= nil and ammo.Value > 0 and tool:GetAttribute("Reloading") ~= true
	end

	local function weaponFor(distance, heldName)
		local cfg = CONFIG.AutoUse
		for _, weapon in ipairs(ladder) do
			local reach = weapon.range + (weapon.name == heldName and cfg.Hysteresis or 0)
			if distance <= reach and (not cfg.SkipEmpty or toolUsable(findTool(weapon.name))) then
				return weapon
			end
		end
		return nil
	end

	-- the gun is picked for the distance after Lookahead, only if it already covers the CURRENT distance
	local function chooseWeapon(root, part, heldName)
		local cfg = CONFIG.AutoUse
		local offset = part.Position - root.Position
		local current = offset.Magnitude
		local velocityOf = shared.velocityOf
		local targetVelocity = type(velocityOf) == "function" and velocityOf(part) or Vector3.zero
		local relative = targetVelocity - root.AssemblyLinearVelocity
		local future = (offset + relative * cfg.Lookahead).Magnitude
		local weapon = weaponFor(future, heldName)
		if weapon and current <= weapon.range + (weapon.name == heldName and cfg.Hysteresis or 0) then
			return weapon
		end
		return weaponFor(current, heldName)
	end

	local lastSwitch, missingWarned = 0, {}
	local function ensureEquipped(weapon)
		local character = player.Character
		local humanoid = character and character:FindFirstChildOfClass("Humanoid")
		if not humanoid or humanoid.Health <= 0 then return false end
		local held = character:FindFirstChildOfClass("Tool")
		if held and held.Name == weapon.name then return true end
		local now = os.clock()
		if now - lastSwitch < CONFIG.AutoUse.SwitchInterval then return false end
		local tool = findTool(weapon.name)
		if not tool then
			if not missingWarned[weapon.name] then
				missingWarned[weapon.name] = true
				warn("[Frost/Auto] Auto Use: no tool named " .. weapon.name .. " in your backpack or hands")
			end
			return false
		end
		lastSwitch = now
		humanoid:EquipTool(tool)
		return false
	end

	-- ---- per-frame brain ----
	-- auto.mode: "off" | "dead" | "none" | "target" | "waiting"
	local auto = { mode = "off", part = nil, weapon = nil }

	-- Heavy part, once per Heartbeat: who is the target and which gun fits.
	local function acquire()
		auto.part, auto.weapon = nil, nil
		if not engagedAuto then
			auto.mode = "off"
			return
		end
		local character = player.Character
		local humanoid = character and character:FindFirstChildOfClass("Humanoid")
		local root = character and character:FindFirstChild("HumanoidRootPart")
		if not (humanoid and root) or humanoid.Health <= 0 then
			auto.mode = "dead"
			return
		end
		local pickMarked = shared.pickMarked
		if type(pickMarked) ~= "function" then
			auto.mode = "none"
			return
		end
		local held = character:FindFirstChildOfClass("Tool")
		local part = pickMarked(root.Position, maxWeaponRange())
		if part then
			auto.part, auto.mode = part, "target"
			if CONFIG.AutoUse.SwitchWeapons then
				auto.weapon = chooseWeapon(root, part, held and held.Name)
			end
			return
		end
		auto.mode = #currentTargets() > 0 and "waiting" or "none"
	end

	-- ---- Auto Reload ----
	local function pressReloadKey()
		if UserInputService:GetFocusedTextBox() then return end
		local ok = pcall(function()
			local input = game:GetService("VirtualInputManager")
			input:SendKeyEvent(true, Enum.KeyCode.R, false, game)
			task.delay(KEY_HOLD, function() input:SendKeyEvent(false, Enum.KeyCode.R, false, game) end)
		end)
		-- executor fallback types into the focused window, so only use it while the game has focus
		if not ok and type(keypress) == "function" and type(keyrelease) == "function"
			and (type(iswindowactive) ~= "function" or iswindowactive()) then
			keypress(0x52)
			task.delay(KEY_HOLD, keyrelease, 0x52)
		end
	end

	-- the tool when it is a gun with no ammo that may be reloaded now; nil otherwise
	local function emptyTool(name, now)
		local tool = findTool(name)
		if not tool then return nil end
		local ammo, max = tool:FindFirstChild("Ammo"), tool:FindFirstChild("MaxAmmo")
		if not ammo then return nil end
		if ammo.Value > 0 then
			reloadRetry[name] = nil
			return nil
		end
		if max and max.Value <= 0 then return nil end
		if tool:GetAttribute("Reloading") == true then return nil end
		if (reloadRetry[name] or 0) > now then return nil end
		return tool
	end

	-- true when Auto Use can shoot something this frame, so a reload would only get in the way
	local function canFireNow()
		if auto.mode ~= "target" then return false end
		if CONFIG.AutoUse.SwitchWeapons then return auto.weapon ~= nil end
		return toolUsable(equippedGun())
	end

	-- equip, press R, put away (or just press R on the held gun with Switch Weapons off); runs once per Heartbeat
	local function stepAutoReload()
		local cfg = CONFIG.AutoUse
		local character = player.Character
		local humanoid = character and character:FindFirstChildOfClass("Humanoid")
		if not (engagedAuto and cfg.AutoReload and humanoid and humanoid.Health > 0) then
			reloadJob = nil
			return
		end
		local now = os.clock()
		if not reloadJob then
			if canFireNow() then return end
			local tool = nil
			if cfg.SwitchWeapons then
				for _, weapon in ipairs(cfg.Weapons) do
					tool = emptyTool(weapon.name, now)
					if tool then break end
				end
			else
				local held = equippedGun()
				tool = held and emptyTool(held.Name, now) or nil
			end
			if not tool then return end
			reloadJob = { name = tool.Name, start = now, pressed = nil, keepHeld = not cfg.SwitchWeapons }
		end
		local job = reloadJob
		local tool = findTool(job.name)
		if not tool then
			reloadJob = nil
			return
		end
		if not job.pressed then
			if tool.Parent ~= character then
				if now - job.start > 1 then -- never got into the hand
					reloadRetry[job.name] = now + RELOAD_TIMEOUT
					reloadJob = nil
					return
				end
				humanoid:EquipTool(tool)
				return
			end
			if now - job.start >= RELOAD_EQUIP then
				pressReloadKey()
				job.pressed = now
			end
		elseif now - job.pressed >= RELOAD_HOLD then
			reloadRetry[job.name] = now + RELOAD_TIMEOUT
			reloadJob = nil
			if not job.keepHeld then humanoid:UnequipTools() end
		end
	end

	-- Cheap part, runs on RenderStepped, Stepped and Heartbeat: equip and fire.
	local function actFast()
		if not engagedAuto or auto.mode ~= "target" or reloadJob then return end
		local character = player.Character
		local humanoid = character and character:FindFirstChildOfClass("Humanoid")
		local root = character and character:FindFirstChild("HumanoidRootPart")
		if not (humanoid and root) or humanoid.Health <= 0 then return end
		local cfg = CONFIG.AutoUse
		local tool
		if cfg.SwitchWeapons then
			local weapon = auto.weapon
			if not weapon or not ensureEquipped(weapon) then return end
			tool = equippedGun()
			if not tool or tool.Name ~= weapon.name then return end
			local part = auto.part
			if not (part and part.Parent) then return end
			-- never spend ammo while out of reach of the chosen gun
			if (part.Position - root.Position).Magnitude > weapon.range + cfg.Hysteresis + 2 then return end
		else
			tool = equippedGun()
			if not tool then return end
		end
		local base = baseCooldown(tool)
		if not base or tool.Ammo.Value <= 0 or tool:GetAttribute("Reloading") == true then return end
		local now = os.clock()
		if now - lastActivate >= effectiveCooldown(base) then
			lastActivate = now
			fireTool(tool)
		end
	end

	local autoWarned = false
	local function guarded(fn)
		return function()
			local ok, err = pcall(fn)
			if not ok and not autoWarned then
				autoWarned = true
				warn("[Frost/Auto] Auto Use error (shown once): " .. tostring(err))
			end
		end
	end

	local autoConns = {
		RunService.Heartbeat:Connect(guarded(function()
			if requestedAuto and not engagedAuto and dependenciesMet() then
				engageAuto()
			elseif engagedAuto and not dependenciesMet() then
				disengageAuto("Silent Aim, Rapid Fire or Bullet TP was turned off")
			end
			acquire()
			stepAutoReload()
			actFast()
		end)),
		RunService.Stepped:Connect(guarded(actFast)),
		RunService.RenderStepped:Connect(guarded(actFast)),
	}

	local wasRequested = false
	-- a setting the server did not send (panel not redeployed yet) keeps its current value
	local function applyAuto(s)
		local cfg = CONFIG.AutoUse
		local source = s["auto.targetSource"]
		if source == "Marked" or source == "Manual" then cfg.UseMarkedStatus = source == "Marked" end
		local text = s["auto.manualNames"]
		if type(text) == "string" then
			local names = {}
			for name in text:gmatch("[^,]+") do
				local trimmed = name:match("^%s*(.-)%s*$"):lower()
				if trimmed ~= "" then names[trimmed] = true end
			end
			cfg.ManualNames = names
		end
		if type(s["auto.switchWeapons"]) == "boolean" then cfg.SwitchWeapons = s["auto.switchWeapons"] end
		if type(s["auto.skipEmpty"]) == "boolean" then cfg.SkipEmpty = s["auto.skipEmpty"] end
		if type(s["auto.autoReload"]) == "boolean" then cfg.AutoReload = s["auto.autoReload"] end
		local lookahead = s["auto.lookaheadMs"]
		if type(lookahead) == "number" and lookahead >= 0 then cfg.Lookahead = lookahead / 1000 end
		local hysteresis = s["auto.hysteresis"]
		if type(hysteresis) == "number" and hysteresis >= 0 then cfg.Hysteresis = hysteresis end
		local interval = s["auto.switchIntervalMs"]
		if type(interval) == "number" and interval >= 1 then cfg.SwitchInterval = interval / 1000 end
		local ranges = { "auto.rangeTactical", "auto.rangeDoubleBarrel", "auto.rangeRevolver" }
		local changedRange = false
		for i, key in ipairs(ranges) do
			local value = s[key]
			if type(value) == "number" and value >= 1 and cfg.Weapons[i].range ~= value then
				cfg.Weapons[i].range = value
				changedRange = true
			end
		end
		if changedRange then rebuildLadder() end

		local selectCfg = shared.select -- owned by rage1.lua; absent when Silent Aim could not be loaded
		if type(selectCfg) == "table" then
			local mode = s["auto.selectMode"]
			if mode == "Nearest" or mode == "Lowest Health" or mode == "Stick Until Dead" or mode == "Rotate" then
				selectCfg.Mode = mode
			end
			local rotate = s["auto.rotateIntervalMs"]
			if type(rotate) == "number" and rotate >= 1 then selectCfg.RotateInterval = rotate / 1000 end
		end

		requestedAuto = s["auto.enabled"] == true
		if requestedAuto then
			if not wasRequested and not dependenciesMet() then
				warn("[Frost/Auto] Auto Use is waiting: turn on Silent Aim, Rapid Fire and Bullet TP first (any key mode)")
			end
		else
			disengageAuto()
		end
		wasRequested = requestedAuto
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
		applyAuto(s)
	end

	function module.Status()
		return { rapid = rapid ~= nil, bullet = env.FrostWebRewrite == rewriteShot, auto = engagedAuto }
	end

	function module.Unload()
		requestedAuto = false
		disengageAuto()
		for _, connection in ipairs(autoConns) do connection:Disconnect() end
		table.clear(autoConns)
		shared.getTargets = nil
		shared.autoOn = false
		rapidBind.Destroy()
		uninstallRapid()
		setTeleport(false)
	end

	return module
end
