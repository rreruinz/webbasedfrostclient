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
		shared.requestAim    rage1: function(on) -> boolean. Auto Enable Requirements calls this to ask Silent Aim
		                     to run (true) or to let go (false). Silent Aim runs while its own key binding OR this
		                     request wants it. Needs the rage1.lua of this version; guarded with a type() check.
		shared.pickMarked    rage1: function(origin, range) -> BasePart or nil, set while Silent Aim is installed
		shared.velocityOf    rage1: function(part) -> Vector3, set while Silent Aim is installed
		shared.trackOf       rage1: function(part) -> { velocity, health, teleports } or nil, set while Silent Aim
		                     is installed. teleports is an array of distances (studs from you) at which the target
		                     landed after a detected teleport in roughly the last 3 seconds, oldest first. Used by
		                     Smart Weapon Select; guarded with a type() check everywhere it is read.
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
		auto.hysteresis, auto.switchIntervalMs, auto.rangeTactical, auto.rangeDoubleBarrel, auto.rangeRevolver,
		auto.autoEnableDeps (Auto Enable Requirements), auto.smartSelect (Smart Weapon Select), auto.preEquip
		(Pre-Equip, needs Smart Weapon Select)

	Ported from tabs/rage/rage2.lua of the FrostClient UI (Rapid Fire cooldown patch + hold-to-fire, Bullet Teleport
	FireServer origin rewrite, Auto Use) with the same game names. NOT ported: Auto Use's Teleport, HvH mode, Roam,
	Void Spam, Pre-Position, and the medic features (Auto Use Stims / Auto Buy Armor / Auto Buy Stims).

	Auto Use gating: the panel switch only records what you want ("requested"). A Heartbeat monitor engages the real
	effect once Silent Aim, Rapid Fire and Bullet TP are all running (any key mode) and disengages the instant one stops.
	While engaged it shares Rapid Fire's cooldown clock (lastActivate), so holding the mouse and Auto Use never double the rate.

	Auto Enable Requirements (auto.autoEnableDeps, opt-in): while Auto Use is requested, it asks Rapid Fire and
	Bullet TP (in this file) and Silent Aim (through shared.requestAim, in rage1.lua) to run, on top of whatever
	your own switches and keybinds already want. Each of the three tracks "key wants it" and "auto wants it"
	separately and runs while either is true, so turning Auto Use off only releases what IT asked for; anything
	you turned on yourself with its own switch stays on. If the three still are not all running 3 seconds after
	being requested (a module failed to load), it warns once and keeps trying every frame; it does not give up.

	Each frame: pick the nearest / lowest-health / sticky / rotating marked target within the longest weapon range,
	choose the gun (by range, or by Smart Weapon Select if that is on), equip it, fire it. No movement of the
	character at all.

	Smart Weapon Select (auto.smartSelect, opt-in): instead of picking the ladder gun whose range covers the
	distance, it scores every ladder gun by an estimated time to kill (shots needed from the target's current
	health and the gun's Damage, times the gun's actual firing cooldown, plus a reload penalty if ammo is short
	and an equip-switch penalty if the gun is not already in hand) at up to three distance scenarios: the current
	distance, the Lookahead-predicted distance, and -- if the target has teleported in roughly the last 3 seconds
	-- the median distance it teleported to, weighted by how many recent teleports there were (capped at 3). The
	gun already in hand is kept unless another one scores at least 10% better, so it does not flip on noise.
	UNCALIBRATED: this assumes a tool's Damage attribute is the damage dealt per Activate() (one trigger pull). If
	a shotgun actually fires several pellets per Activate() with per-pellet Damage, this undercounts its real
	damage -- log #args[4] in the Bullet TP FireServer hook below to find the real pellet count per gun before
	trusting shotgun time-to-kill numbers. The reload penalty (SMART_RELOAD_PENALTY) is a flat, unmeasured stand-in
	for the real in-game reload duration; tune it once you have measured that. If Smart Weapon Select itself
	errors, it falls back to the old range-only ladder for that frame and warns once.

	Pre-Equip (auto.preEquip, opt-in, needs Smart Weapon Select on): while no target is in reach, it looks at every
	target (whether or not it is in current weapon range) and equips the gun Smart Weapon Select would pick for
	whichever is closer: where the target will be after Lookahead if it is closing the distance, or the median
	teleport-arrival distance if it has been teleporting recently. It never fires -- actFast still only fires while
	a target is in auto.mode == "target", exactly as before -- so a target that teleports next to you is met with
	the right gun already equipped instead of losing the first shot to an equip delay. This is a heuristic (it
	assumes the next teleport lands near the last few did); tune Teleport Detect Distance and Lookahead in game.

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
	Not measured: how far the server lets a shot's origin move, anti-cheat reaction, the guns' real ranges, the
	real pellet count per Activate() for the shotguns, the real reload duration.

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
			AutoEnableDeps = false, -- opt-in: Auto Use starts Silent Aim, Rapid Fire and Bullet TP itself while it wants to run
			SmartSelect = false,    -- opt-in: choose the gun by estimated time to kill instead of range alone
			PreEquip = false,       -- opt-in, needs SmartSelect: equip the predicted next gun before the target is in range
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
	-- UNCALIBRATED: stand-in for the real in-game reload duration, which has not been measured. Used only to rank
	-- guns by estimated time to kill in Smart Weapon Select; does not affect Auto Reload's own timing above.
	local SMART_RELOAD_PENALTY = 1.0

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

	-- rapidWant.key: your own key binding (Hold/Toggle/Always) wants Rapid Fire on.
	-- rapidWant.auto: Auto Enable Requirements wants it on. Runs while either is true, stops only when both are false,
	-- so Auto Use turning off never switches off a Rapid Fire you turned on yourself.
	local rapidWant = { key = false, auto = false }
	local function evalRapid()
		if rapidWant.key or rapidWant.auto then installRapid() else uninstallRapid() end
	end
	local function requestRapid(on)
		rapidWant.auto = on and true or false
		evalRapid()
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

	-- bulletWant.panel: the panel's own Bullet TP switch is on. bulletWant.auto: Auto Enable Requirements wants it
	-- on. Runs while either is true, same pattern as rapidWant above.
	local bulletWant = { panel = false, auto = false }
	local function evalBullet()
		setTeleport(bulletWant.panel or bulletWant.auto)
	end
	local function requestBullet(on)
		bulletWant.auto = on and true or false
		evalBullet()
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
	-- Auto Enable Requirements bookkeeping: depsRequested is whether we currently have an open request in for
	-- Silent Aim/Rapid Fire/Bullet TP; depsRequestedAt is when that request started, to time the one-time warning.
	local depsRequested, depsRequestedAt, depsWarned = false, 0, false
	local smartWarned = false -- Smart Weapon Select fallback warning, shown once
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

	-- Auto Enable Requirements: while Auto Use is requested and this option is on, ask Rapid Fire, Bullet TP and
	-- (through shared.requestAim) Silent Aim to run. Releases only its own request when Auto Use stops wanting it,
	-- never touching anything the key bindings turned on themselves. Warns once if the three are still not all
	-- running 3 seconds after being asked (a module may have failed to load) and keeps retrying every frame.
	local function manageDeps()
		local cfg = CONFIG.AutoUse
		local wantDeps = requestedAuto and cfg.AutoEnableDeps
		if wantDeps and not depsRequested then
			depsRequested, depsRequestedAt, depsWarned = true, os.clock(), false
			requestRapid(true)
			requestBullet(true)
			if type(shared.requestAim) == "function" then shared.requestAim(true) end
		elseif not wantDeps and depsRequested then
			depsRequested = false
			requestRapid(false)
			requestBullet(false)
			if type(shared.requestAim) == "function" then shared.requestAim(false) end
		end
		if depsRequested and not depsWarned and not dependenciesMet() and os.clock() - depsRequestedAt > 3 then
			depsWarned = true
			warn("[Frost/Auto] Auto Enable Requirements could not start Silent Aim, Rapid Fire or Bullet TP yet (a module may have failed to load); still trying")
		end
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

	-- ---- Smart Weapon Select ----
	local function damageOf(tool)
		local d = tool:FindFirstChild("Damage")
		return d and tonumber(d.Value) or nil
	end

	local function ammoOf(tool)
		local a = tool:FindFirstChild("Ammo")
		return a and tonumber(a.Value) or nil
	end

	local function median(list)
		if #list == 0 then return nil end
		local sorted = table.clone(list)
		table.sort(sorted)
		local n = #sorted
		if n % 2 == 1 then return sorted[(n + 1) / 2] end
		return (sorted[n / 2] + sorted[n / 2 + 1]) / 2
	end

	-- Estimated seconds to kill with one ladder weapon at one distance scenario, given the target's current
	-- health. math.huge means "don't own this gun" or "can't measure its damage/cooldown yet" (unknown stays
	-- unknown rather than being guessed). See the file header for the pellet-count and reload-time caveats.
	local function ttkFor(weapon, distance, health, heldName)
		local tool = findTool(weapon.name)
		if not tool then return math.huge end
		local base = baseCooldown(tool)
		local damage = damageOf(tool)
		if not base or not damage or damage <= 0 then return math.huge end
		local cfg = CONFIG.AutoUse
		local reach = weapon.range + (weapon.name == heldName and cfg.Hysteresis or 0)
		local cooldown = effectiveCooldown(base)
		local shotsNeeded = math.max(1, math.ceil(health / damage))
		local time = (shotsNeeded - 1) * cooldown
		local ammo = ammoOf(tool) or 0
		if cfg.SkipEmpty and ammo < shotsNeeded then
			time = time + SMART_RELOAD_PENALTY
		end
		if tool.Name ~= heldName then
			time = time + cfg.SwitchInterval
		end
		if distance > reach then
			-- can't reach this scenario at all; a heavy penalty rather than a hard exclusion, so a gun that is
			-- merely a little short still loses to one that genuinely cannot fire from here
			time = time + 10
		end
		return time
	end

	-- Picks the ladder weapon with the lowest estimated time to kill across up to three distance scenarios: the
	-- current distance, the Lookahead-predicted distance, and (if the target teleported recently) the median
	-- teleport-arrival distance, weighted by how many teleports happened in roughly the last 3 seconds. Keeps the
	-- gun already in hand unless another one scores at least 10% better. See the file header for the caveats this
	-- estimate carries (pellet count, reload time).
	local function smartChooseWeapon(root, part, heldName)
		local cfg = CONFIG.AutoUse
		local character = part.Parent
		local humanoid = character and character:FindFirstChildOfClass("Humanoid")
		local health = (humanoid and humanoid.Health) or math.huge
		local velocityOf = shared.velocityOf
		local targetVelocity = type(velocityOf) == "function" and velocityOf(part) or Vector3.zero
		local offset = part.Position - root.Position
		local current = offset.Magnitude
		local relative = targetVelocity - root.AssemblyLinearVelocity
		local lookahead = (offset + relative * cfg.Lookahead).Magnitude

		local teleportDistance, teleportWeight = nil, 0
		local trackOf = shared.trackOf
		if type(trackOf) == "function" then
			local track = trackOf(part)
			if track then
				if track.health then health = track.health end
				if track.teleports and #track.teleports > 0 then
					teleportDistance = median(track.teleports)
					teleportWeight = math.min(#track.teleports, 3) / 3
				end
			end
		end

		local function scoreOf(weapon)
			local total = ttkFor(weapon, current, health, heldName) + ttkFor(weapon, lookahead, health, heldName)
			local weight = 2
			if teleportDistance and teleportWeight > 0 then
				total = total + ttkFor(weapon, teleportDistance, health, heldName) * teleportWeight
				weight = weight + teleportWeight
			end
			return total / weight
		end

		local bestWeapon, bestScore = nil, math.huge
		for _, weapon in ipairs(ladder) do
			local score = scoreOf(weapon)
			if score < bestScore then bestWeapon, bestScore = weapon, score end
		end
		if not bestWeapon then return nil end

		if heldName then
			for _, weapon in ipairs(ladder) do
				if weapon.name == heldName then
					if bestScore >= scoreOf(weapon) * 0.9 then return weapon end
					break
				end
			end
		end
		return bestWeapon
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
				if CONFIG.AutoUse.SmartSelect then
					local ok, weapon = pcall(smartChooseWeapon, root, part, held and held.Name)
					if ok then
						auto.weapon = weapon
					else
						if not smartWarned then
							smartWarned = true
							warn("[Frost/Auto] Smart Weapon Select error (shown once), falling back to range-only this frame: " .. tostring(weapon))
						end
						auto.weapon = chooseWeapon(root, part, held and held.Name)
					end
				else
					auto.weapon = chooseWeapon(root, part, held and held.Name)
				end
			end
			return
		end
		auto.mode = #currentTargets() > 0 and "waiting" or "none"
	end

	-- Pre-Equip: while no target is in reach, equip the gun Smart Weapon Select would pick for whichever tracked
	-- target is closing fastest or teleported most recently, so the first shot isn't lost to an equip delay when
	-- it arrives. Never fires on its own -- actFast below still requires auto.mode == "target". Heuristic; tune in
	-- game. If anything here errors, it skips this frame rather than breaking Auto Use.
	local function preEquipScan()
		if not (CONFIG.AutoUse.PreEquip and CONFIG.AutoUse.SmartSelect) then return end
		if auto.mode == "target" or auto.mode == "off" or auto.mode == "dead" then return end
		local ok = pcall(function()
			local character = player.Character
			local humanoid = character and character:FindFirstChildOfClass("Humanoid")
			local root = character and character:FindFirstChild("HumanoidRootPart")
			if not (humanoid and root) or humanoid.Health <= 0 then return end
			local held = character:FindFirstChildOfClass("Tool")
			local velocityOf = shared.velocityOf
			local trackOf = shared.trackOf
			local bestWeapon, bestEta = nil, math.huge
			for _, plr in ipairs(currentTargets()) do
				local targetCharacter = plr.Character
				local part = targetCharacter and targetCharacter:FindFirstChild("HumanoidRootPart")
				if part then
					local track = type(trackOf) == "function" and trackOf(part) or nil
					local velocity = (type(velocityOf) == "function" and velocityOf(part)) or (track and track.velocity) or Vector3.zero
					local offset = part.Position - root.Position
					local current = offset.Magnitude
					local relative = velocity - root.AssemblyLinearVelocity
					local lookahead = (offset + relative * CONFIG.AutoUse.Lookahead).Magnitude
					local closing = current - lookahead
					local teleportDistance = (track and track.teleports and #track.teleports > 0) and median(track.teleports) or nil

					local candidateDistance, eta = nil, nil
					if closing > 0.5 then
						candidateDistance, eta = lookahead, CONFIG.AutoUse.Lookahead
					elseif teleportDistance then
						candidateDistance, eta = teleportDistance, 0
					end
					if candidateDistance then
						local targetHumanoid = targetCharacter:FindFirstChildOfClass("Humanoid")
						local health = (track and track.health) or (targetHumanoid and targetHumanoid.Health) or math.huge
						local best, bestScore = nil, math.huge
						for _, weapon in ipairs(ladder) do
							local score = ttkFor(weapon, candidateDistance, health, held and held.Name)
							if score < bestScore then best, bestScore = weapon, score end
						end
						if best and eta < bestEta then bestWeapon, bestEta = best, eta end
					end
				end
			end
			if bestWeapon then ensureEquipped(bestWeapon) end
		end)
		return ok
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
			manageDeps()
			if requestedAuto and not engagedAuto and dependenciesMet() then
				engageAuto()
			elseif engagedAuto and not dependenciesMet() then
				disengageAuto("Silent Aim, Rapid Fire or Bullet TP was turned off")
			end
			acquire()
			preEquipScan()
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
		if type(s["auto.autoEnableDeps"]) == "boolean" then cfg.AutoEnableDeps = s["auto.autoEnableDeps"] end
		if type(s["auto.smartSelect"]) == "boolean" then cfg.SmartSelect = s["auto.smartSelect"] end
		if type(s["auto.preEquip"]) == "boolean" then cfg.PreEquip = s["auto.preEquip"] end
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
			if not wasRequested and not dependenciesMet() and not cfg.AutoEnableDeps then
				warn("[Frost/Auto] Auto Use is waiting: turn on Silent Aim, Rapid Fire and Bullet TP first (any key mode), or enable Auto Enable Requirements")
			end
		else
			disengageAuto()
		end
		wasRequested = requestedAuto
	end

	-- ====== module ======
	local rapidBind = api.makeBind(function(active)
		rapidWant.key = active
		evalRapid()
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
		bulletWant.panel = s["bullet.enabled"] == true
		evalBullet()
		applyAuto(s)
	end

	function module.Status()
		return {
			rapid = rapid ~= nil,
			bullet = env.FrostWebRewrite == rewriteShot,
			auto = engagedAuto,
			autoDeps = depsRequested, -- diagnostic: Auto Enable Requirements currently has an open request in
		}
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
