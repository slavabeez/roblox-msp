local HttpService = game:GetService("HttpService")
local CoreGui = game:GetService("CoreGui")
local Players = game:GetService("Players")
local UserInputService = game:GetService("UserInputService")

local WS_URL = "ws://127.0.0.1:8765"
local USSI_URL = "https://raw.githubusercontent.com/luau/UniversalSynSaveInstance/main/saveinstance.luau"
local CHUNK_SIZE = 1572864

local cachedSaveInstance = nil
local activeWs = nil
local forceReconnect = false
local commandCount = 0

-- // HUD Setup // --
local function getUiRoot(): Instance
    if gethui then
        local ok, root = pcall(gethui)
        if ok and root then
            return root
        end
    end
    local okCore = pcall(function()
        return CoreGui.Name
    end)
    if okCore then
        return CoreGui
    end
    return Players.LocalPlayer:WaitForChild("PlayerGui")
end

local uiRoot = getUiRoot()
local existing = uiRoot:FindFirstChild("McpBridgeHud")
if existing then
    existing:Destroy()
end

local screenGui = Instance.new("ScreenGui")
screenGui.Name = "McpBridgeHud"
screenGui.ResetOnSpawn = false
screenGui.IgnoreGuiInset = true
screenGui.DisplayOrder = 999999
screenGui.Parent = uiRoot

local mainFrame = Instance.new("Frame")
mainFrame.Name = "Card"
mainFrame.Size = UDim2.new(0, 235, 0, 74)
mainFrame.Position = UDim2.new(1, -250, 0, 52)
mainFrame.BackgroundColor3 = Color3.fromRGB(18, 19, 24)
mainFrame.BorderSizePixel = 0
mainFrame.Parent = screenGui

local corner = Instance.new("UICorner")
corner.CornerRadius = UDim.new(0, 8)
corner.Parent = mainFrame

local stroke = Instance.new("UIStroke")
stroke.Color = Color3.fromRGB(48, 52, 66)
stroke.Thickness = 1
stroke.Parent = mainFrame

local statusDot = Instance.new("Frame")
statusDot.Size = UDim2.new(0, 10, 0, 10)
statusDot.Position = UDim2.new(0, 12, 0, 14)
statusDot.BackgroundColor3 = Color3.fromRGB(235, 175, 52)
statusDot.BorderSizePixel = 0
statusDot.Parent = mainFrame

local dotCorner = Instance.new("UICorner")
dotCorner.CornerRadius = UDim.new(1, 0)
dotCorner.Parent = statusDot

local titleLabel = Instance.new("TextLabel")
titleLabel.Size = UDim2.new(1, -85, 0, 20)
titleLabel.Position = UDim2.new(0, 28, 0, 9)
titleLabel.BackgroundTransparency = 1
titleLabel.Font = Enum.Font.GothamBold
titleLabel.TextSize = 12
titleLabel.TextXAlignment = Enum.TextXAlignment.Left
titleLabel.TextColor3 = Color3.fromRGB(235, 238, 245)
titleLabel.Text = "MCP: CONNECTING..."
titleLabel.Parent = mainFrame

local infoLabel = Instance.new("TextLabel")
infoLabel.Size = UDim2.new(1, -24, 0, 16)
infoLabel.Position = UDim2.new(0, 12, 0, 31)
infoLabel.BackgroundTransparency = 1
infoLabel.Font = Enum.Font.Code
infoLabel.TextSize = 11
infoLabel.TextXAlignment = Enum.TextXAlignment.Left
infoLabel.TextTruncate = Enum.TextTruncate.AtEnd
infoLabel.TextColor3 = Color3.fromRGB(150, 158, 178)
infoLabel.Text = "127.0.0.1:8765 | req: 0"
infoLabel.Parent = mainFrame

local actionLabel = Instance.new("TextLabel")
actionLabel.Size = UDim2.new(1, -24, 0, 16)
actionLabel.Position = UDim2.new(0, 12, 0, 49)
actionLabel.BackgroundTransparency = 1
actionLabel.Font = Enum.Font.Code
actionLabel.TextSize = 11
actionLabel.TextXAlignment = Enum.TextXAlignment.Left
actionLabel.TextTruncate = Enum.TextTruncate.AtEnd
actionLabel.TextColor3 = Color3.fromRGB(120, 195, 255)
actionLabel.Text = "last: idle"
actionLabel.Parent = mainFrame

