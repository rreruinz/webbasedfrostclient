--[[
	Frost Client - main/rage/hvh.lua
	HvH: hunts the players marked "target" on the panel. Fetched by frost_client.lua.
	  waiting (target dead / not spawned)  void spam and reload every gun that is not full
	  fighting (target alive)              alternate void and random spots around the target; fire only when near
	  stomping (target knocked)            stay on the target's body and press E (stompVoid: void between presses)
	It only moves, equips, reloads and fires. Aiming and the shot origin are Silent Aim, Rapid Fire and Bullet TP,
	which frost_client.lua switches on while HvH is active. Timings are untuned defaults.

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
	local cfg = { voidMs = 250, nearMs = 150, radius = 8, jumpMs = 30, swapMs = 600, voidRange = 60, stompHeight = 3, stompHoldMs = 500, settleMs = 120, tailMs = 150,
		stompVoid = false, voidHopMs = 100, maxStudsPerSec = 300 }

	local active = false
	local heartbeat = nil
	local state = "off"          -- "off" | "idle" | "waiting" | "fighting" | "stomping" | "down"
	local target = nil           -- Player
	local origin = nil           -- our CFrame before HvH started moving us
	local nearPhase, phaseStart = false, 0
	local spot, spotAt = nil, 0  -- current offset around the target
	local cameraCFrame = nil
	local gun, gunSince = nil, 0 -- gun name we are fighting with
	local reload = nil           -- { name, start, pressed }
	local reloading = {}         -- [gun name] = os.clock() when it may be retried
	local triggerDown = nil      -- tool we called Activate on
	-- at = when we got onto the body (nil while in the void), pressed = when E was sent there
	local stomp = { target = nil, part = 1, tries = 0, at = nil, pressed = nil, left = 0 }
	local warned = false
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

	local function releaseTrigger()
		if triggerDown then
			if triggerDown.Parent then triggerDown:Deactivate() end
			triggerDown = nil
		end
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

	-- keeps a loaded gun in hand, moving to the next one every swapMs (0 = only when empty)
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
	-- every teleport goes through here so its length is counted
	local function moveTo(root, cframe)
		local studs = (cframe.Position - root.Position).Magnitude
		if studs == studs and studs < math.huge then
			moves[#moves + 1] = { os.clock(), studs }
		end
		root.CFrame = cframe
		root.AssemblyLinearVelocity = Vector3.zero
		root.AssemblyAngularVelocity = Vector3.zero
	end

	-- studs teleported during the last BUDGET_WINDOW seconds
	local function studsSpent(now)
		while moves[1] and moves[1][1] < now - BUDGET_WINDOW do table.remove(moves, 1) end
		local sum = 0
		for _, m in ipairs(moves) do sum += m[2] end
		return sum
	end

	-- a point voidRange studs around the anchor and above it; never below, where the game would delete the character
	local function voidCFrame(anchor)
		local r = cfg.voidRange
		return CFrame.new(anchor + Vector3.new(random:NextNumber(-r, r), random:NextNumber(r / 2, r), random:NextNumber(-r, r)))
	end

	-- Stays in the void: picks a new void point at most every voidHopMs, and only if the trip there plus the trip
	-- back to the anchor still fits the budget; otherwise it does nothing this frame.
	local function voidHop(root, anchor, now)
		if voidSpot and now - voidAt < cfg.voidHopMs / 1000 then return end
		local cf = voidCFrame(anchor)
		local out = (cf.Position - root.Position).Magnitude
		local back = (anchor - cf.Position).Magnitude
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
		moveTo(root, CFrame.new(part.Position + Vector3.new(0, cfg.stompHeight, 0)))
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

	---------------------------------------------------------------- one frame
	local function step()
		local now = os.clock()
		local char = player.Character
		local root = char and char:FindFirstChild("HumanoidRootPart")
		local hum = char and char:FindFirstChildOfClass("Humanoid")
		if not root or not hum or hum.Health <= 0 or effect(player, "Dead") or effect(player, "K.O") then
			state, origin, reload, cameraCFrame, voidSpot = "down", nil, nil, nil, nil
			releaseTrigger()
			return
		end

		target = pickTarget()
		if not target then
			if origin then
				moveTo(root, origin)
				origin = nil
				unequip()
			end
			state, reload, cameraCFrame, voidSpot = "idle", nil, nil, nil
			return
		end
		origin = origin or root.CFrame

		local troot = partsOf(target)
		if not troot then
			if state ~= "waiting" then waitAnchor = root.Position end
			state = "waiting"
			releaseTrigger()
			nearPhase, phaseStart = false, 0
			voidHop(root, waitAnchor, now)
			stepReload(now, false)
			return
		end

		-- the camera stays on the target so Silent Aim finds it at the screen centre
		cameraCFrame = CFrame.lookAt(troot.Position + Vector3.new(0, 4, 10), troot.Position)

		if not effect(target, "K.O") then
			resetStomp(nil) -- the next knock starts at the head again
		else
			state = "stomping"
			if stomp.target ~= target then resetStomp(target) end
			nearPhase, phaseStart, reload = false, 0, nil
			unequip() -- no gun work while stomping: swapping one in can swallow the E press
			stepStomp(now, root, target.Character, troot.Position)
			return
		end

		state = "fighting"
		stepPhase(now)
		if not nearPhase then
			-- hands empty before leaving, so nothing can be fired from the void
			releaseTrigger()
			if not stepReload(now, true) then unequip() end
			voidHop(root, troot.Position, now)
		else
			if not spot or now - spotAt >= cfg.jumpMs / 1000 then spot, spotAt = aroundOffset(), now end
			moveTo(root, CFrame.lookAt(troot.Position + spot, troot.Position))
			if stepReload(now, true) then return end
			local tool = holdGun(now)
			local since = (now - phaseStart) * 1000
			local window = since >= cfg.settleMs and since < cfg.settleMs + cfg.nearMs
			if triggerDown then
				releaseTrigger() -- press and release on alternate frames so semi-automatic guns fire again
			elseif window and tool and tool.Parent == char then
				tool:Activate()
				triggerDown = tool
			end
		end
	end

	---------------------------------------------------------------- on / off
	local function stop()
		if heartbeat then
			heartbeat:Disconnect()
			heartbeat = nil
		end
		pcall(function() RunService:UnbindFromRenderStep(CAMERA_STEP) end)
		pcall(unequip)
		local char = player.Character
		local root = char and char:FindFirstChild("HumanoidRootPart")
		if root and origin then moveTo(root, origin) end
		state, target, origin, reload, cameraCFrame, gun, voidSpot, waitAnchor = "off", nil, nil, nil, nil, nil, nil, nil
		table.clear(reloading)
		table.clear(moves)
		resetStomp(nil)
	end

	local function start()
		nearPhase, phaseStart, warned = false, os.clock(), false
		table.clear(moves)
		voidSpot, waitAnchor = nil, nil
		RunService:BindToRenderStep(CAMERA_STEP, Enum.RenderPriority.Camera.Value + 1, function()
			local camera = workspace.CurrentCamera
			if camera and cameraCFrame then camera.CFrame = cameraCFrame end
		end)
		heartbeat = RunService.Heartbeat:Connect(function()
			local ok, err = pcall(step)
			if not ok and not warned then
				warned = true
				warn("[Frost Client] HvH step failed: " .. tostring(err))
			end
		end)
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
