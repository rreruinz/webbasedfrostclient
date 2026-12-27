--[[
	Frost Client - main/rage/hvh.lua
	HvH: hunts the players marked "target" on the panel. Fetched by frost_client.lua.
	  waiting (target dead / not spawned)  void spam and reload every gun that is not full
	  fighting (target alive)              alternate void and random spots around the target; fire only when near
	  stomping (target knocked)            stay on the target's body and press E (stompVoid: void between presses)
	It only moves, equips, reloads and fires. Aiming and the shot origin are Silent Aim, Rapid Fire and Bullet TP,
	which frost_client.lua switches on while HvH is active. Timings are untuned defaults.

	Loop (changed): a cheap "think" runs once per Heartbeat and decides the state, the target and which gun to hold.
	A fast "act" runs on Heartbeat, Stepped AND RenderStepped and only applies that decision: move, press keys, fire.
	This cuts the delay between a decision and it happening on screen/on the wire to at most a third of a frame,
	instead of waiting for the next Heartbeat.

	Firing (changed): the old version called Tool:Activate() once per Heartbeat and Tool:Deactivate() on the next
	one, so the fastest possible rate was tied to the Heartbeat rate (about 30 shots/s at 60 Hz, fewer under load).
	It now runs on a real clock: triggerHoldMs is how long an Activate is held before Deactivate, fireGapMs is the
	gap after that release before the next Activate. Both are plain cfg numbers (hvh.triggerHoldMs / hvh.fireGapMs
	on the panel) and are no longer tied to frame rate, so lowering them raises the rate directly instead of being
	capped by however often Heartbeat happens to fire. Firing still only happens inside the existing settle -> near
	window of each attack cycle; that window is unchanged, it is just serviced far more often now.
	NOT measured: whether this game's gun script needs a release between two Activate calls at all, or fires again
	on a bare repeated Activate(). The hold/gap split assumes a release is needed (the safer assumption); if testing
	shows it is not, set triggerHoldMs very low (it still works, just wastes a little time holding) or try 0.

	Safe mode (new, hvh.safeMode): every teleport is limited per call (safeHopStuds) and per rolling window
	(safeWindowStuds in safeWindowMs), so a far target is approached over seconds instead of one huge jump. The
	limits are uncalibrated guesses; see the cfg comments. On by default (hvh.safeMode = false restores the old behaviour).
	Overhead pose (hvh.overhead, on by default): near the target it holds above its head facing straight down.
	Camera (hvh.lockCamera, off by default): the camera is no longer pinned on the target. The old comment said Silent
	Aim needs the target at the screen centre; if Silent Aim then stops finding it, set lockCamera = true.

	Void hops stay near the target (voidRange studs), happen at most once per voidHopMs, and are skipped whenever
	the last second of movement plus the planned out-and-back trip would pass maxStudsPerSec. The near-target spots
	are not skipped (they are the attack) but they count toward that total.

	local hvh = factory({ makeBind = ..., shared = { marks = {} }, hvhChanged = function() end })
	hvh.Apply(settings)  hvh.Active()  hvh.TargetName()  hvh.State()  hvh.Status()  hvh.Unload()
]]

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")

local GUNS = { "[Double-Barrel SG]", "[TacticalShotgun]", "[Revolver]" }
local CAMERA_STEP = "FrostHvH"
local STOMP_SETTLE = 0.1     -- s on the body before E, so the server has the position
local KEY_HOLD = 0.1         -- s a simulated key stays down
local STOMP_TRIES = 3        -- E presses on one body part before moving to the next
local STOMP_PARTS = { "UpperTorso", "LowerTorso", "Torso", "Head", "HumanoidRootPart", "LeftFoot", "RightFoot", "LeftHand", "RightHand" }
local RELOAD_EQUIP = 0.1     -- s between equipping a gun and pressing R
local RELOAD_HOLD = 0.15     -- s the gun stays equipped after R
local RELOAD_TIMEOUT = 3     -- s before an unfinished reload is tried again
local BUDGET_WINDOW = 1      -- s over which moved studs are added up

