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
		FOV circle: silent.fovVisible, silent.fovRadius (px, also the targeting radius), silent.fovFollowCursor,
		silent.fovOnlyWithGun, silent.fovFilled, silent.fovOpacity (percent), silent.fovColor ("#rrggbb"),
		silent.fovSyncEsp (true: the circle takes the live Name ESP colour, animation included, instead of fovColor)
		Prediction: silent.predMethod ("Fit" | "Delta" | "Off"), silent.predLeadMs, silent.predWindowMs (Fit),
		silent.predHoldMs (teleport hold), silent.predVertical
		auto.teleportDistance (owned by rage2.lua's Auto Use panel section, read here too: the teleport-detect
		distance threshold used by Smart Weapon Select's target tracking, see shared.trackOf below)

	Ported from tabs/rage/rage1.lua of the FrostClient UI (Silent Aim, target pick, prediction, FOV circle) with the
	same game names. The UI's medic features and Auto Use link are not part of this module. The prediction itself is
	reworked (see "target tracking and prediction" below); its main numbers are on the panel and all are uncalibrated. FOV circle thickness (1.5) and the faint fill (0.08) are fixed as in the UI.

	Auto Use contract with rage2.lua (api.shared): this module sets shared.select (live { Mode, RotateInterval }),
	shared.aimOn, shared.pickMarked(origin, range), shared.velocityOf(part) and shared.trackOf(part) while Silent
	Aim is installed; it reads shared.getTargets() (players Auto Use shoots at) and shared.autoOn (prefer those
	players over the FOV pick). It also exposes shared.requestAim(on), independent of Silent Aim being installed,
	so rage2.lua's Auto Enable Requirements can ask Silent Aim to run without going through its own key binding.

	shared.requestAim(on): Silent Aim now runs while EITHER its own key binding (Hold/Toggle/Always) wants it on,
	OR the last shared.requestAim(true) call wants it on and no shared.requestAim(false) has followed. This means
	turning off Auto Enable Requirements never turns off a Silent Aim you switched on yourself, and the reverse.

	shared.trackOf(part) -> { velocity, health, teleports } or nil, read by rage2.lua's Smart Weapon Select. It is
	built from the same per-player tracking this module already does for velocity prediction (the `tracks` table
	below), extended with the target's last known Humanoid.Health and a short log of recent teleports. A "teleport"
	is a position jump that is both faster than the existing ResetSpeed gate (150 studs/s, already used to reject
	noise from the velocity smoother) and at least silent.auto.teleportDistance studs (CONFIG.Prediction.TeleportDistance,
	default 20, settable from the panel as auto.teleportDistance). teleports holds the distance (studs from you)
	the target was at right after each such jump, for roughly the last 3 seconds, oldest first; rage2.lua uses the
	median of these to estimate where a target that keeps teleporting near you is likely to land next. This is only
	ever as good as "the next jump lands somewhere like the recent ones" -- it is a heuristic, not a measurement of
	the game's own teleport logic, which is unknown.

	FOV colour sync: it reads shared.getEspColor() (set by frost_client.lua from esp.lua) every frame while
	silent.fovSyncEsp is on. Without that function, or before esp.lua has produced a colour, it uses silent.fovColor.

	The FOV circle exists only while Silent Aim is installed (same as the UI): with key mode Hold or Toggle it is drawn
	only while the key has switched Silent Aim on. It uses the Drawing library when the executor has it, otherwise a
	ScreenGui ring.

	Game-specific names carried over from the supplied script (NOT re-measured here):
		ReplicatedStorage.Modules.GunHandler (GetAim, Trace, ViewData, CastBullet)
		ReplicatedStorage.MainModule (CheckTeam, Ignored)
		tool children Ammo / Damage / Range, character BodyEffects "K.O" / "Dead"
	Not measured: Stats.Network.ServerStatsItem["Data Ping"] (pcall-guarded), whether the server rejects hit positions
	far from the hit part, whether a detected "teleport" is really the game's own teleport or just a very fast dash.
]]
return function(api)
	local Players = game:GetService("Players")
	local ReplicatedStorage = game:GetService("ReplicatedStorage")
	local RunService = game:GetService("RunService")
	local Stats = game:GetService("Stats")
	local UserInputService = game:GetService("UserInputService")

	local shared = api.shared
	local player = Players.LocalPlayer


	local CONFIG = {
		TargetPart = "HumanoidRootPart", -- falls back to LowerTorso / HumanoidRootPart / UpperTorso / Head
		WallCheck = false,
		MaxDistance = nil,               -- nil = the equipped gun's Range value
		FriendsMode = false,
		IgnoreRagdolled = false,         -- the panel's "Knocked Check"
		FOV = {
			Radius = 200, FollowCursor = false, Visible = false, OnlyWhenGunEquipped = false,
			Opacity = 0.45, Thickness = 1.5, Filled = false, FillOpacity = 0.08, Color = Color3.new(0, 0, 0),
			SyncEsp = false,             -- true: the circle follows the live Name ESP colour
		},
		Ragdoll = { HumanoidStates = true, BallSocketConstraints = true },
		Select = { Mode = "Nearest", RotateInterval = 2.5 }, -- Auto Use's multi-target pick; written by rage2.lua
		Prediction = {
			Enabled = true,
			Method = "Fit",        -- "Fit" | "Delta" | "Off", see the tracking section
			WindowSeconds = 0.25,  -- Fit: how much recent movement the line is fitted through; UNCALIBRATED
			LeadTime = 0.05,       -- s of lead before the ping term; UNCALIBRATED, tune in game
			UsePing = true, PingFactor = 0.5, -- lead += smoothed ping * PingFactor; UNCALIBRATED
			MaxLead = 0.35, MaxOffset = 25,
			Vertical = false,      -- lead the Y axis too (jumps and falls overshoot when on)
			SmoothingTime = 0.08,  -- Delta only
			MinSpeed = 1,
			ResetSpeed = 150,      -- studs/s; a faster apparent move is a teleport or noise, never a velocity
			TeleportDistance = 20, -- studs; with ResetSpeed it flags a teleport for shared.trackOf and the aim hold
			TeleportHold = 0.35,   -- s after a teleport with no lead; aims at the middle of recent landings instead
		},
	}

	shared.select = CONFIG.Select
	shared.aimOn = false

	local session = nil -- non-nil while the hooks are installed
	local GunHandler, MainModule, original
	local friendCache, friendPending = {}, {}

	-- ====== target tracking and prediction ======
	-- One record per character: the distinct positions seen recently, a velocity estimate, the last health and a log
	-- of teleports. Everything that predicts or scores targets (predictPosition here, Smart Weapon Select in rage2.lua
	-- through shared.velocityOf / shared.trackOf) reads the same record, so they cannot disagree.
	--
	-- Velocity comes from observed positions, never from the part's Velocity properties: public descriptions of "velocity
	-- desync" scripts say they feed fake velocity into the character, and position history is the one thing that cannot
	-- be faked cheaply.
	--
	-- Prediction methods (silent.predMethod):
	--   Fit   least-squares line through the distinct positions of the last WindowSeconds, evaluated at "now". Averaging
	--         over a window removes jitter-style anti-aim and the stair-stepping of replicated positions. Right after a
	--         teleport it stops leading (velocity is meaningless) and, if the target keeps landing in the same area,
	--         aims at the middle of those landing spots instead of the last one.
	--   Delta per-frame position change, exponentially smoothed. This is the previous behaviour, kept so the two can be
	--         compared in game.
	--   Off   aim at the position as replicated, no lead.
	local SAMPLE_CAP = 24
	local STALE_AFTER = 0.15     -- s without a new distinct position before a target counts as standing still
	local CLUSTER_RADIUS = 18    -- studs; landings farther than this from the latest one are not averaged with it
	local CENTROID_WINDOW = 0.8  -- s of landings that may be averaged
	local MAX_BASE_SHIFT = 25    -- studs; a fitted/averaged base farther than this from the raw position is discarded

	-- track = { part, pos, t, dvel, samples, lastMove, health, teleports, landings, holdUntil, fitVel, fitBase }
	local tracks = setmetatable({}, { __mode = "k" }) -- [character] = track
	local pingSeconds, pingStamp = 0, 0

	local function push(list, item, cap)
		list[#list + 1] = item
		if #list > cap then table.remove(list, 1) end
	end

	local function refreshPing(now)
		if now - pingStamp < 0.5 then return end
		pingStamp = now
		local ok, value = pcall(function()
			return Stats.Network.ServerStatsItem["Data Ping"]:GetValue()
		end)
		if ok and type(value) == "number" and value == value and value >= 0 then
			local seconds = value / 1000
			-- smoothed so one spike does not move every shot's lead
			pingSeconds = pingSeconds == 0 and seconds or pingSeconds + (seconds - pingSeconds) * 0.3
		end
	end

	-- Least-squares line p = base + slope * (t - now) through the samples of the last `window` seconds. Returns nil when
	-- there is too little to trust (fewer than 3 samples or less than 40 ms between the first and last).
	local function fitWindow(samples, now, window)
		local n, sumT, sumT2 = 0, 0, 0
		local sumP, sumTP = Vector3.zero, Vector3.zero
		local first = nil
		for i = #samples, 1, -1 do
			local s = samples[i]
			if now - s.t > window then break end
			local tt = s.t - now
			n += 1
			sumT += tt
			sumT2 += tt * tt
			sumP += s.p
			sumTP += s.p * tt
			first = s.t
		end
		if n < 3 or not first or samples[#samples].t - first < 0.04 then return nil end
		local denom = n * sumT2 - sumT * sumT
		if denom < 1e-9 then return nil end
		local slope = (sumTP * n - sumP * sumT) / denom
		local base = (sumP - slope * sumT) / n
		return slope, base
	end

	-- Middle of the recent landing spots that lie near the latest one; nil with fewer than two of them. Landings far from
	-- the latest (e.g. a hop out to the void and back) are left out so they cannot drag the average into empty space.
	local function landingCentroid(track, now)
		local list = track.landings
		local latest = list[#list]
		if not latest or now - latest.t > CENTROID_WINDOW then return nil end
		local sum, count = Vector3.zero, 0
		for i = #list, 1, -1 do
			local l = list[i]
			if now - l.t > CENTROID_WINDOW then break end
			if (l.p - latest.p).Magnitude <= CLUSTER_RADIUS then
				sum += l.p
				count += 1
			end
		end
		if count < 2 then return nil end
		return sum / count
	end

	-- fitVel / fitBase for the Fit method: (0, nil) means "no lead, use the raw position"
	local function solve(track, now)
		track.fitVel, track.fitBase = Vector3.zero, nil
		if now < track.holdUntil then
			track.fitBase = landingCentroid(track, now)
			return
		end
		local samples = track.samples
		local last = samples[#samples]
		if not last or now - last.t > STALE_AFTER then return end
		local slope, base = fitWindow(samples, now, CONFIG.Prediction.WindowSeconds)
		if not slope or slope.Magnitude > CONFIG.Prediction.ResetSpeed then return end
		track.fitVel, track.fitBase = slope, base
	end

	local function updateTracks(now)
		refreshPing(now)
		local cfg = CONFIG.Prediction
		local tau = math.max(cfg.SmoothingTime, 0.001)
		local localCharacter = player.Character
		local localRoot = localCharacter and localCharacter:FindFirstChild("HumanoidRootPart")
		for _, other in ipairs(Players:GetPlayers()) do
			local character = other ~= player and other.Character or nil
			local root = character and character:FindFirstChild("HumanoidRootPart")
			if root then
				local position = root.Position
				local humanoid = character:FindFirstChildOfClass("Humanoid")
				local health = humanoid and humanoid.Health or nil
				local track = tracks[character]
				if track and track.part == root then
					local dt = now - track.t
					if dt > 1e-4 then
						local moved = (position - track.pos).Magnitude
						if dt > 0.5 then
							track.dvel = Vector3.zero
							table.clear(track.samples) -- too long a gap to connect the two sides of it
						else
							local sample = (position - track.pos) / dt
							if sample.Magnitude > cfg.ResetSpeed then
								track.dvel = Vector3.zero
								if moved >= cfg.TeleportDistance then
									-- a teleport: log how close it landed to us, remember where, restart the window
									if localRoot then
										push(track.teleports, { time = now, distance = (position - localRoot.Position).Magnitude }, 12)
									end
									push(track.landings, { t = now, p = position }, 8)
									track.holdUntil = now + cfg.TeleportHold
									table.clear(track.samples)
								end
							else
								track.dvel = track.dvel:Lerp(sample, 1 - math.exp(-dt / tau))
							end
						end
						if moved > 1e-3 then
							push(track.samples, { t = now, p = position }, SAMPLE_CAP)
							track.lastMove = now
						end
						track.pos, track.t = position, now
					end
					if health then track.health = health end
				else
					track = {
						part = root, pos = position, t = now, dvel = Vector3.zero,
						samples = { { t = now, p = position } }, lastMove = now, health = health,
						teleports = {}, landings = {}, holdUntil = 0, fitVel = Vector3.zero, fitBase = nil,
					}
					tracks[character] = track
				end
				solve(track, now)
			end
		end
	end

	local function selectedVelocity(track)
		local method = CONFIG.Prediction.Method
		if method == "Fit" then return track.fitVel end
		if method == "Delta" then return track.dvel end
		return Vector3.zero
	end

	-- What rage2.lua reads. Unlike the aim, it keeps working when the aim method is "Off": Auto Use's weapon scoring still
	-- needs to know whether a target is closing in, so "Off" reads the Fit estimate here.
	local function sharedVelocity(track)
		if CONFIG.Prediction.Method == "Delta" then return track.dvel end
		return track.fitVel
	end

	local function velocityOf(part)
		local track = part and tracks[part.Parent]
		return track and sharedVelocity(track) or Vector3.zero
	end

	-- { velocity, health, teleports } for the character that owns `part`, or nil if it isn't tracked yet.
	-- teleports is a plain array of distances (studs from you), oldest first, filtered to roughly the last 3
	-- seconds at read time; the cap of 12 stored entries above just bounds memory, not the window.
	local function trackOf(part)
		local track = part and tracks[part.Parent]
		if not track then return nil end
		local now = os.clock()
		local teleports = {}
		for _, entry in ipairs(track.teleports) do
			if now - entry.time <= 3 then teleports[#teleports + 1] = entry.distance end
		end
		return { velocity = sharedVelocity(track), health = track.health or math.huge, teleports = teleports }
	end

	-- Where to aim: the base position (fitted or averaged when the method has one, otherwise the raw position) plus
	-- velocity * lead. lead = LeadTime + smoothed ping * PingFactor, capped at MaxLead; the ping term stands in for
	-- the time the position you see is already old plus the time your shot needs to arrive.
	local function predictPosition(part)
		local cfg = CONFIG.Prediction
		local position = part.Position
		if not cfg.Enabled or cfg.Method == "Off" then return position end
		local track = tracks[part.Parent]
		local base = position
		if cfg.Method == "Fit" and track and track.fitBase and (track.fitBase - position).Magnitude <= MAX_BASE_SHIFT then
			base = track.fitBase
		end
		local velocity = track and selectedVelocity(track) or Vector3.zero
		if not cfg.Vertical then velocity = Vector3.new(velocity.X, 0, velocity.Z) end
		if velocity.Magnitude < cfg.MinSpeed then return base end
		local lead = cfg.LeadTime
		if cfg.UsePing then lead += pingSeconds * cfg.PingFactor end
		lead = math.clamp(lead, 0, cfg.MaxLead)
		local offset = velocity * lead
		if offset.Magnitude > cfg.MaxOffset then offset = offset.Unit * cfg.MaxOffset end
		return base + offset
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

	-- centre of the FOV circle and of the targeting area: the mouse when "follows cursor" is on and the mouse is
	-- inside the viewport, otherwise the screen centre
	local function fovCenter(camera)
		local viewport = camera.ViewportSize
		if CONFIG.FOV.FollowCursor then
			local ok, mouse = pcall(UserInputService.GetMouseLocation, UserInputService)
			if ok and typeof(mouse) == "Vector2"
				and mouse.X >= 0 and mouse.Y >= 0
				and mouse.X <= viewport.X and mouse.Y <= viewport.Y then
				return mouse
			end
		end
		return Vector2.new(viewport.X / 2, viewport.Y / 2)
	end

	local function pickInFov(origin, range)
		local camera = workspace.CurrentCamera
		if not camera then return nil end
		local center = fovCenter(camera)
		local radius = CONFIG.FOV.Radius
		local bestPart, bestDistance = nil, math.huge
		for _, other in ipairs(Players:GetPlayers()) do
			if isTargetable(other) then
				local character = other.Character
				local part = targetPartOf(character)
				if part and (part.Position - origin).Magnitude <= range then
					local screen = camera:WorldToViewportPoint(part.Position)
					if screen.Z > 0 then
						local distance = (Vector2.new(screen.X, screen.Y) - center).Magnitude
						if distance <= radius and distance < bestDistance
							and (not CONFIG.WallCheck or isVisible(character, part)) then
							bestPart, bestDistance = part, distance
						end
					end
				end
			end
		end
		return bestPart
	end

	-- ====== marked targets (Auto Use): shared.getTargets() lists the players to shoot at ======
	local function gatherMarked(origin, range)
		local out = {}
		if type(shared.getTargets) ~= "function" then return out end
		local ok, marked = pcall(shared.getTargets)
		if not (ok and type(marked) == "table") then return out end
		for _, other in ipairs(marked) do
			if typeof(other) == "Instance" and other:IsA("Player") and isTargetable(other) then
				local character = other.Character
				local part = targetPartOf(character)
				if part then
					local distance = (part.Position - origin).Magnitude
					if distance <= range and (not CONFIG.WallCheck or isVisible(character, part)) then
						local humanoid = character:FindFirstChildOfClass("Humanoid")
						out[#out + 1] = {
							player = other, part = part, distance = distance,
							health = humanoid and humanoid.Health or math.huge,
						}
					end
				end
			end
		end
		return out
	end

	-- The stateful modes keep one `selected` record, so every caller agrees on the same player.
	local selected = { player = nil, since = 0, mode = nil }
	local function pickMarked(origin, range)
		local list = gatherMarked(origin, range)
		if #list == 0 then
			selected.player = nil
			return nil
		end
		local mode = CONFIG.Select.Mode
		if selected.mode ~= mode then
			selected.player, selected.since, selected.mode = nil, 0, mode
		end
		local now = os.clock()
		local best = nil
		if mode == "Lowest Health" then
			for _, entry in ipairs(list) do
				if not best or entry.health < best.health
					or (entry.health == best.health and entry.distance < best.distance) then
					best = entry
				end
			end
		elseif mode == "Stick Until Dead" or mode == "Rotate" then
			local current = nil
			for _, entry in ipairs(list) do
				if entry.player == selected.player then
					current = entry
					break
				end
			end
			local expired = mode == "Rotate" and current ~= nil and now - selected.since >= CONFIG.Select.RotateInterval
			if current and not expired then
				best = current
			else
				if mode == "Rotate" and selected.player then
					table.sort(list, function(a, b) return a.player.UserId < b.player.UserId end)
					for _, entry in ipairs(list) do
						if entry.player.UserId > selected.player.UserId then
							best = entry
							break
						end
					end
					best = best or list[1]
				else
					for _, entry in ipairs(list) do
						if not best or entry.distance < best.distance then best = entry end
					end
				end
				selected.player, selected.since = best.player, now
			end
		else -- "Nearest"
			for _, entry in ipairs(list) do
				if not best or entry.distance < best.distance then best = entry end
			end
		end
		return best and best.part or nil
	end

	-- while Auto Use is engaged the marked players come first; with none in range the FOV pick still applies
	local function pickTarget(origin, range)
		if shared.autoOn then
			local part = pickMarked(origin, range)
			if part then return part end
		end
		return pickInFov(origin, range)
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

	-- ====== FOV circle: Drawing library when present, otherwise a ScreenGui ring (same as the UI's rage1.lua) ======
	-- style(fov, color): color is the colour to draw with (fov.Color when nil)
	local function createDrawingCircle()
		if type(Drawing) == "table" and type(Drawing.new) == "function" then
			local okDraw, circle = pcall(Drawing.new, "Circle")
			if okDraw and circle then
				circle.NumSides = 64
				circle.Visible = false
				return {
					style = function(fov, color)
						circle.Color = color or fov.Color
						circle.Thickness = fov.Thickness
						circle.Filled = fov.Filled
						circle.Transparency = fov.Filled and fov.FillOpacity or fov.Opacity -- Drawing: 1 = opaque
					end,
					update = function(center, radius, visible)
						circle.Position = center
						circle.Radius = radius
						circle.Visible = visible
					end,
					destroy = function()
						pcall(function() circle:Remove() end)
					end,
				}
			end
		end
		return nil
	end

	local function createGuiCircle()
		local gui = Instance.new("ScreenGui")
		gui.Name = "FrostSilentFov"
		gui.IgnoreGuiInset = true
		gui.ResetOnSpawn = false
		gui.DisplayOrder = 10000
		local frame = Instance.new("Frame")
		frame.AnchorPoint = Vector2.new(0.5, 0.5)
		frame.BorderSizePixel = 0
		frame.Visible = false
		frame.Parent = gui
		local corner = Instance.new("UICorner")
		corner.CornerRadius = UDim.new(1, 0)
		corner.Parent = frame
		local stroke = Instance.new("UIStroke")
		stroke.Parent = frame
		local okHui, hui = pcall(function() return gethui() end)
		local parent = (okHui and typeof(hui) == "Instance") and hui or game:GetService("CoreGui")
		if not pcall(function() gui.Parent = parent end) or gui.Parent ~= parent then
			gui.Parent = player:WaitForChild("PlayerGui")
		end
		return {
			kind = "ScreenGui",
			style = function(fov, color)
				local c = color or fov.Color
				frame.BackgroundColor3 = c
				frame.BackgroundTransparency = fov.Filled and (1 - fov.FillOpacity) or 1
				stroke.Color = c
				stroke.Thickness = fov.Thickness
				stroke.Transparency = 1 - fov.Opacity
				stroke.Enabled = not fov.Filled
			end,
			update = function(center, radius, visible)
				frame.Position = UDim2.fromOffset(center.X, center.Y)
				frame.Size = UDim2.fromOffset(radius * 2, radius * 2)
				frame.Visible = visible
			end,
			destroy = function()
				gui:Destroy()
			end,
		}
	end

	-- Native ScreenGui ring first (behaves the same on every executor), Drawing only when that cannot be built.
	local function createCircle()
		local ok, circle = pcall(createGuiCircle)
		if ok and circle then return circle end
		warn("[Frost/Silent] ScreenGui FOV ring failed (" .. tostring(circle) .. "), trying Drawing")
		circle = createDrawingCircle()
		if circle then circle.kind = "Drawing" end
		return circle
	end

	-- the colour the circle should have right now: the live Name ESP colour when synced and available,
	-- otherwise the panel's FOV Color
	local function liveColor()
		local fov = CONFIG.FOV
		if fov.SyncEsp and type(shared.getEspColor) == "function" then
			local ok, color = pcall(shared.getEspColor)
			if ok and typeof(color) == "Color3" then return color end
		end
		return fov.Color
	end

	-- The circle is owned by the module, not by the Silent Aim session: it shows whenever "Show FOV" is on, even
	-- with Silent Aim off, in Hold/Toggle mode before the key is pressed, or when the GunHandler hooks failed to install.
	local fovCircle = { circle = nil, color = nil, conn = nil, warned = false }

	local function restyle()
		if fovCircle.circle then
			fovCircle.color = liveColor()
			fovCircle.circle.style(CONFIG.FOV, fovCircle.color)
		end
	end

	local function stopFov()
		if fovCircle.conn then fovCircle.conn:Disconnect() end
		if fovCircle.circle then fovCircle.circle.destroy() end
		fovCircle.conn, fovCircle.circle, fovCircle.color = nil, nil, nil
	end

	local function ensureFov()
		if fovCircle.circle then return end
		local ok, circle = pcall(createCircle)
		if not ok or not circle then
			if not fovCircle.warned then
				fovCircle.warned = true
				warn("[Frost/Silent] could not create the FOV circle: " .. tostring(circle or "no ScreenGui and no Drawing library"))
			end
			return
		end
		fovCircle.circle = circle
		restyle()
		fovCircle.conn = RunService.RenderStepped:Connect(function()
			local c = fovCircle.circle
			if not c then return end
			local camera = workspace.CurrentCamera
			local fov = CONFIG.FOV
			if not camera then
				c.update(Vector2.zero, fov.Radius, false)
				return
			end
			local color = liveColor()
			if color ~= fovCircle.color then
				fovCircle.color = color
				c.style(fov, color)
			end
			local visible = fov.Visible and (not fov.OnlyWhenGunEquipped or equippedGun() ~= nil)
			c.update(fovCenter(camera), fov.Radius, visible)
		end)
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
		shared.aimOn = false -- Auto Use (rage2.lua) depends on this; must drop the moment Silent Aim stops
		shared.pickMarked = nil
		shared.velocityOf = nil
		shared.trackOf = nil
		selected.player = nil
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
		shared.pickMarked = pickMarked
		shared.velocityOf = velocityOf
		shared.trackOf = trackOf
		shared.aimOn = true
		return true
	end

	-- aimWant.key: your own key binding (Hold/Toggle/Always) wants Silent Aim on. aimWant.auto: rage2.lua's Auto
	-- Enable Requirements wants it on, through shared.requestAim. Runs while either is true, stops only when both
	-- are false, so Auto Use turning off never switches off a Silent Aim you turned on yourself, and the reverse.
	local aimWant = { key = false, auto = false }
	local function evalAim()
		if aimWant.key or aimWant.auto then install() else uninstall() end
	end
	local bind = api.makeBind(function(active)
		aimWant.key = active
		evalAim()
	end)
	shared.requestAim = function(on)
		aimWant.auto = on and true or false
		evalAim()
		return session ~= nil
	end

	local function parseHex(text) -- "#rrggbb" -> Color3, nil when malformed
		if type(text) ~= "string" then return nil end
		local r, g, b = text:match("^#(%x%x)(%x%x)(%x%x)$")
		if not r then return nil end
		return Color3.fromRGB(tonumber(r, 16), tonumber(g, 16), tonumber(b, 16))
	end

	local module = {}

	function module.Apply(s)
		CONFIG.TargetPart = s["silent.targetPart"]
		CONFIG.WallCheck = s["silent.wallCheck"] == true
		CONFIG.FriendsMode = s["silent.friendMode"] == true
		CONFIG.IgnoreRagdolled = s["silent.knockedCheck"] == true
		local maxDistance = s["silent.maxDistance"]
		CONFIG.MaxDistance = (type(maxDistance) == "number" and maxDistance > 0) and maxDistance or nil

		local teleportDistance = s["auto.teleportDistance"]
		if type(teleportDistance) == "number" and teleportDistance == teleportDistance and teleportDistance >= 1 then
			CONFIG.Prediction.TeleportDistance = teleportDistance
		end

		local prediction = CONFIG.Prediction
		local method = s["silent.predMethod"]
		if method == "Fit" or method == "Delta" or method == "Off" then prediction.Method = method end
		local leadMs = s["silent.predLeadMs"]
		if type(leadMs) == "number" and leadMs == leadMs and leadMs >= 0 then prediction.LeadTime = math.min(leadMs, 500) / 1000 end
		local windowMs = s["silent.predWindowMs"]
		if type(windowMs) == "number" and windowMs == windowMs and windowMs >= 40 then prediction.WindowSeconds = math.min(windowMs, 1000) / 1000 end
		local holdMs = s["silent.predHoldMs"]
		if type(holdMs) == "number" and holdMs == holdMs and holdMs >= 0 then prediction.TeleportHold = math.min(holdMs, 2000) / 1000 end
		if type(s["silent.predVertical"]) == "boolean" then prediction.Vertical = s["silent.predVertical"] end

		-- FOV: a key the server does not send (panel not redeployed yet) keeps its current value
		local fov = CONFIG.FOV
		if type(s["silent.fovVisible"]) == "boolean" then fov.Visible = s["silent.fovVisible"] end
		local radius = s["silent.fovRadius"]
		if type(radius) == "number" and radius == radius and radius >= 1 then fov.Radius = radius end
		if type(s["silent.fovFollowCursor"]) == "boolean" then fov.FollowCursor = s["silent.fovFollowCursor"] end
		if type(s["silent.fovOnlyWithGun"]) == "boolean" then fov.OnlyWhenGunEquipped = s["silent.fovOnlyWithGun"] end
		if type(s["silent.fovFilled"]) == "boolean" then fov.Filled = s["silent.fovFilled"] end
		local opacity = s["silent.fovOpacity"]
		if type(opacity) == "number" and opacity == opacity then fov.Opacity = math.clamp(opacity / 100, 0.05, 1) end
		local color = parseHex(s["silent.fovColor"])
		if color then fov.Color = color end
		if type(s["silent.fovSyncEsp"]) == "boolean" then fov.SyncEsp = s["silent.fovSyncEsp"] end
		if fov.Visible then ensureFov() end
		restyle()

		bind.Set(s["silent.enabled"] == true, s["silent.key"], s["silent.mode"])
	end

	function module.Status()
		return { silent = session ~= nil }
	end

	function module.Unload()
		bind.Destroy()
		aimWant.key, aimWant.auto = false, false
		uninstall()
		stopFov()
		shared.requestAim = nil
	end

	return module
end