local reconnectBtn = Instance.new("TextButton")
reconnectBtn.Size = UDim2.new(0, 24, 0, 18)
reconnectBtn.Position = UDim2.new(1, -54, 0, 10)
reconnectBtn.BackgroundColor3 = Color3.fromRGB(32, 35, 44)
reconnectBtn.BorderSizePixel = 0
reconnectBtn.Font = Enum.Font.GothamBold
reconnectBtn.TextSize = 11
reconnectBtn.TextColor3 = Color3.fromRGB(210, 215, 228)
reconnectBtn.Text = "R"
reconnectBtn.Parent = mainFrame

local recCorner = Instance.new("UICorner")
recCorner.CornerRadius = UDim.new(0, 4)
recCorner.Parent = reconnectBtn

local collapseBtn = Instance.new("TextButton")
collapseBtn.Size = UDim2.new(0, 20, 0, 18)
collapseBtn.Position = UDim2.new(1, -26, 0, 10)
collapseBtn.BackgroundColor3 = Color3.fromRGB(32, 35, 44)
collapseBtn.BorderSizePixel = 0
collapseBtn.Font = Enum.Font.GothamBold
collapseBtn.TextSize = 11
collapseBtn.TextColor3 = Color3.fromRGB(210, 215, 228)
collapseBtn.Text = "-"
collapseBtn.Parent = mainFrame

local colCorner = Instance.new("UICorner")
colCorner.CornerRadius = UDim.new(0, 4)
colCorner.Parent = collapseBtn

local collapsed = false
collapseBtn.MouseButton1Click:Connect(function()
    collapsed = not collapsed
    infoLabel.Visible = not collapsed
    actionLabel.Visible = not collapsed
    collapseBtn.Text = collapsed and "+" or "-"
    mainFrame.Size = collapsed and UDim2.new(0, 235, 0, 36) or UDim2.new(0, 235, 0, 74)
end)

reconnectBtn.MouseButton1Click:Connect(function()
    forceReconnect = true
    if activeWs then
        pcall(function()
            activeWs:Close()
        end)
    end
end)

local dragging = false
local dragStart, startPos
mainFrame.InputBegan:Connect(function(input)
    if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
        dragging = true
        dragStart = input.Position
        startPos = mainFrame.Position
    end
end)
UserInputService.InputChanged:Connect(function(input)
    if dragging and (input.UserInputType == Enum.UserInputType.MouseMovement or input.UserInputType == Enum.UserInputType.Touch) then
        local delta = input.Position - dragStart
        mainFrame.Position = UDim2.new(
            startPos.X.Scale,
            startPos.X.Offset + delta.X,
            startPos.Y.Scale,
            startPos.Y.Offset + delta.Y
        )
    end
end)
UserInputService.InputEnded:Connect(function(input)
    if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
        dragging = false
    end
end)

local function updateHud(state: string, color: Color3, lastCmd: string?)
    statusDot.BackgroundColor3 = color
    titleLabel.Text = "MCP: " .. state
    infoLabel.Text = string.format("127.0.0.1:8765 | req: %d", commandCount)
    if lastCmd then
        actionLabel.Text = "last: " .. lastCmd
    end
end

-- // Executor Helpers // --
local function connectSocket(url: string)
    if WebSocket and WebSocket.connect then
        return WebSocket.connect(url)
    elseif syn and syn.websocket and syn.websocket.connect then
        return syn.websocket.connect(url)
    elseif websocket_connect then
        return websocket_connect(url)
    end
    error("Executor missing WebSocket.connect")
end

local function base64Encode(raw: string): string
    if crypt and crypt.base64encode then
        return crypt.base64encode(raw)
    elseif base64_encode then
        return base64_encode(raw)
    end
    error("Executor missing base64encode")
end

local function getUniversalSaveInstance()
    if cachedSaveInstance then
        return cachedSaveInstance
    end
    local src = game:HttpGet(USSI_URL)
    local fn, err = loadstring(src)
    assert(fn, "Failed to compile USSI: " .. tostring(err))
    cachedSaveInstance = fn()
    return cachedSaveInstance
end

local function resolveInstance(pathStr: string): Instance?
    if pathStr == "game" or pathStr == "" then
        return game
    end
    local current: Instance = game
    for segment in string.gmatch(pathStr, "[^%.]+") do
        if segment ~= "game" then
            local nextInst = current:FindFirstChild(segment)
            if not nextInst then
                return nil
            end
            current = nextInst
        end
    end
    return current