return function(api)
	local player = Players.LocalPlayer
	local cfg = {
		voidMs = 250, nearMs = 150, radius = 8, jumpMs = 30, swapMs = 600, voidRange = 60, stompHeight = 3, stompHoldMs = 500,
		settleMs = 120, tailMs = 150, stompVoid = false, voidHopMs = 100, maxStudsPerSec = 300,
		triggerHoldMs = 25, -- how long each Activate is held before Deactivate (see header: assumes a release is needed)
		fireGapMs = 10,     -- minimum gap after a release before the next Activate; lower = faster, both are untuned
		maxJumpStuds = 500, -- longest single teleport moveTo() will take in one call; 0 = no cap. See moveTo below.
		-- Safe mode (see moveTo): every teleport is limited to safeHopStuds per call AND to safeWindowStuds of total
		-- path inside any rolling safeWindowMs. All three numbers are UNCALIBRATED guesses: the only measured data is
		-- that ~800 studs in 0.22s was flagged. Lower safeWindowStuds until the kicks stop.
		safeMode = true,       -- now on by default: the panel has no toggle for hvh.safeMode yet
		-- Overhead pose: while firing, hold still above the target's head, body pointing down at it, instead of
		-- hopping to a new random spot around it every jumpMs (that orbiting is what looked like fast spinning).
		overhead = true,
		overheadHeight = 5,    -- studs above the target's root; must stay under radius + 6 (the safe-mode fire gate)
		safeHopStuds = 50,     -- longest single teleport while safe mode is on
		safeWindowMs = 300,    -- rolling window the budget is counted over (1000 max); keep it >= the detector's window
		safeWindowStuds = 100, -- most studs of teleport path allowed in that window (100 per 0.3s is ~333 studs/s; 40 was not flagged)
		safeVoidRange = 40,    -- void hops stay this close to the target at most (replaces voidRange while safe)
		lockCamera = false,    -- true = camera is pinned on the target (spectating it); Silent Aim may need that, see header
	}

	local active = false
	local heartbeat, steppedConn, renderConn = nil, nil, nil
	local state = "off"          -- "off" | "idle" | "waiting" | "fighting" | "stomping" | "down"
	local target = nil           -- Player
	local troot = nil            -- target's HumanoidRootPart, refreshed once per Heartbeat by think()
	local origin = nil           -- our CFrame before HvH started moving us
	local nearPhase, phaseStart = false, 0
	local spot, spotAt = nil, 0  -- current offset around the target
	local cameraCFrame = nil
	local gun, gunSince = nil, 0 -- gun name we are fighting with
	local gunTool = nil          -- the Tool for `gun`, refreshed once per Heartbeat by think(), fired by act()
	local reload = nil           -- { name, start, pressed }
	local reloading = {}         -- [gun name] = os.clock() when it may be retried
	-- trigger.state "idle" | "down"; trigger.at = last Activate (down) or last release (idle), used for pacing
	local trigger = { state = "idle", tool = nil, at = 0 }
	-- at = when we got onto the body (nil while in the void), pressed = when E was sent there
	local stomp = { target = nil, part = 1, tries = 0, at = nil, pressed = nil, left = 0 }
	local warned, warnedAct = false, false
	local moves = {}             -- { { t, studs } } every teleport of the last BUDGET_WINDOW seconds
	local voidSpot, voidAt = nil, 0 -- where the current void stay is and when it was chosen
	local waitAnchor = nil       -- where the void cloud is centred while there is no target body

	local random = Random.new()

	---------------------------------------------------------------- reading the game
	local function modelOf(plr)
		local folder = workspace:FindFirstChild("Players")
		return (folder and folder:FindFirstChild(plr.Name)) or plr.Character
	end

	local function effect(plr, name)
		local model = modelOf(plr)
		local effects = model and model:FindFirstChild("BodyEffects")
		local value = effects and effects:FindFirstChild(name)
		return value ~= nil and value.Value == true
	end

	-- root, head, humanoid of a player who can be fought or stomped; nil while dead or not spawned
	local function partsOf(plr)
		local char = plr.Character
		if not char or not char.Parent or effect(plr, "Dead") then return nil end
		local root = char:FindFirstChild("HumanoidRootPart")
		local head = char:FindFirstChild("Head")
		local hum = char:FindFirstChildOfClass("Humanoid")
		if not root or not head or not hum or hum.Health <= 0 then return nil end
		if char:FindFirstChildOfClass("ForceField") then return nil end
		return root, head, hum
	end

	local function isMarked(plr)
		return plr ~= player and plr.Parent == Players and api.shared.marks[tostring(plr.UserId)] == "target"
	end

	-- stays on the current target while it can be fought or stomped; otherwise takes another marked one that is up
	local function pickTarget()
		if target and isMarked(target) and partsOf(target) then return target end
		for _, plr in ipairs(Players:GetPlayers()) do
			if isMarked(plr) and partsOf(plr) and not effect(plr, "K.O") then return plr end
		end
		if target and isMarked(target) then return target end
		for _, plr in ipairs(Players:GetPlayers()) do
			if isMarked(plr) then return plr end
		end
		return nil
	end

	---------------------------------------------------------------- input
	local function pressKey(keyCode, virtualKey)
		if UserInputService:GetFocusedTextBox() then return end
		local ok = pcall(function()
			local input = game:GetService("VirtualInputManager")
			input:SendKeyEvent(true, keyCode, false, game)
			task.delay(KEY_HOLD, function() input:SendKeyEvent(false, keyCode, false, game) end)
		end)
		-- executor fallback types into the focused window, so only use it while the game has focus
		if not ok and type(keypress) == "function" and type(keyrelease) == "function"
			and (type(iswindowactive) ~= "function" or iswindowactive()) then
			keypress(virtualKey)
			task.delay(KEY_HOLD, keyrelease, virtualKey)
		end
	end

	---------------------------------------------------------------- trigger (real-time paced, see header)
	-- Always safe to call: stops holding the current tool (if any) and starts the release-gap timer from `now`
	-- (defaults to a fresh os.clock() for the callers that are not already inside a now-stamped tick).
	local function releaseTrigger(now)
		if trigger.state == "down" and trigger.tool and trigger.tool.Parent then
			pcall(function() trigger.tool:Deactivate() end)
		end
		trigger.state, trigger.tool, trigger.at = "idle", nil, now or os.clock()
	end

	-- Called every act() tick while the fire window is open. Fires at most once per (triggerHoldMs + fireGapMs).
	local function tryFire(now, char, tool)
		if trigger.state == "down" then
			if now - trigger.at >= cfg.triggerHoldMs / 1000 then
				releaseTrigger(now)
			end
			return
		end
		if now - trigger.at < cfg.fireGapMs / 1000 then return end
		if not (tool and tool.Parent == char) then return end
		local ammo = tool:FindFirstChild("Ammo")
		if not ammo or ammo.Value <= 0 then return end
		if pcall(function() tool:Activate() end) then
			trigger.tool, trigger.state, trigger.at = tool, "down", now
		end
	end

	---------------------------------------------------------------- guns
	local function findGun(name)
		local char = player.Character
		local backpack = player:FindFirstChildOfClass("Backpack")
		return (char and char:FindFirstChild(name)) or (backpack and backpack:FindFirstChild(name))
	end

	local function ammoOf(tool)
		local ammo, max = tool:FindFirstChild("Ammo"), tool:FindFirstChild("MaxAmmo")
		if not ammo or not max then return nil, nil end
		return ammo.Value, max.Value
	end

	local function equip(tool)
		local char = player.Character
		local hum = char and char:FindFirstChildOfClass("Humanoid")
		if hum and tool.Parent ~= char then
			releaseTrigger()
			hum:EquipTool(tool)
		end
	end

	local function unequip()
		releaseTrigger()
		local char = player.Character
		local hum = char and char:FindFirstChildOfClass("Humanoid")
		if hum then hum:UnequipTools() end
	end

	-- a gun to reload: every gun below full while waiting, only empty ones while fighting
	local function needsReload(onlyEmpty, now)
		for _, name in ipairs(GUNS) do
			local tool = findGun(name)
			if tool then
				local ammo, max = ammoOf(tool)
				if ammo and ammo >= max then reloading[name] = nil end
				if ammo and ammo < max and (not onlyEmpty or ammo <= 0) and (reloading[name] or 0) <= now then
					return name
				end
			end
		end
		return nil
	end

	-- equip, press R, unequip; the game finishes the reload with the gun put away. true while busy.
	local function stepReload(now, onlyEmpty)
		if not reload then
			local name = needsReload(onlyEmpty, now)
			if not name then return false end
			reload = { name = name, start = now, pressed = nil }
			equip(findGun(name))
			return true
		end
		local tool = findGun(reload.name)
		if not tool then
			reload = nil
		elseif not reload.pressed then
			equip(tool)
			if now - reload.start >= RELOAD_EQUIP and tool.Parent == player.Character then
				pressKey(Enum.KeyCode.R, 0x52)
				reload.pressed = now
			elseif now - reload.start > 1 then
				reloading[reload.name] = now + RELOAD_TIMEOUT
				reload = nil
			end
		elseif now - reload.pressed >= RELOAD_HOLD then
			reloading[reload.name] = now + RELOAD_TIMEOUT
			reload = nil
			unequip()
		end
		return reload ~= nil
	end

	local function usable(name, now)
		local tool = findGun(name)
		if not tool then return false end
		local ammo = ammoOf(tool)
		return ammo ~= nil and ammo > 0 and (reloading[name] or 0) <= now
	end

	-- keeps a loaded gun in hand, moving to the next one every swapMs (0 = only when empty); returns the Tool
	local function holdGun(now)
		local swap = cfg.swapMs > 0 and now - gunSince >= cfg.swapMs / 1000
		if swap or not gun or not usable(gun, now) then
			local start = gun and table.find(GUNS, gun) or 0
			for i = 1, #GUNS do
				local name = GUNS[(start + i - 1) % #GUNS + 1]
				if usable(name, now) then
					gun, gunSince = name, now
					break
				end
			end
		end
		if not gun or not usable(gun, now) then return nil end
		local tool = findGun(gun)
		equip(tool)
		return tool
	end

	---------------------------------------------------------------- moving
	-- studs teleported during the last `window` seconds (default and maximum BUDGET_WINDOW)
	local function studsSpent(now, window)
		while moves[1] and moves[1][1] < now - BUDGET_WINDOW do table.remove(moves, 1) end
		local from = now - math.min(window or BUDGET_WINDOW, BUDGET_WINDOW)
		local sum = 0
		for _, m in ipairs(moves) do
			if m[1] >= from then sum += m[2] end
		end
		return sum
	end

	-- Every teleport goes through here, which does two things: counts its length for the budget below, and caps
	-- a single hop at maxJumpStuds (0 = no cap). A hop longer than that would show up to the server as one huge
	-- instant jump, which is the shape of move an anti-cheat teleport check looks for and can get the account
	-- kicked. Instead it moves only maxJumpStuds this call, in the same direction, keeping the destination's
	-- facing; whoever called moveTo (fighting, a void hop, a stomp, returning home) calls it again next tick with
	-- much the same destination, so the rest of the distance is covered over the following tick or two instead of
	-- in one step. A caller that only means to call this once (the two "return to origin" spots below) has to
	-- keep calling it until it reports arrival; it returns true once the full distance has been covered.
	-- Safe mode (cfg.safeMode): a single call moves at most safeHopStuds, and never more than what is left of the
	-- safeWindowStuds budget for the last safeWindowMs. When the budget is empty the call does nothing and returns
	-- false, so every caller (they all re-call every tick) simply advances as budget frees up. Since the path length
	-- inside any window is bounded, the net distance the server can see between two positions inside it is too;
	-- that is the quantity a "moved N studs in T s" check measures. Cost: reaching a far target takes seconds.
	local function moveTo(root, cframe)
		local now = os.clock()
		local delta = cframe.Position - root.Position
		local studs = delta.Magnitude
		if not (studs == studs and studs < math.huge) then return true end -- NaN/inf target: nothing sane to do
		local cap = cfg.maxJumpStuds
		cap = (cap and cap > 0) and cap or math.huge
		if cfg.safeMode then
			local room = cfg.safeWindowStuds - studsSpent(now, cfg.safeWindowMs / 1000)
			cap = math.min(cap, cfg.safeHopStuds, room)
			if cap < studs and cap < 1 then return false end -- budget spent: wait for it to free up
		end
		if studs > cap then
			cframe = CFrame.new(root.Position + delta.Unit * cap) * (cframe - cframe.Position)
			studs = cap
		end
		moves[#moves + 1] = { now, studs }
		root.CFrame = cframe
		root.AssemblyLinearVelocity = Vector3.zero
		root.AssemblyAngularVelocity = Vector3.zero
		return studs >= delta.Magnitude - 0.05
	end

	-- a point voidRange studs around the anchor and above it; never below, where the game would delete the character
	local function voidOffset()
		local r = cfg.safeMode and math.min(cfg.voidRange, cfg.safeVoidRange) or cfg.voidRange
		return Vector3.new(random:NextNumber(-r, r), random:NextNumber(r / 2, r), random:NextNumber(-r, r))
	end
	local function voidCFrame(anchor)
		return CFrame.new(anchor + voidOffset())
	end

	-- Stays in the void: picks a new void point at most every voidHopMs, and only if the trip there plus the trip
	-- back to the anchor still fits the budget; otherwise it does nothing this call. Safe to call several times
	-- per real frame: the voidHopMs check above makes every extra call before that a no-op.
	-- The out/back distances here are capped the same way moveTo caps them: a target picked up from across the
	-- map would otherwise make "out" alone bigger than the whole per-second budget, and this check would refuse
	-- the hop forever rather than taking it in steps. moveTo's own return value (true once a hop fully lands)
	-- tells the void point apart from the anchor it was aimed at from here, so later calls see the real remaining
	-- distance instead of the original one.
	local function cappedDistance(studs)
		local cap = cfg.maxJumpStuds
		return (cap and cap > 0) and math.min(studs, cap) or studs
	end
	local function voidHop(root, anchor, now)
		if cfg.safeMode then
			-- voidSpot is a Vector3 offset from the anchor here, so a moving target is followed and a far one is
			-- approached in budgeted steps; a new offset is only picked once the last one was reached.
			if typeof(voidSpot) ~= "Vector3" then voidSpot, voidAt = nil, 0 end
			if voidSpot then
				if voidAt == 0 then
					if moveTo(root, CFrame.new(anchor + voidSpot)) then voidAt = now end
					return
				end
				if now - voidAt < cfg.voidHopMs / 1000 then return end
			end
			voidSpot, voidAt = voidOffset(), 0
			if moveTo(root, CFrame.new(anchor + voidSpot)) then voidAt = now end
			return
		end
		if typeof(voidSpot) ~= "CFrame" then voidSpot = nil end
		if voidSpot and now - voidAt < cfg.voidHopMs / 1000 then return end
		local cf = voidCFrame(anchor)
		local out = cappedDistance((cf.Position - root.Position).Magnitude)
		local back = cappedDistance((anchor - cf.Position).Magnitude)
		if studsSpent(now) + out + back > cfg.maxStudsPerSec then return end
		voidSpot, voidAt = cf, now
		moveTo(root, cf)
	end

	local function aroundOffset()
		local angle = random:NextNumber(0, math.pi * 2)
		local distance = random:NextNumber(cfg.radius * 0.5, cfg.radius)
		return Vector3.new(math.cos(angle) * distance, random:NextNumber(-1, 4), math.sin(angle) * distance)
	end

	local function stepPhase(now)
		-- an attack is: settle (server catches up), fire for nearMs, stay for tailMs (last shot gets processed)
		local length = (nearPhase and cfg.settleMs + cfg.nearMs + cfg.tailMs or cfg.voidMs) / 1000
		if now - phaseStart >= length then
			nearPhase = not nearPhase or cfg.voidMs == 0
			phaseStart, spot, voidSpot = now, nil, nil
		end
	end

	---------------------------------------------------------------- stomping
	local function resetStomp(who)
		stomp.target, stomp.part, stomp.tries, stomp.at, stomp.pressed, stomp.left = who, 1, 0, nil, nil, 0
	end

	-- the body part to stand on; names the character does not have are skipped
	local function stompPart(char)
		for i = 0, #STOMP_PARTS - 1 do
			local index = (stomp.part - 1 + i) % #STOMP_PARTS + 1
			local part = char:FindFirstChild(STOMP_PARTS[index])
			if part and part:IsA("BasePart") then
				stomp.part = index
				return part
			end
		end
		return nil
	end

	-- get onto a part, press E, stay for stompHoldMs (then the void if stompVoid); after STOMP_TRIES presses, next part
	local function stepStomp(now, root, char, anchor)
		if not char then
			voidHop(root, anchor, now)
			return
		end
		if not stomp.at and (not cfg.stompVoid or now - stomp.left >= cfg.voidMs / 1000) then
			if stomp.tries >= STOMP_TRIES then
				stomp.tries = 0
				stomp.part = stomp.part % #STOMP_PARTS + 1
			end
			stomp.at, stomp.pressed = now, nil
		end
		local part = stomp.at and stompPart(char)
		if not part then
			voidHop(root, anchor, now)
			return
		end
		voidSpot = nil
		local arrived = moveTo(root, CFrame.new(part.Position + Vector3.new(0, cfg.stompHeight, 0)))
		if cfg.safeMode and not arrived and not stomp.pressed then
			stomp.at = now -- still travelling in budgeted steps: the settle time before E only starts on the body
		end
		if not stomp.pressed then
			if now - stomp.at >= STOMP_SETTLE then
				pressKey(Enum.KeyCode.E, 0x45)
				stomp.pressed = now
				stomp.tries += 1
			end
		elseif now - stomp.pressed >= cfg.stompHoldMs / 1000 then
			stomp.at, stomp.left = nil, now
		end
	end

	---------------------------------------------------------------- think: once per Heartbeat, decides everything
	-- Figures out state, target, the gun to hold and whether the fight is in its void or near sub-phase. Does not
	-- move, press a key or fire: act() (below) does that, every tick, from what think() just decided.
	local function think(now)
		local char = player.Character
		local root = char and char:FindFirstChild("HumanoidRootPart")
		local hum = char and char:FindFirstChildOfClass("Humanoid")
		if not root or not hum or hum.Health <= 0 or effect(player, "Dead") or effect(player, "K.O") then
			state, target, troot, origin, reload, cameraCFrame, voidSpot, gunTool = "down", nil, nil, nil, nil, nil, nil, nil
			releaseTrigger(now)
			return
		end

		target = pickTarget()
		if not target then
			-- a trip home over maxJumpStuds takes a few think() ticks; origin is kept (and retried) until
			-- moveTo reports the character has actually arrived, instead of stopping after the first capped hop.
			if origin and moveTo(root, origin) then
				origin = nil
				unequip()
			end
			state, troot, reload, cameraCFrame, voidSpot, gunTool = "idle", nil, nil, nil, nil, nil
			releaseTrigger(now)
			return
		end
		origin = origin or root.CFrame

		troot = partsOf(target)
		if not troot then
			if state ~= "waiting" then waitAnchor = root.Position end
			state, gunTool = "waiting", nil
			releaseTrigger(now)
			nearPhase, phaseStart = false, 0
			return
		end

		-- the camera stays on the target so Silent Aim finds it at the screen centre
		cameraCFrame = cfg.lockCamera and CFrame.lookAt(troot.Position + Vector3.new(0, 4, 10), troot.Position) or nil

		if not effect(target, "K.O") then
			resetStomp(nil) -- the next knock starts at the head again
		else
			state = "stomping"
			if stomp.target ~= target then resetStomp(target) end
			nearPhase, phaseStart, reload, gunTool = false, 0, nil, nil
			unequip() -- no gun work while stomping: swapping one in can swallow the E press
			return
		end

		state = "fighting"
		stepPhase(now)
		gunTool = nearPhase and holdGun(now) or nil
		if not nearPhase then
			releaseTrigger(now) -- hands empty before leaving, so nothing can be fired from the void
		end
	end

	---------------------------------------------------------------- act: every tick, only carries out the decision
	local function act(now)
		local char = player.Character
		local root = char and char:FindFirstChild("HumanoidRootPart")
		if not root then return end

		if state == "waiting" then
			voidHop(root, waitAnchor, now)
			stepReload(now, false)
		elseif state == "fighting" and troot then
			if not nearPhase then
				if not stepReload(now, true) then unequip() end
				voidHop(root, troot.Position, now)
			else
				if cfg.overhead then
					-- straight down at the target; the explicit up vector keeps lookAt from going degenerate
					local tpos = troot.Position
					moveTo(root, CFrame.lookAt(tpos + Vector3.new(0, cfg.overheadHeight, 0), tpos, Vector3.new(0, 0, -1)))
				else
					if not spot or now - spotAt >= cfg.jumpMs / 1000 then spot, spotAt = aroundOffset(), now end
					moveTo(root, CFrame.lookAt(troot.Position + spot, troot.Position))
				end
				if stepReload(now, true) then return end
				local since = (now - phaseStart) * 1000
				local window = since >= cfg.settleMs and since < cfg.settleMs + cfg.nearMs
				-- safe mode approaches in budgeted steps, so do not spend ammo until actually next to the target
				if window and cfg.safeMode and (root.Position - troot.Position).Magnitude > cfg.radius + 6 then
					window = false
				end
				if window then
					tryFire(now, char, gunTool)
				elseif trigger.state == "down" then
					releaseTrigger(now) -- window closed mid-hold: stop before the next cycle, don't carry it over
				end
			end
		elseif state == "stomping" and troot then
			stepStomp(now, root, target and target.Character, troot.Position)
		end
	end

	---------------------------------------------------------------- on / off
	local function stop()
		if heartbeat then heartbeat:Disconnect(); heartbeat = nil end
		if steppedConn then steppedConn:Disconnect(); steppedConn = nil end
		if renderConn then renderConn:Disconnect(); renderConn = nil end
		pcall(function() RunService:UnbindFromRenderStep(CAMERA_STEP) end)
		pcall(unequip)
		local char = player.Character
		local root = char and char:FindFirstChild("HumanoidRootPart")
		if root and origin then
			-- stop() only runs once, so a trip home over maxJumpStuds needs its own small retry loop here (think()
			-- isn't ticking any more to do it): take capped hops a frame apart until arrived, capped tries so a
			-- missing root or a NaN origin can't hang the toggle-off.
			-- safe mode covers the distance in budgeted steps, so it gets a time limit instead of 20 tries
			local deadline, tries = os.clock() + 20, 0
			while root.Parent do
				if moveTo(root, origin) then break end
				tries += 1
				if cfg.safeMode then
					if os.clock() > deadline then break end
				elseif tries >= 20 then
					break
				end
				task.wait()
			end
		end
		state, target, troot, origin, reload, cameraCFrame, gun, gunTool, voidSpot, waitAnchor =
			"off", nil, nil, nil, nil, nil, nil, nil, nil, nil
		trigger.state, trigger.tool, trigger.at = "idle", nil, 0
		table.clear(reloading)
		table.clear(moves)
		resetStomp(nil)
	end

	local function start()
		nearPhase, phaseStart, warned, warnedAct = false, os.clock(), false, false
		table.clear(moves)
		voidSpot, waitAnchor, gunTool = nil, nil, nil
		trigger.state, trigger.tool, trigger.at = "idle", nil, os.clock()
		RunService:BindToRenderStep(CAMERA_STEP, Enum.RenderPriority.Camera.Value + 1, function()
			local camera = workspace.CurrentCamera
			if camera and cameraCFrame then camera.CFrame = cameraCFrame end
		end)
		local function safeThink()
			local ok, err = pcall(think, os.clock())
			if not ok and not warned then
				warned = true
				warn("[Frost Client] HvH think failed: " .. tostring(err))
			end
		end
		local function safeAct()
			local ok, err = pcall(act, os.clock())
			if not ok and not warnedAct then
				warnedAct = true
				warn("[Frost Client] HvH act failed: " .. tostring(err))
			end
		end
		-- think (target/state/gun decisions) only needs Heartbeat resolution; act (move/reload-keys/fire) runs on
		-- Heartbeat, Stepped AND RenderStepped so the next shot or step waits at most a third of a frame.
		heartbeat = RunService.Heartbeat:Connect(function()
			safeThink()
			safeAct()
		end)
		steppedConn = RunService.Stepped:Connect(safeAct)
		renderConn = RunService.RenderStepped:Connect(safeAct)
	end

	local bind = api.makeBind(function(on)
		active = on
		if on then start() else stop() end
		if api.hvhChanged then api.hvhChanged() end
	end)

	local module = {}

	function module.Apply(s)
		for key in pairs(cfg) do
			local v = s["hvh." .. key]
			if type(v) == type(cfg[key]) then cfg[key] = v end
		end
		bind.Set(s["hvh.enabled"] == true, s["hvh.key"], s["hvh.mode"])
	end

	function module.Active() return active end
	function module.State() return state end
	function module.TargetName() return target and target.Name or nil end
	function module.Status() return {} end
	function module.Unload() bind.Destroy() end

	return module
end
