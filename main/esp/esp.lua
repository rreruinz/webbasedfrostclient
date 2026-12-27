--!nonstrict
--[[
	esp.lua - the ESP part of Frost Client. Lives in the GitHub repository and is fetched and started by the main
	script (frost_client.lua); it does nothing on its own.

	Everything that draws on other players is in here:
	  - Name ESP: the player's name above the head, colour cycle through the panel's theme (Frost by default).
	  - Distance ESP: distance in studs under the feet.
	  - Health ESP: health as text under the feet, green -> yellow -> red by how much is left.
	  - Tool ESP: the name of the Tool the player is holding, under the feet.
	  The three lines under the feet form one stack; a line that is switched off or empty leaves no gap.
	  Every one of the four is a switch of its own (ShowName, ShowDistance, ShowHealth, ShowTool); none needs another.
	  - Marks: players marked "friendly" are always FriendlyColor (blue), players marked "target" are always
	    TargetColor (red); everybody else follows the colour cycle. The health text keeps its own colour.

	Returns a table:
	  Config          the settings below; ShowName, ShowDistance, ShowHealth, ShowTool, CycleSeconds, UpdateHz,
	                  ReconcileHz, ThemeColors, FriendlyColor, TargetColor, the suffixes and the health/tool options are read live,
	                  Font, TextSize, Outline, Lowercase and the offsets apply to labels created afterwards
	  Marks           { [userId string] = "friendly" | "target" }; fill it to colour players, neutral = absent
	  Start(parent, reparent)   parent: the ScreenGui the labels are parented to; reparent: optional function that puts that
	                  ScreenGui back where it belongs if something removed it
	  GetColor()      the current colour of the cycle (the one unmarked players' names have), or nil before the first
	                  update and after Unload; the FOV circle of rage1.lua follows it when "Sync FOV With ESP Color" is on
	  Unload()        removes every label and disconnects everything
]]

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")

local player = Players.LocalPlayer

local ESP = {
	Enabled = true,
	ShowName = true,     -- name above the head (read live)
	Font = Enum.Font.GothamBold,
	TextSize = 13,
	Lowercase = true,
	UseDisplayName = true,
	FriendlyColor = Color3.fromRGB(70, 150, 255), -- name and stack colour of players marked friendly (read live)
	TargetColor = Color3.fromRGB(255, 60, 60),    -- ... and of players marked target (the health text keeps its own colour)
	ShowDistance = true, -- distance label under the player's feet (read live)
	DistanceSuffix = "m", -- stud count is shown with this suffix, e.g. "37m" (read live)
	ShowHealth = true,   -- health as text in the stack under the feet (no bar)
	HealthSuffix = " hp",
	HealthShowMax = false, -- true: "75/100 hp", false: "75 hp"
	HealthColored = true,  -- text colour goes red -> yellow -> green with the health fraction
	ShowTool = true,     -- name of the Tool the player is holding (a Tool inside their character)
	ToolMaxLength = 24,  -- longer tool names are cut and end in ...
	FeetOffset = 3,      -- studs below HumanoidRootPart to the ground for R6 and R15 characters
	ShowLocalPlayer = false,
	Outline = true,
	MaxDistance = 2000,  -- studs; 0 = leave the engine default (no limit)
	HeadOffset = 0.9,    -- studs above the head's centre (the head's top is about 0.6); shrinks with distance
	PixelGap = 2,        -- screen pixels between the text's bottom edge and that point; constant at any distance
	CycleSeconds = 9,    -- one full loop through the theme colours
	ThemeColors = nil,   -- { Color3, Color3, Color3 } from the panel (read live); nil = the Frost colours below
	UpdateHz = 30,
	ReconcileHz = 10,    -- how often every player is re-checked and re-attached if anything went missing
	HideWhenDead = true, -- hide the labels while the player's Humanoid health is 0 (they come back by themselves)
}

