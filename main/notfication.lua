--[[
	Frost Client - main/notfication.lua
	Small notification cards in the top right corner. Lives on its own ScreenGui, so it stays visible while the
	rest of Frost Client is paused. Fetched by frost_client.lua.

	local notifier = factory({ Parent = guiParent })
	notifier.Notify(title, message, seconds, kind)   kind: "alert" (red), "ok" (green), nil (blue); click to close
	notifier.Unload()
]]

local TweenService = game:GetService("TweenService")

local WIDTH, HEIGHT, GAP, TOP, SIDE, MAX = 300, 68, 8, 64, 16, 4
local ACCENTS = {
	alert = Color3.fromRGB(240, 100, 110),
	ok = Color3.fromRGB(79, 195, 138),
	info = Color3.fromRGB(124, 196, 245),
}

return function(ctx)
	local gui = Instance.new("ScreenGui")
	gui.Name = "FrostClientNotify"
	gui.ResetOnSpawn = false
	gui.IgnoreGuiInset = true
	gui.DisplayOrder = 10001
	gui.Parent = ctx.Parent

	local cards = {}
	local running = true

	local function slide(card, position, seconds)
		TweenService:Create(card, TweenInfo.new(seconds, Enum.EasingStyle.Quint), { Position = position }):Play()
	end

	local function layout()
		for i, card in ipairs(cards) do
			slide(card, UDim2.new(1, -SIDE, 0, TOP + (i - 1) * (HEIGHT + GAP)), 0.25)
		end
	end

	local function remove(card)
		local index = table.find(cards, card)
		if not index then return end
		table.remove(cards, index)
		slide(card, UDim2.new(1, WIDTH + 20, 0, card.Position.Y.Offset), 0.25)
		task.delay(0.27, function() card:Destroy() end)
		layout()
	end

	local function text(parent, str, y, height, font, color)
		local label = Instance.new("TextLabel")
		label.BackgroundTransparency = 1
		label.Position = UDim2.fromOffset(16, y)
		label.Size = UDim2.new(1, -28, 0, height)
		label.Font = font
		label.TextSize = 13
		label.TextColor3 = color
		label.Text = str
		label.TextWrapped = true
		label.TextTruncate = Enum.TextTruncate.AtEnd
		label.TextXAlignment = Enum.TextXAlignment.Left
		label.TextYAlignment = Enum.TextYAlignment.Top
		label.Parent = parent
	end

	local notifier = {}

	function notifier.Notify(title, message, seconds, kind)
		if not running then return end
		while #cards >= MAX do remove(cards[1]) end
		local accent = ACCENTS[kind] or ACCENTS.info

		local card = Instance.new("TextButton")
		card.Text = ""
		card.AutoButtonColor = false
		card.AnchorPoint = Vector2.new(1, 0)
		card.Size = UDim2.fromOffset(WIDTH, HEIGHT)
		card.BackgroundColor3 = Color3.fromRGB(22, 25, 29)
		card.BorderSizePixel = 0
		card.ClipsDescendants = true
		local corner = Instance.new("UICorner")
		corner.CornerRadius = UDim.new(0, 8)
		corner.Parent = card
		local bar = Instance.new("Frame")
		bar.BackgroundColor3 = accent
		bar.BorderSizePixel = 0
		bar.Size = UDim2.new(0, 4, 1, 0)
		bar.Parent = card

		text(card, tostring(title or "Frost Client"), 10, 16, Enum.Font.GothamBold, accent)
		text(card, tostring(message or ""), 30, 32, Enum.Font.Gotham, Color3.fromRGB(233, 235, 238))

		table.insert(cards, card)
		local y = TOP + (#cards - 1) * (HEIGHT + GAP)
		card.Position = UDim2.new(1, WIDTH + 20, 0, y)
		card.Parent = gui
		slide(card, UDim2.new(1, -SIDE, 0, y), 0.35)
		card.MouseButton1Click:Connect(function() remove(card) end)
		task.delay(tonumber(seconds) or 8, function() remove(card) end)
	end

	function notifier.Unload()
		running = false
		table.clear(cards)
		gui:Destroy()
	end

	return notifier
end
