--!nonstrict
--[[
	rage1.lua - Silent Aim for the web panel (webbasedfrostclient/main/rage/rage1.lua).
	Fetched and started by frost_client.lua; it does nothing on its own. Every setting comes from the web panel.

	Returns function(api) -> { Apply(settings), Status(), Unload() }
		api.makeBind(onActive)  key binding helper from the main script (Hold / Toggle / Always)
		api.shared              table shared with rage2.lua; Silent Aim publishes shared.shot = { part, time, position }
														(rage2's Bullet TP reads it, so Bullet TP only does anything while Silent Aim runs)

	Panel settings used (names as in lib/schema.js):
		silent.enabled, silent.key, silent.mode, silent.targetPart, silent.wallCheck, silent.friendMode,
		silent.knockedCheck (the old "Ignore Ragdolled"), silent.maxDistance (0 = the equipped gun's Range)

	Ported from tabs/rage/rage1.lua of the FrostClient UI (Silent Aim, target pick, prediction) with the same game
	names. The UI's FOV circle, medic features and Auto Use link are not part of this module. The FOV radius is fixed
	at 200 px around the screen centre and prediction uses the UI's default numbers; neither is on the panel.

	Game-specific names carried over from the supplied script (NOT re-measured here):
		ReplicatedStorage.Modules.GunHandler (GetAim, Trace, ViewData, CastBullet)
		ReplicatedStorage.MainModule (CheckTeam, Ignored)
		tool children Ammo / Damage / Range, character BodyEffects "K.O" / "Dead"
	Not measured: Stats.Network.ServerStatsItem["Data Ping"] (pcall-guarded), whether the server rejects hit positions
	far from the hit part.
]]
return function(api)
	local Players = game:GetService("Players")
	local ReplicatedStorage = game:GetService("ReplicatedStorage")
	local RunService = game:GetService("RunService")
	local Stats = game:GetService("Stats")

	local shared = api.shared
	local player = Players.LocalPlayer

	local CONFIG = {
		TargetPart = "HumanoidRootPart", -- falls back to LowerTorso / HumanoidRootPart / UpperTorso / Head
		WallCheck = false,
		MaxDistance = nil,               -- nil = the equipped gun's Range value
		FriendsMode = false,
		IgnoreRagdolled = false,         -- the panel's "Knocked Check"
		FovRadius = 200,
		Ragdoll = { HumanoidStates = true, BallSocketConstraints = true },
		Prediction = {
			Enabled = true, LeadTime = 0.05, UsePing = true, PingFactor = 0.5, MaxLead = 0.35, MaxOffset = 25,
			IgnoreVertical = true, SmoothingTime = 0.08, MinSpeed = 1, ResetSpeed = 150,
		},
	}

	local session = nil -- non-nil while the hooks are installed
	local GunHandler, MainModule, original
	local friendCache, friendPending = {}, {}

	-- ====== target velocity tracking (position deltas, not AssemblyLinearVelocity) ======
	local tracks = setmetatable({}, { __mode = "k" }) -- [character] = { part, pos, t, vel }
	local pingSeconds, pingStamp = 0, 0

	local function refreshPing(now)
		if now - pingStamp < 0.5 then return end
		pingStamp = now
		local ok, value = pcall(function()
			return Stats.Network.ServerStatsItem["Data Ping"]:GetValue()
		end)
		if ok and type(value) == "number" and value == value and value >= 0 then
			pingSeconds = value / 1000
		end
	end

	local function updateTracks(now)
		refreshPing(now)
		local cfg = CONFIG.Prediction
		local tau = math.max(cfg.SmoothingTime, 0.001)
		for _, other in ipairs(Players:GetPlayers()) do
			local character = other ~= player and other.Character or nil
			local root = character and character:FindFirstChild("HumanoidRootPart")
			if root then
				local position = root.Position
				local track = tracks[character]
				if track and track.part == root then
					local dt = now - track.t
					if dt > 1e-4 then
						if dt > 0.5 then
							track.vel = Vector3.zero
						else
							local sample = (position - track.pos) / dt
							if sample.Magnitude > cfg.ResetSpeed then
								track.vel = Vector3.zero
							else
								track.vel = track.vel:Lerp(sample, 1 - math.exp(-dt / tau))
							end
						end
						track.pos, track.t = position, now
					end
				else
					tracks[character] = { part = root, pos = position, t = now, vel = Vector3.zero }
				end
			end
		end
	end

	local function velocityOf(part)
		local track = part and tracks[part.Parent]
		return track and track.vel or Vector3.zero
	end

	local function predictPosition(part)
		local position = part.Position
		local cfg = CONFIG.Prediction
		if not cfg.Enabled then return position end
		local velocity = velocityOf(part)
		if cfg.IgnoreVertical then velocity = Vector3.new(velocity.X, 0, velocity.Z) end
		if velocity.Magnitude < cfg.MinSpeed then return position end
		local lead = cfg.LeadTime
		if cfg.UsePing then lead += pingSeconds * cfg.PingFactor end
		lead = math.clamp(lead, 0, cfg.MaxLead)
		local offset = velocity * lead
		if offset.Magnitude > cfg.MaxOffset then offset = offset.Unit * cfg.MaxOffset end
		return position + offset
	end

	-- ====== game queries ======
	local function equippedGun()
		local character = player.Character
		local tool = character and character:FindFirstChildOfClass("Tool")
		if tool and tool:FindFirstChild("Ammo") and tool:FindFirstChild("Damage") and tool:FindFirstChild("Range") then
			return tool
		end
		return nil
	end

	local function weaponRange(tool)
		if CONFIG.MaxDistance then return CONFIG.MaxDistance end
		local range = tool and tool:FindFirstChild("Range")
		local value = range and tonumber(range.Value) or 200
		if player:GetAttribute("AimbotInfRange") == true then value = math.max(value, 5000) end
		return value
	end

	local function queryFriend(other) -- IsFriendsWith yields: own thread, cached per userId
		local userId = other.UserId
		if friendCache[userId] ~= nil or friendPending[userId] then return end
		friendPending[userId] = true
		task.spawn(function()
			local ok, result = pcall(player.IsFriendsWith, player, userId)
			if ok then friendCache[userId] = result == true end
			friendPending[userId] = nil
		end)
	end

	local function isRagdolled(character, humanoid)
		local ragdoll = CONFIG.Ragdoll
		if ragdoll.HumanoidStates then
			local state = humanoid:GetState()
			if state == Enum.HumanoidStateType.Ragdoll
				or state == Enum.HumanoidStateType.Physics
				or state == Enum.HumanoidStateType.FallingDown
				or humanoid.PlatformStand then
				return true
			end
		end
		if ragdoll.BallSocketConstraints and character:FindFirstChildWhichIsA("BallSocketConstraint", true) then
			return true
		end
		return false
	end

	local function isTargetable(other)
		if other == player then return false end
		if CONFIG.FriendsMode then
			local isFriend = friendCache[other.UserId]
			if isFriend == nil then
				queryFriend(other)
				return false -- status not known yet: do not risk shooting a friend
			end
			if isFriend then return false end
		end
		local character = other.Character
		if not character then return false end
		local humanoid = character:FindFirstChildOfClass("Humanoid")
		if not humanoid or humanoid.Health <= 0 then return false end
		local effects = character:FindFirstChild("BodyEffects")
		local knockedOut = effects and effects:FindFirstChild("K.O")
		local dead = effects and effects:FindFirstChild("Dead")
		if (knockedOut and knockedOut.Value) or (dead and dead.Value) then return false end
		if CONFIG.IgnoreRagdolled and isRagdolled(character, humanoid) then return false end
		if character:FindFirstChildOfClass("ForceField")
			or character:GetAttribute("ShazamActive")
			or character:GetAttribute("Intangible")
			or character:GetAttribute("GhostPhased") then
			return false
		end
		local okTeam, sameTeam = pcall(MainModule.CheckTeam, player, other)
		if okTeam and sameTeam then return false end
		return true
	end

	local function targetPartOf(character)
		return character:FindFirstChild(CONFIG.TargetPart)
			or character:FindFirstChild("LowerTorso")
			or character:FindFirstChild("HumanoidRootPart")
			or character:FindFirstChild("UpperTorso")
			or character:FindFirstChild("Head")
	end

	local function isVisible(character, part)
		local camera = workspace.CurrentCamera
		if not camera then return true end
		local origin = camera.CFrame.Position
		local ignore = { player.Character }
		for _, instance in ipairs(MainModule.Ignored or {}) do table.insert(ignore, instance) end
		local ok, result = pcall(GunHandler.CastBullet, origin, part.Position - origin, ignore)
		if not ok then return true end
		return result == nil or result.Instance:IsDescendantOf(character)
	end

	local function pickTarget(origin, range)
		local camera = workspace.CurrentCamera
		if not camera then return nil end
		local viewport = camera.ViewportSize
		local center = Vector2.new(viewport.X / 2, viewport.Y / 2)
		local bestPart, bestDistance = nil, math.huge
		for _, other in ipairs(Players:GetPlayers()) do
			if isTargetable(other) then
				local character = other.Character
				local part = targetPartOf(character)
				if part and (part.Position - origin).Magnitude <= range then
					local screen = camera:WorldToViewportPoint(part.Position)
					if screen.Z > 0 then
						local distance = (Vector2.new(screen.X, screen.Y) - center).Magnitude
						if distance <= CONFIG.FovRadius and distance < bestDistance
							and (not CONFIG.WallCheck or isVisible(character, part)) then
							bestPart, bestDistance = part, distance
						end
					end
				end
			end
		end
		return bestPart
	end

	-- ====== wrappers (each falls through to the original once the session is gone) ======
	local function wrappedGetAim(origin, ...)
		local direction, magnitude = original.GetAim(origin, ...)
		if not session then return direction, magnitude end
		local tool = equippedGun()
		if tool and typeof(origin) == "Vector3" then
			local part = pickTarget(origin, weaponRange(tool))
			if part then
				local aim = predictPosition(part)
				local delta = aim - origin
				if delta.Magnitude > 0.001 then
					shared.shot = { part = part, time = os.clock(), position = aim }
					return delta.Unit, delta.Magnitude
				end
			end
		end
		shared.shot = nil
		return direction, magnitude
	end

	local function wrappedTrace(self, ...)
		if session and type(self) == "table" and equippedGun() and self.Shooter == player.Character then
			local origin = self.ForcedOrigin
			if typeof(origin) == "Vector3" then
				local part = pickTarget(origin, CONFIG.MaxDistance or tonumber(self.Range) or 200)
				if part then
					local aim = predictPosition(part)
					local normal = Vector3.new(0, 1, 0)
					self.AimPosition, self.Hit, self.Normal, self.AimLockPart = aim, part, normal, nil
					return aim, part, normal
				end
			end
		end
		return original.Trace(self, ...)
	end

	local function wrappedViewData(...)
		local data = original.ViewData(...)
		local shot = shared.shot
		if session and data and shot and shot.part.Parent and os.clock() - shot.time < 0.25 then
			local rayOrigin = data[2]
			local aim = shot.position or shot.part.Position
			local delta = aim - rayOrigin
			if delta.Magnitude > 0.001 then
				return { data[1], rayOrigin, delta.Unit, aim }
			end
		end
		return data
	end

	-- ====== install / uninstall ======
	local function loadModules()
		local modules = ReplicatedStorage:FindFirstChild("Modules")
		local gunScript = modules and modules:FindFirstChild("GunHandler")
		local mainScript = ReplicatedStorage:FindFirstChild("MainModule")
		if not (gunScript and mainScript) then return nil end
		local okGun, gun = pcall(require, gunScript)
		local okMain, main = pcall(require, mainScript)
		if okGun and okMain and type(gun) == "table" and type(main) == "table" then return gun, main end
		return nil
	end

	local function uninstall()
		local current = session
		if not current then return end
		session = nil
		for _, connection in ipairs(current.connections) do connection:Disconnect() end
		if GunHandler.GetAim == wrappedGetAim then GunHandler.GetAim = original.GetAim end
		if GunHandler.Trace == wrappedTrace then GunHandler.Trace = original.Trace end
		if GunHandler.ViewData == wrappedViewData then GunHandler.ViewData = original.ViewData end
		shared.shot = nil
		table.clear(tracks)
	end

	local function install()
		if session then return true end
		local gun, main = loadModules()
		if not gun then
			warn("[Frost/Silent] could not load GunHandler/MainModule; silent aim was not installed")
			return false
		end
		if type(gun.GetAim) ~= "function" or type(gun.Trace) ~= "function" or type(gun.ViewData) ~= "function" then
			warn("[Frost/Silent] GunHandler.GetAim/Trace/ViewData are not all functions; silent aim was not installed")
			return false
		end
		GunHandler, MainModule = gun, main
		original = { GetAim = gun.GetAim, Trace = gun.Trace, ViewData = gun.ViewData }

		local current = { connections = {} }
		session = current
		GunHandler.GetAim = wrappedGetAim
		GunHandler.Trace = wrappedTrace
		GunHandler.ViewData = wrappedViewData

		table.insert(current.connections, RunService.Heartbeat:Connect(function()
			updateTracks(os.clock())
		end))
		task.spawn(function()
			while session == current do
				if CONFIG.FriendsMode then
					for _, other in ipairs(Players:GetPlayers()) do
						if other ~= player then queryFriend(other) end
					end
				end
				task.wait(1)
			end
		end)
		return true
	end

	local bind = api.makeBind(function(active)
		if active then install() else uninstall() end
	end)

	local module = {}

	function module.Apply(s)
		CONFIG.TargetPart = s["silent.targetPart"]
		CONFIG.WallCheck = s["silent.wallCheck"] == true
		CONFIG.FriendsMode = s["silent.friendMode"] == true
		CONFIG.IgnoreRagdolled = s["silent.knockedCheck"] == true
		local maxDistance = s["silent.maxDistance"]
		CONFIG.MaxDistance = (type(maxDistance) == "number" and maxDistance > 0) and maxDistance or nil
		bind.Set(s["silent.enabled"] == true, s["silent.key"], s["silent.mode"])
	end

	function module.Status()
		return { silent = session ~= nil }
	end

	function module.Unload()
		bind.Destroy()
		uninstall()
	end

	return module
end