-- ESP colour stops (Frost until a theme replaces them). The last stop equals the first so the loop is seamless.
local WHITE = Color3.fromRGB(255, 255, 255)
local LIGHT_BLUE = Color3.fromRGB(150, 205, 255)
local LIGHT_RED = Color3.fromRGB(255, 140, 145)
local ESP_STOPS = { WHITE, LIGHT_BLUE, LIGHT_RED, WHITE }

-- Pure: colour at time t (seconds) for a loop of `cycle` seconds. Each segment is eased (smoothstep), so the
-- colour settles briefly on every stop instead of sweeping through it at constant speed.
local function colorAt(t, stops, cycle)
	local segments = #stops - 1
	local scaled = ((t % cycle) / cycle) * segments
	local i = math.min(math.floor(scaled), segments - 1)
	local f = scaled - i
	f = f * f * (3 - 2 * f)
	return stops[i + 1]:Lerp(stops[i + 2], f)
end

local holder = nil      -- ScreenGui the labels are parented to, set by Start
local reparent = nil    -- optional: puts the holder back if it was removed
local entries = {}      -- [Player] = { uid, gui, label, dgui, dlabel, head, root, hum, toolName, shownStack, key, conns }
local conns = {}
local running = false
local espColor = nil
local marks = {}        -- [userId string] = "friendly" | "target"; neutral players are simply absent

---------------------------------------------------------------- ESP
local function nameText(plr)
	local s = ESP.UseDisplayName and plr.DisplayName or plr.Name
	return ESP.Lowercase and s:lower() or s
end

-- Pure: distance in studs -> label text, rounded to the nearest whole stud.
local function formatDistance(d, suffix)
	return tostring(math.floor(d + 0.5)) .. suffix
end

-- Pure: a health value as text; games sometimes use inf or nan, which must not reach math.floor.
local function healthNumber(v)
	if v ~= v then return "?" end
	if v >= math.huge then return "inf" end
	if v <= -math.huge then return "-inf" end
	return tostring(math.floor(v + 0.5))
end

local function formatHealth(h, maxH, suffix, showMax)
	local t = healthNumber(h)
	if showMax then t = t .. "/" .. healthNumber(maxH) end
	return t .. suffix
end

-- Pure: health as a fraction 0..1; anything unusable counts as full so it never shows a false alarm colour.
local function healthFraction(h, maxH)
	if h ~= h or maxH ~= maxH or maxH <= 0 or maxH >= math.huge or h >= math.huge then return 1 end
	return math.clamp(h / maxH, 0, 1)
end

-- Pure: fraction -> "rgb(r,g,b)" for rich text. 0 = red, 0.5 = yellow, 1 = green.
local function healthColorTag(f)
	local r1, g1, b1, r2, g2, b2, t
	if f < 0.5 then
		r1, g1, b1, r2, g2, b2, t = 255, 80, 80, 255, 214, 80, f * 2
	else
		r1, g1, b1, r2, g2, b2, t = 255, 214, 80, 90, 230, 120, (f - 0.5) * 2
	end
	local function mix(a, b) return math.floor(a + (b - a) * t + 0.5) end
	return string.format("rgb(%d,%d,%d)", mix(r1, r2), mix(g1, g2), mix(b1, b2))
end

-- Pure: tool names come from the game, so they are escaped for rich text and shortened.
local function escapeRich(str)
	return (str:gsub("[&<>\"']", { ["&"] = "&amp;", ["<"] = "&lt;", [">"] = "&gt;", ['"'] = "&quot;", ["'"] = "&apos;" }))
end

local function shorten(str, maxLen)
	local n = utf8.len(str)
	if n and n > maxLen then
		return str:sub(1, utf8.offset(str, maxLen + 1) - 1) .. "..."
	end
	return str
end