end

local function serializeTree(inst: Instance, depth: number, maxDepth: number)
    local node = {
        Name = inst.Name,
        ClassName = inst.ClassName,
        Path = inst:GetFullName(),
        Children = {}
    }
    if depth < maxDepth then
        for _, child in ipairs(inst:GetChildren()) do
            table.insert(node.Children, serializeTree(child, depth + 1, maxDepth))
        end
    end
    return node
end

local function extractKeyframesJson(seq: Instance)
    local frames = {}
    for _, kf in ipairs(seq:GetChildren()) do
        if kf:IsA("Keyframe") then
            local poses = {}
            for _, pose in ipairs(kf:GetDescendants()) do
                if pose:IsA("Pose") then
                    local cf = pose.CFrame
                    table.insert(poses, {
                        name = pose.Name,
                        weight = pose.Weight,
                        easing_style = pose.EasingStyle.Name,
                        easing_dir = pose.EasingDirection.Name,
                        cframe = { cf:GetComponents() }
                    })
                end
            end
            table.insert(frames, {
                time = kf.Time,
                name = kf.Name,
                poses = poses
            })
        end
    end
    return frames
end

local function dumpAnimations(rootInst: Instance, saveFiles: boolean)
    local results = {}
    local seenIds = {}

    for _, desc in ipairs(rootInst:GetDescendants()) do
        if desc:IsA("Animation") then
            local rawId = desc.AnimationId
            local numericId = string.match(rawId, "%d+")
            local entry = {
                name = desc.Name,
                path = desc:GetFullName(),
                raw_id = rawId,
                asset_id = numericId or "none",
                rbxm_base64 = nil,
                keyframes = nil,
                fetch_error = nil
            }

            if saveFiles and numericId and not seenIds[numericId] then
                seenIds[numericId] = true
                local ok, objects = pcall(function()
                    return game:GetObjects("rbxassetid://" .. numericId)
                end)
                if ok and objects and objects[1] then
                    local seq = objects[1]
                    local tmpFile = "_mcp_anim_" .. numericId .. ".rbxm"
                    if saveinstance and writefile and readfile and isfile and not isfile(tmpFile) then
                        pcall(function()
                            saveinstance(seq, { FilePath = tmpFile, Noscripts = true })
                        end)
                        if isfile(tmpFile) then
                            entry.rbxm_base64 = base64Encode(readfile(tmpFile))
                            if delfile then
                                pcall(delfile, tmpFile)
                            end
                        end
                    end
                    if seq:IsA("KeyframeSequence") then
                        entry.keyframes = extractKeyframesJson(seq)
                    end
                    seq:Destroy()
                else
                    entry.fetch_error = tostring(objects)
                end
            end
            table.insert(results, entry)
        end
    end
    return { animations = results }
end

local function placeFilename(prefix: unknown, placeId: string): string
    if prefix == nil then
        prefix = "place_" .. placeId
    end
    assert(
        type(prefix) == "string" and string.match(prefix, "^[A-Za-z0-9_.%-]+$"),
        "Invalid place file prefix"
    )

    local filename = prefix .. "_" .. placeId .. ".rbxlx"
    local stem = string.upper(string.match(filename, "^[^.]+") or "")
    assert(
        stem ~= "CON" and stem ~= "PRN" and stem ~= "AUX" and stem ~= "NUL"
            and not string.match(stem, "^COM[1-9]$")
            and not string.match(stem, "^LPT[1-9]$"),
        "Invalid place filename"
    )
    return filename
end

local function dumpAndStreamPlace(ws, payload: table)
    assert(readfile and isfile, "Executor missing readfile/isfile")
    local placeId = tostring(game.PlaceId)
    local outName = placeFilename(payload.prefix, placeId)
    assert(not isfile(outName), "Place file already exists")

    local ussi = getUniversalSaveInstance()
    ussi({
        FilePath = outName,
        Decompile = payload.decompile ~= false,
        SaveTerrain = payload.terrain ~= false,
        NilInstances = payload.nil_instances ~= false,
        RemovePlayerCharacters = true,
        ShowStatus = false
    })

    assert(isfile(outName), "SaveInstance finished without writing file")
    local fileContent = readfile(outName)
    local totalLen = #fileContent
    local transferId = HttpService:GenerateGUID(false)
    local chunkIndex = 0

    for offset = 1, totalLen, CHUNK_SIZE do
        local slice = string.sub(fileContent, offset, offset + CHUNK_SIZE - 1)
        ws:Send(HttpService:JSONEncode({
            type = "file_chunk",
            transfer_id = transferId,
            index = chunkIndex,
            data = base64Encode(slice)
        }))
        chunkIndex += 1
        task.wait(0.02)
    end

    if delfile then
        pcall(delfile, outName)
    end

    return {
        transfer_id = transferId,
        total_chunks = chunkIndex,
        filename = outName,
        place_id = placeId
    }
end

local function handlePayload(ws, msgJson: string): string?
    local ok, req = pcall(function()
        return HttpService:JSONDecode(msgJson)
    end)
    if not ok or type(req) ~= "table" then
        return nil
    end

    local id = req.id
    local action = req.action
    local payload = req.payload or {}

    commandCount += 1
    updateHud("BUSY", Color3.fromRGB(90, 175, 255), tostring(action))

    local status, resData = pcall(function()
        if action == "get_info" then
            local lp = Players.LocalPlayer
            return {
                place_id = game.PlaceId,
                game_id = game.GameId,
                job_id = game.JobId,
                player = lp and { name = lp.Name, user_id = lp.UserId } or nil
            }
        elseif action == "get_tree" then
            local root = resolveInstance(payload.root or "game")
            assert(root, "Instance path not found: " .. tostring(payload.root))
            return serializeTree(root, 0, payload.depth or 3)
        elseif action == "search" then
            local root = resolveInstance(payload.root or "game")
            assert(root, "Search root not found: " .. tostring(payload.root))
            local q = string.lower(payload.query or "")
            local cls = payload.class_filter or ""
            local maxItems = payload.limit or 100
            local matches = {}
            for _, desc in ipairs(root:GetDescendants()) do
                if #matches >= maxItems then
                    break
                end
                local classMatch = (cls == "") or desc:IsA(cls)
                local nameMatch = (q == "") or (string.find(string.lower(desc.Name), q, 1, true) ~= nil)
                if classMatch and nameMatch then
                    table.insert(matches, {
                        Name = desc.Name,
                        ClassName = desc.ClassName,
                        Path = desc:GetFullName()
                    })
                end
            end
            return { count = #matches, results = matches }
        elseif action == "exec" then
            local fn, err = loadstring(payload.code or "")
            assert(fn, tostring(err))
            return { output = tostring(fn()) }
        elseif action == "decompile_script" then
            assert(decompile, "Executor does not expose decompile()")
            local target = resolveInstance(payload.path or "")
            assert(target and target:IsA("LuaSourceContainer"), "Target is not a script: " .. tostring(payload.path))
            return { source = decompile(target) }
        elseif action == "dump_animations" then
            local root = resolveInstance(payload.root or "game")
            assert(root, "Search root not found: " .. tostring(payload.root))
            return dumpAnimations(root, payload.save_files ~= false)
        elseif action == "save_place" then
            return dumpAndStreamPlace(ws, payload)
        else
            error("Unknown action: " .. tostring(action))
        end
    end)

    updateHud("CONNECTED", Color3.fromRGB(68, 214, 118), tostring(action) .. (status and " [ok]" or " [err]"))

    if status then
        return HttpService:JSONEncode({ id = id, type = "response", data = resData })
    else
        return HttpService:JSONEncode({ id = id, type = "response", error = tostring(resData) })
    end
end

task.spawn(function()
    while true do
        forceReconnect = false
        updateHud("CONNECTING...", Color3.fromRGB(235, 175, 52), nil)

        local ok, ws = pcall(connectSocket, WS_URL)
        if ok and ws then
            activeWs = ws
            local closed = false
            updateHud("CONNECTED", Color3.fromRGB(68, 214, 118), "ready")

            ws.OnMessage:Connect(function(msg)
                task.spawn(function()
                    local reply = handlePayload(ws, msg)
                    if reply and not closed then
                        ws:Send(reply)
                    end
                end)
            end)

            ws.OnClose:Connect(function()
                closed = true
            end)

            while not closed and not forceReconnect do
                task.wait(0.5)
            end
            activeWs = nil
            updateHud("DISCONNECTED", Color3.fromRGB(235, 78, 78), "socket closed")
        else
            updateHud("OFFLINE (RETRY)", Color3.fromRGB(235, 78, 78), "no server on :8765")
        end
        task.wait(2)
    end
end)