-- Pure: the lines under the feet, top to bottom: distance, health, tool. nil lines are skipped (no gap).
local function composeStack(distText, healthText, healthColor, toolText)
	local lines = {}
	if distText then lines[#lines + 1] = escapeRich(distText) end
	if healthText then
		local h = escapeRich(healthText)
		lines[#lines + 1] = healthColor and ('<font color="' .. healthColor .. '">' .. h .. "</font>") or h
	end
	if toolText then lines[#lines + 1] = escapeRich(toolText) end
	return table.concat(lines, "\n")
end

local function makeEntry(plr)
	local gui = Instance.new("BillboardGui")
	gui.Name = "n" .. plr.UserId
	gui.AlwaysOnTop = true
	gui.Active = false
	gui.LightInfluence = 0
	gui.Enabled = ESP.ShowName
	-- The billboard is centred on the anchor point. The label fills only its upper half, with its text aligned to
	-- the bottom, so the text always sits PixelGap pixels above the anchor at any distance.
	local rowH = ESP.TextSize + 8
	gui.Size = UDim2.fromOffset(200, rowH * 2 + ESP.PixelGap * 2)
	gui.StudsOffsetWorldSpace = Vector3.new(0, ESP.HeadOffset, 0)
	if ESP.MaxDistance > 0 then gui.MaxDistance = ESP.MaxDistance end

	local label = Instance.new("TextLabel")
	label.BackgroundTransparency = 1
	label.Size = UDim2.new(1, 0, 0, rowH)
	label.Position = UDim2.new(0, 0, 0.5, -rowH - ESP.PixelGap)
	label.Font = ESP.Font
	label.TextSize = ESP.TextSize
	label.Text = nameText(plr)
	label.TextColor3 = espColor or WHITE
	label.TextStrokeColor3 = Color3.new(0, 0, 0)
	label.TextStrokeTransparency = ESP.Outline and 0 or 1
	label.TextXAlignment = Enum.TextXAlignment.Center
	label.TextYAlignment = Enum.TextYAlignment.Bottom
	label.Parent = gui

	gui.Parent = holder

	-- Distance label: same trick mirrored, the text hangs PixelGap pixels below an anchor at the player's feet.
	local dgui = Instance.new("BillboardGui")
	dgui.Name = "d" .. plr.UserId
	dgui.AlwaysOnTop = true
	dgui.Active = false
	dgui.LightInfluence = 0
	dgui.Enabled = false -- turned on by the render loop once there is something to show
	local lineH = ESP.TextSize + 2
	local stackH = lineH * 3 -- room for distance, health and tool
	dgui.Size = UDim2.fromOffset(240, stackH * 2 + ESP.PixelGap * 2)
	dgui.StudsOffsetWorldSpace = Vector3.new(0, -ESP.FeetOffset, 0)
	if ESP.MaxDistance > 0 then dgui.MaxDistance = ESP.MaxDistance end

	local dlabel = Instance.new("TextLabel")
	dlabel.BackgroundTransparency = 1
	dlabel.Size = UDim2.new(1, 0, 0, stackH)
	dlabel.RichText = true
	dlabel.TextWrapped = false
	dlabel.Position = UDim2.new(0, 0, 0.5, ESP.PixelGap)
	dlabel.Font = ESP.Font
	dlabel.TextSize = ESP.TextSize
	dlabel.Text = ""
	dlabel.TextColor3 = espColor or WHITE
	dlabel.TextStrokeColor3 = Color3.new(0, 0, 0)
	dlabel.TextStrokeTransparency = ESP.Outline and 0 or 1
	dlabel.TextXAlignment = Enum.TextXAlignment.Center
	dlabel.TextYAlignment = Enum.TextYAlignment.Top
	dlabel.Parent = dgui

	dgui.Parent = holder
	return { uid = tostring(plr.UserId), gui = gui, label = label, dgui = dgui, dlabel = dlabel, head = nil, root = nil, hum = nil, toolName = nil, shownStack = nil, key = nil,
		conns = {} }
end

-- What an entry should be attached to right now: head, root part, humanoid and the name of the held tool.
-- All nil = nothing to show (no character, dead, removed).
local function resolveParts(plr)
	local char = plr.Character
	if not char or not char.Parent then return nil, nil, nil, nil end
	local hum = char:FindFirstChildOfClass("Humanoid")
	if ESP.HideWhenDead and hum and hum.Health <= 0 then return nil, nil, nil, nil end
	local head = char:FindFirstChild("Head")
	local root = char:FindFirstChild("HumanoidRootPart")
	if head and not head:IsA("BasePart") then head = nil end
	if root and not root:IsA("BasePart") then root = nil end
	local tool = char:FindFirstChildOfClass("Tool") -- a Tool sits inside the character while it is equipped
	local toolName = nil
	if tool and tool.Name ~= "" then toolName = shorten(tool.Name, math.max(ESP.ToolMaxLength, 1)) end
	return head, root, hum, toolName
end

-- Brings one entry in line with the player as they are now. Safe to call at any time, any number of times; it is
-- what makes late-streaming parts, respawns, revives and missed events all end up correct.
local function sync(plr, e)
	local head, root, hum, toolName = resolveParts(plr)
	if head ~= e.head then
		e.head = head
		e.gui.Adornee = head
	end
	if root ~= e.root then
		e.root = root
		e.dgui.Adornee = root
		e.shownStack, e.key = nil, nil
	end
	e.hum, e.toolName = hum, toolName
	local text = nameText(plr)
	if e.label.Text ~= text then e.label.Text = text end
end

local function clearParts(e)
	e.head, e.root, e.hum, e.toolName, e.shownStack, e.key = nil, nil, nil, nil, nil, nil
	e.gui.Adornee = nil
	e.dgui.Adornee = nil
end

local function removePlayer(plr)
	local e = entries[plr]
	if not e then return end
	entries[plr] = nil
	for _, c in ipairs(e.conns) do c:Disconnect() end
	e.gui:Destroy()
	e.dgui:Destroy()
end

local function addPlayer(plr)
	local existing = entries[plr]
	if existing then return existing end
	if plr == player and not ESP.ShowLocalPlayer then return nil end
	local e = makeEntry(plr)
	entries[plr] = e
	e.conns[1] = plr.CharacterAdded:Connect(function()
		if entries[plr] == e then sync(plr, e) end
	end)
	e.conns[2] = plr.CharacterRemoving:Connect(function()
		if entries[plr] == e then clearParts(e) end
	end)
	e.conns[3] = plr:GetPropertyChangedSignal("DisplayName"):Connect(function()
		if entries[plr] == e then sync(plr, e) end
	end)
	sync(plr, e)
	return e
end

-- Full pass over everybody in the server: creates missing entries, rebuilds broken ones, drops stale ones and
-- re-syncs the rest. Runs a few times a second, so nothing depends on a single event arriving.
local function reconcile()
	if holder and not holder.Parent and reparent then pcall(reparent) end
	local present = {}
	for _, plr in ipairs(Players:GetPlayers()) do
		present[plr] = true
		if plr == player and not ESP.ShowLocalPlayer then
			if entries[plr] then removePlayer(plr) end
		else
			local e = entries[plr]
			if e and (not e.gui.Parent or not e.dgui.Parent) then
				removePlayer(plr) -- something destroyed our labels; build them again
				e = nil
			end
			e = e or addPlayer(plr)
			if e then sync(plr, e) end
		end
	end
	for plr in pairs(entries) do
		if not present[plr] then removePlayer(plr) end
	end
end

local function Start(parentGui, reparentFn)
	if running then return end
	running = true
	holder, reparent = parentGui, reparentFn
	if not ESP.Enabled then return end

	reconcile()
	conns[#conns + 1] = Players.PlayerAdded:Connect(function(plr) addPlayer(plr) end)
	conns[#conns + 1] = Players.PlayerRemoving:Connect(removePlayer)
	local sinceReconcile, warned = 0, false
	conns[#conns + 1] = RunService.Heartbeat:Connect(function(dt)
		if not running then return end
		sinceReconcile += dt
		if sinceReconcile < 1 / math.max(ESP.ReconcileHz, 1) then return end
		sinceReconcile = 0
		local ok, err = pcall(reconcile)
		if not ok and not warned then
			warned = true
			warn("[Frost Client] ESP re-check failed: " .. tostring(err))
		end
	end)

	local started, acc = os.clock(), 0
	conns[#conns + 1] = RunService.RenderStepped:Connect(function(dt)
		if not running then return end
		acc += dt
		if acc < 1 / math.max(ESP.UpdateHz, 1) then return end
		acc = 0
		local t = os.clock() - started

		if ESP.Enabled then
			local theme = ESP.ThemeColors
			if theme then
				ESP_STOPS[1], ESP_STOPS[2], ESP_STOPS[3], ESP_STOPS[4] = theme[1], theme[2], theme[3], theme[1]
			end
			local color = colorAt(t, ESP_STOPS, math.max(ESP.CycleSeconds, 0.1))
			espColor = color

			-- stack under the feet: distance, health, tool. Rebuilt only when one of its inputs changed.
			local mine = player.Character and player.Character:FindFirstChild("HumanoidRootPart")
			local cam = workspace.CurrentCamera
			local origin = (mine and mine.Position) or (cam and cam.CFrame.Position)
			local showDist, showHealth, showTool = ESP.ShowDistance, ESP.ShowHealth, ESP.ShowTool
			local showName = ESP.ShowName
			for _, e in pairs(entries) do
				-- colour: friendly / target are fixed, everybody else follows the cycle
				local rel = marks[e.uid]
				local c = (rel == "friendly" and ESP.FriendlyColor) or (rel == "target" and ESP.TargetColor) or color
				if e.label.TextColor3 ~= c then
					e.label.TextColor3 = c
					e.dlabel.TextColor3 = c
				end
				if e.gui.Enabled ~= showName then e.gui.Enabled = showName end

				local root = e.root
				local active = root ~= nil and root.Parent ~= nil
				local dist, hp, maxHp, tool = nil, nil, nil, nil
				if active then
					if showDist and origin then dist = math.floor((root.Position - origin).Magnitude + 0.5) end
					local hum = e.hum
					if showHealth and hum and hum.Parent then hp, maxHp = hum.Health, hum.MaxHealth end
					if showTool then tool = e.toolName end
				end
				local key = e.key
				local dSuf, hSuf, hMax, hCol = ESP.DistanceSuffix, ESP.HealthSuffix, ESP.HealthShowMax, ESP.HealthColored
				if not key or key[1] ~= dist or key[2] ~= hp or key[3] ~= maxHp or key[4] ~= tool
					or key[5] ~= dSuf or key[6] ~= hSuf or key[7] ~= hMax or key[8] ~= hCol then
					e.key = { dist, hp, maxHp, tool, dSuf, hSuf, hMax, hCol }
					local distText = dist and formatDistance(dist, ESP.DistanceSuffix)
					local healthText, healthColor = nil, nil
					if hp then
						healthText = formatHealth(hp, maxHp, ESP.HealthSuffix, ESP.HealthShowMax)
						healthColor = ESP.HealthColored and healthColorTag(healthFraction(hp, maxHp)) or nil
					end
					local text = composeStack(distText, healthText, healthColor, tool)
					e.shownStack = text
					e.dlabel.Text = text
				end
				local want = (e.shownStack or "") ~= ""
				if e.dgui.Enabled ~= want then e.dgui.Enabled = want end
			end
		end
	end)
end

local function GetColor()
	if running then return espColor end
	return nil
end

local function Unload()
	if not running then return end
	running = false
	espColor = nil
	for _, c in ipairs(conns) do c:Disconnect() end
	table.clear(conns)
	for plr in pairs(entries) do removePlayer(plr) end
	holder, reparent = nil, nil
end

return { Config = ESP, Marks = marks, Start = Start, GetColor = GetColor, Unload = Unload }
