-- Built by Olivia — https://discord.gg/ojailbreaks
-- PC bridge v2. Run inside the desktop executor; keep mcp server.py unchanged.
-- Startup is manual: press R after starting the Python server. No executor GUI helpers are called by default.
-- Optional settings: getgenv().McpBridgePcOptions = { AutoConnect = true, AutoReconnect = true }

pcall(print, "[MCP PC v2] BOOT")

local HttpService = game:GetService("HttpService")
local Players = game:GetService("Players")
local UserInputService = game:GetService("UserInputService")

local environment = _G
if type(getgenv) == "function" then
    local ok, value = pcall(getgenv)
    if ok and type(value) == "table" then environment = value end
end
local options = type(environment.McpBridgePcOptions) == "table" and environment.McpBridgePcOptions or {}
local port = options.Port
if port == nil then port = 8876 end
assert(type(port) == "number" and port == math.floor(port) and port >= 1 and port <= 65535,
    "McpBridgePcOptions.Port must be an integer from 1 to 65535")
local WS_ADDRESS = "127.0.0.1:" .. port
local KEY = "__McpPcBridgeV2"
local previous = environment[KEY]
if type(previous) == "table" and type(previous.Stop) == "function" then
    pcall(print, "[MCP PC v2] PREVIOUS_STOP_BEGIN")
    pcall(previous.Stop)
    pcall(print, "[MCP PC v2] PREVIOUS_STOP_END")
end

local WS_URL = "ws://" .. WS_ADDRESS
local CHUNK_SIZE = 1024 * 1024
local MAX_REQUEST_BYTES = 1024 * 1024
local MAX_RESPONSE_BYTES = 24 * 1024 * 1024
local MAX_PLACE_BYTES = 256 * 1024 * 1024
local MAX_SCAN = 100000
local MAX_TREE_NODES = 6000
local MAX_QUEUE = 8
local DEADLINES = { get_info = 8, get_tree = 18, search = 18, exec = 28,
    decompile_script = 43, dump_animations = 58, save_place = 295 }

local state = { stopped = false, connecting = false, connections = {}, session = nil, manager = nil,
    gui = nil, count = 0, epoch = 0, lastError = "", connectionRequested = options.AutoConnect == true,
    stage = "ENV_READY", trace = {} }
environment[KEY] = state

local function trace(stage, detail)
    state.stage = stage
    local entry = "[MCP PC v2] " .. stage .. (detail and (" | " .. tostring(detail)) or "")
    table.insert(state.trace, entry)
    if #state.trace > 32 then table.remove(state.trace, 1) end
    if options.Diagnostics ~= false then pcall(print, entry) end
end
trace("ENV_READY")

local function cancelThread(thread)
    if thread and thread ~= coroutine.running() then pcall(task.cancel, thread) end
end

local function disconnectAll(connections)
    for _, connection in ipairs(connections) do pcall(function() connection:Disconnect() end) end
    for index = #connections, 1, -1 do connections[index] = nil end
end

function state.Stop()
    if state.stopped then return end
    trace("STOP_BEGIN")
    state.stopped = true
    state.epoch = state.epoch + 1
    if state.session then state.session.Close() end
    -- A yielding connector still owns a possible late socket; let it return and close that socket.
    if not state.connecting then cancelThread(state.manager) end
    disconnectAll(state.connections)
    if state.gui then pcall(function() state.gui:Destroy() end) end
    if environment[KEY] == state then environment[KEY] = nil end
    trace("STOP_END")
end

function state.Reconnect()
    if state.stopped then return end
    state.epoch = state.epoch + 1
    state.connectionRequested = true
    if state.session then state.session.Close() end
end

local function bind(signal, callback)
    local connection = signal:Connect(callback)
    table.insert(state.connections, connection)
    return connection
end

local function uiParent()
    if options.UseExecutorGui == true then
        trace("EXECUTOR_GUI_BEGIN")
        if type(gethui) == "function" then
            local ok, value = pcall(gethui)
            if ok and value then return value end
        end
        return game:GetService("CoreGui")
    end
    local player = Players.LocalPlayer
    assert(player, "PC bridge: wait until Roblox has joined a place")
    local playerGui = player:FindFirstChild("PlayerGui") or player:WaitForChild("PlayerGui", 10)
    assert(playerGui, "PC bridge: PlayerGui not available")
    return playerGui
end

local function create(class, properties, parent)
    local object = Instance.new(class)
    for property, value in pairs(properties) do object[property] = value end
    object.Parent = parent
    return object
end

trace("GUI_BEGIN")
local gui = create("ScreenGui", { Name = "McpBridgePcV2", ResetOnSpawn = false,
    IgnoreGuiInset = true, DisplayOrder = 999999, ZIndexBehavior = Enum.ZIndexBehavior.Sibling }, nil)
state.gui = gui
if options.UseExecutorGui == true and syn and type(syn.protect_gui) == "function" then
    trace("PROTECT_GUI_BEGIN")
    pcall(syn.protect_gui, gui)
end
local parentOk, parentError = pcall(function() gui.Parent = uiParent() end)
if not parentOk then
    trace("GUI_ERROR", parentError)
    state.Stop()
    error(tostring(parentError))
end

local card = create("Frame", { Name = "Card", Size = UDim2.new(0, 324, 0, 132),
    Position = UDim2.new(1, -344, 0, 56), BackgroundColor3 = Color3.fromRGB(22, 24, 31),
    BorderSizePixel = 0, Active = true }, gui)
create("UICorner", { CornerRadius = UDim.new(0, 10) }, card)
create("UIStroke", { Color = Color3.fromRGB(57, 64, 80), Thickness = 1 }, card)
local header = create("Frame", { Name = "DragHandle", Size = UDim2.new(1, 0, 0, 36),
    BackgroundTransparency = 1, Active = true }, card)
local dot = create("Frame", { Size = UDim2.new(0, 8, 0, 8), Position = UDim2.new(0, 13, 0, 14),
    BackgroundColor3 = Color3.fromRGB(239, 183, 72), BorderSizePixel = 0 }, header)
create("UICorner", { CornerRadius = UDim.new(1, 0) }, dot)
local function label(name, text, y, size, color)
    return create("TextLabel", { Name = name, Text = text, Position = UDim2.new(0, 13, 0, y),
        Size = UDim2.new(1, -26, 0, 18), BackgroundTransparency = 1,
        Font = Enum.Font.Code, TextSize = size, TextXAlignment = Enum.TextXAlignment.Left,
        TextColor3 = color, TextTruncate = Enum.TextTruncate.AtEnd }, card)
end
local title = label("Status", "MCP / PC V2", 9, 13, Color3.fromRGB(237, 241, 250))
title.Position = UDim2.new(0, 28, 0, 9)
title.Size = UDim2.new(1, -144, 0, 18)
local info = label("Info", WS_ADDRESS .. " | req: 0", 40, 11, Color3.fromRGB(153, 164, 185))
local action = label("Action", "R: connect after starting Python server", 62, 11, Color3.fromRGB(111, 191, 255))
local hint = label("Hint", "RightCtrl: hide | drag header to move", 84, 10, Color3.fromRGB(123, 134, 157))
label("Credit", "Built by Olivia | discord.gg/ojailbreaks", 106, 10, Color3.fromRGB(153, 164, 185))

local function button(name, text, x)
    local result = create("TextButton", { Name = name, Text = text, Size = UDim2.new(0, 26, 0, 22),
        Position = UDim2.new(1, x, 0, 7), BackgroundColor3 = Color3.fromRGB(38, 44, 57),
        BorderSizePixel = 0, Font = Enum.Font.GothamBold, TextSize = 12,
        TextColor3 = Color3.fromRGB(220, 229, 245) }, header)
    create("UICorner", { CornerRadius = UDim.new(0, 5) }, result)
    return result
end
local reconnectButton = button("Reconnect", "R", -96)
local collapseButton = button("Collapse", "-", -66)
local closeButton = button("Close", "X", -36)
bind(reconnectButton.MouseButton1Click, state.Reconnect)
bind(closeButton.MouseButton1Click, state.Stop)
local collapsed = false
bind(collapseButton.MouseButton1Click, function()
    collapsed = not collapsed
    for _, child in ipairs(card:GetChildren()) do
        if child:IsA("TextLabel") and child ~= title then child.Visible = not collapsed end
    end
    card.Size = UDim2.new(0, 324, 0, collapsed and 36 or 132)
    collapseButton.Text = collapsed and "+" or "-"
end)

local toggleKey = Enum.KeyCode.RightControl
if type(options.ToggleKey) == "string" then
    local ok, keyCode = pcall(function() return Enum.KeyCode[options.ToggleKey] end)
    if ok and keyCode and keyCode ~= Enum.KeyCode.Unknown then toggleKey = keyCode end
end
hint.Text = toggleKey.Name .. ": hide | drag header to move"
bind(UserInputService.InputBegan, function(input, processed)
    if not processed and not UserInputService:GetFocusedTextBox() and input.KeyCode == toggleKey then
        gui.Enabled = not gui.Enabled
    end
end)
local dragging, dragStart, startPosition
bind(header.InputBegan, function(input)
    if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
        dragging, dragStart, startPosition = true, input.Position, card.Position
    end
end)
bind(UserInputService.InputChanged, function(input)
    if dragging and (input.UserInputType == Enum.UserInputType.MouseMovement or input.UserInputType == Enum.UserInputType.Touch) then
        local delta = input.Position - dragStart
        local camera = workspace.CurrentCamera
        local viewport = camera and camera.ViewportSize
        local x = startPosition.X.Offset + delta.X
        local y = startPosition.Y.Offset + delta.Y
        if viewport then
            local baseX, baseY = startPosition.X.Scale * viewport.X, startPosition.Y.Scale * viewport.Y
            x = math.clamp(x, 8 - baseX, math.max(8, viewport.X - 332) - baseX)
            y = math.clamp(y, 8 - baseY, math.max(8, viewport.Y - card.Size.Y.Offset - 8) - baseY)
        end
        card.Position = UDim2.new(startPosition.X.Scale, x, startPosition.Y.Scale, y)
    end
end)
bind(UserInputService.InputEnded, function(input)
    if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then dragging = false end
end)
trace("GUI_READY")

local function setHud(status, text, failed)
    if state.stopped then return end
    title.Text = "MCP / " .. status
    info.Text = WS_ADDRESS .. " | req: " .. state.count
    action.Text = string.sub(tostring(text or ""), 1, 180):gsub("[\r\n]", " ")
    dot.BackgroundColor3 = failed and Color3.fromRGB(248, 105, 113)
        or (status == "CONNECTED" and Color3.fromRGB(85, 215, 160) or Color3.fromRGB(111, 191, 255))
end

local function connector()
    if WebSocket and type(WebSocket.connect) == "function" then return WebSocket.connect end
    if syn and syn.websocket and type(syn.websocket.connect) == "function" then return syn.websocket.connect end
    if websocket and type(websocket.connect) == "function" then return websocket.connect end
    if type(websocket_connect) == "function" then return websocket_connect end
    error("Executor missing WebSocket.connect / syn.websocket.connect / websocket_connect")
end

local function live(session)
    return not state.stopped and session.alive and state.session == session
end

local function checkpoint(context, shouldYield)
    assert(live(context.session), "Connection closed; command cancelled")
    assert(os.clock() <= context.deadline, "Command deadline exceeded")
    if shouldYield then task.wait(); assert(live(context.session), "Connection closed; command cancelled") end
end

local function cleanup(context)
    for index = #context.cleanup, 1, -1 do pcall(context.cleanup[index]); context.cleanup[index] = nil end
end

local function send(session, data)
    assert(live(session), "Connection closed")
    local encoded = HttpService:JSONEncode(data)
    assert(#encoded <= MAX_RESPONSE_BYTES, "Response too large; narrow the requested root")
    local ok, result = pcall(function() return session.ws:Send(encoded) end)
    if not ok or result == false then
        session.Close()
        error("WebSocket send failed: " .. tostring(result))
    end
end

local function failure(session, id, message)
    if not live(session) then return end
    local ok = pcall(send, session, { id = id, type = "response", error = string.sub(tostring(message), 1, 2000) })
    if not ok then session.Close() end
end

local alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local function base64Encode(raw)
    local native = (crypt and crypt.base64encode)
        or (crypt and type(crypt.base64) == "table" and crypt.base64.encode)
        or (syn and syn.crypt and type(syn.crypt.base64) == "table" and syn.crypt.base64.encode)
        or base64_encode
    if type(native) == "function" then
        local ok, encoded = pcall(native, raw)
        if ok and type(encoded) == "string" and #encoded == math.ceil(#raw / 3) * 4 then return encoded end
    end
    -- Complete triples and the padded tail are handled separately, including binary strings.
    local count = #raw - (#raw % 3)
    local encoded = (raw:sub(1, count):gsub("...", function(group)
        local a, b, c = string.byte(group, 1, 3)
        local value = a * 65536 + b * 256 + c
        local first, second = math.floor(value / 262144) % 64, math.floor(value / 4096) % 64
        local third, fourth = math.floor(value / 64) % 64, value % 64
        return alphabet:sub(first + 1, first + 1) .. alphabet:sub(second + 1, second + 1)
            .. alphabet:sub(third + 1, third + 1) .. alphabet:sub(fourth + 1, fourth + 1)
    end))
    local remaining = #raw - count
    if remaining == 0 then return encoded end
    local a = string.byte(raw, count + 1)
    local b = remaining == 2 and string.byte(raw, count + 2) or 0
    local first = math.floor(a / 4)
    local second = (a % 4) * 16 + math.floor(b / 16)
    local third = (b % 16) * 4
    return encoded .. alphabet:sub(first + 1, first + 1) .. alphabet:sub(second + 1, second + 1)
        .. (remaining == 2 and alphabet:sub(third + 1, third + 1) or "=") .. "="
end

local function integer(value, default, minimum, maximum, name)
    if value == nil then return default end
    assert(type(value) == "number" and value == math.floor(value) and value >= minimum and value <= maximum,
        name .. " must be an integer from " .. minimum .. " to " .. maximum)
    return value
end

local function text(value, default, maximum, name)
    if value == nil then return default end
    assert(type(value) == "string" and #value <= maximum, name .. " must be a string of at most " .. maximum .. " bytes")
    return value
end

local function resolve(path)
    path = text(path, "game", 4096, "root/path")
    if path == "" or path == "game" then return game end
    assert(path:sub(1, 1) ~= "." and path:sub(-1) ~= "." and not path:find("..", 1, true), "Invalid instance path")
    local current, first = game, true
    for segment in path:gmatch("[^.]+") do
        if not (first and segment == "game") then
            current = current:FindFirstChild(segment)
            assert(current, "Instance path not found: " .. path)
        end
        first = false
    end
    return current
end

local function visit(context, root, callback)
    local stack = { { children = root:GetChildren(), index = 1 } }
    local count = 0
    while #stack > 0 do
        local level = stack[#stack]
        local object = level.children[level.index]
        if not object then
            table.remove(stack)
        else
            level.index = level.index + 1
            count = count + 1
            assert(count <= MAX_SCAN, "Scan limit exceeded; use a narrower root")
            checkpoint(context, count % 150 == 0)
            if callback(object) == false then return end
            table.insert(stack, { children = object:GetChildren(), index = 1 })
        end
    end
end

local function tree(context, root, maxDepth)
    local count = 0
    local function node(object, depth)
        count = count + 1
        assert(count <= MAX_TREE_NODES, "Tree limit exceeded; reduce max_depth or narrow root")
        checkpoint(context, count % 150 == 0)
        local output = { Name = object.Name, ClassName = object.ClassName, Path = object:GetFullName(), Children = {} }
        if depth < maxDepth then
            for _, child in ipairs(object:GetChildren()) do table.insert(output.Children, node(child, depth + 1)) end
        end
        return output
    end
    return node(root, 0)
end

local cachedSaver
function state.SetSaveInstance(callback)
    assert(not state.stopped, "Bridge is stopped")
    assert(type(callback) == "function", "SaveInstance callback must be a function")
    cachedSaver = callback
end

local function saver()
    if cachedSaver then return cachedSaver end
    if type(options.SaveInstance) == "function" then cachedSaver = options.SaveInstance
    elseif type(options.SaveInstanceURL) == "string" and options.SaveInstanceURL ~= "" then
        assert(options.SaveInstanceURL:match("^https://"), "SaveInstanceURL must use HTTPS")
        assert(type(loadstring) == "function", "Executor missing loadstring")
        local source = game:HttpGet(options.SaveInstanceURL)
        local compiled, reason = loadstring(source, "McpPcSaveInstance")
        assert(compiled, tostring(reason))
        cachedSaver = compiled()
    elseif type(saveinstance) == "function" then cachedSaver = saveinstance end
    assert(type(cachedSaver) == "function", "Executor missing saveinstance; configure McpBridgePcOptions.SaveInstance")
    return cachedSaver
end

local function temporary(context, extension)
    assert(type(isfile) == "function" and type(readfile) == "function" and type(delfile) == "function",
        "File export requires isfile, readfile and delfile")
    local name = "mcp_pc_v2_" .. HttpService:GenerateGUID(false):gsub("[^%w]", "") .. extension
    assert(not isfile(name), "Temporary file already exists")
    table.insert(context.cleanup, function() if isfile(name) then delfile(name) end end)
    return name
end

local function readSaved(context, name)
    checkpoint(context)
    assert(isfile(name), "saveinstance returned without writing the requested FilePath: " .. name)
    local bytes = readfile(name)
    assert(type(bytes) == "string" and #bytes > 0, "saveinstance produced an empty file")
    assert(#bytes <= MAX_PLACE_BYTES, "Export exceeds 256 MiB limit")
    return bytes
end

local function filename(prefix)
    prefix = text(prefix, "place_dump", 80, "prefix")
    assert(prefix:match("^[A-Za-z0-9_.%-]+$"), "Invalid place file prefix")
    local name = prefix .. "_" .. tostring(game.PlaceId) .. ".rbxlx"
    local stem = (name:match("^[^.]+") or ""):upper()
    assert(stem ~= "CON" and stem ~= "PRN" and stem ~= "AUX" and stem ~= "NUL"
        and not stem:match("^COM[1-9]$") and not stem:match("^LPT[1-9]$"), "Invalid Windows filename")
    return name
end

local function keyframes(context, sequence)
    local frames, poseCount = {}, 0
    for _, frame in ipairs(sequence:GetChildren()) do
        if frame:IsA("Keyframe") then
            assert(#frames < 4096, "Animation keyframe limit exceeded")
            local poses = {}
            visit(context, frame, function(pose)
                if pose:IsA("Pose") then
                    poseCount = poseCount + 1
                    assert(poseCount <= 20000, "Animation pose limit exceeded")
                    table.insert(poses, { name = pose.Name, path = pose:GetFullName(), weight = pose.Weight,
                        easing_style = pose.EasingStyle.Name, easing_dir = pose.EasingDirection.Name,
                        cframe = { pose.CFrame:GetComponents() } })
                end
            end)
            table.insert(frames, { time = frame.Time, name = frame.Name, poses = poses })
        end
    end
    table.sort(frames, function(a, b) return a.time < b.time end)
    return frames
end

local function animations(context, payload)
    local found, seen = {}, {}
    visit(context, resolve(payload.root), function(object)
        if object:IsA("Animation") then
            assert(#found < 250, "Animation limit exceeded; use a narrower root")
            local raw = object.AnimationId
            local asset = raw:match("%d+")
            local entry = { name = object.Name, path = object:GetFullName(), raw_id = raw, asset_id = asset or "none" }
            if payload.save_files ~= false and asset and not seen[asset] then
                seen[asset] = true
                local assetContext = { session = context.session, deadline = context.deadline, cleanup = {} }
                table.insert(context.cleanup, function() cleanup(assetContext) end)
                local ok, reason = pcall(function()
                    local objects = game:GetObjects("rbxassetid://" .. asset)
                    assert(objects and objects[1], "Animation asset did not return an object")
                    for _, loaded in ipairs(objects) do
                        local instance = loaded
                        table.insert(assetContext.cleanup, function() instance:Destroy() end)
                    end
                    local sequence = objects[1]
                    checkpoint(assetContext)
                    if sequence:IsA("KeyframeSequence") then entry.keyframes = keyframes(assetContext, sequence) end
                    local exportOk, exportError = pcall(function()
                        local save = saver()
                        local name = temporary(assetContext, ".rbxm")
                        save({ Object = sequence, FilePath = name, IsModel = true, Decompile = false, ShowStatus = false })
                        entry.rbxm_base64 = base64Encode(readSaved(assetContext, name))
                    end)
                    if not exportOk then entry.fetch_error = "Model export: " .. tostring(exportError) end
                end)
                cleanup(assetContext)
                if not ok then entry.fetch_error = tostring(reason) end
            end
            table.insert(found, entry)
        end
    end)
    return { animations = found }
end

local handlers = {}
function handlers.get_info(context)
    checkpoint(context)
    local player, services = Players.LocalPlayer, {}
    for _, service in ipairs(game:GetChildren()) do table.insert(services, { name = service.Name, class = service.ClassName }) end
    local executor = type(options.ExecutorName) == "string" and options.ExecutorName or "unspecified"
    return { place_id = game.PlaceId, game_id = game.GameId, job_id = game.JobId,
        player = player and { name = player.Name, user_id = player.UserId } or nil,
        services = services, bridge = { version = "2.0", platform = "PC", executor = executor } }
end
function handlers.get_tree(context, payload)
    return tree(context, resolve(payload.root), integer(payload.depth, 3, 0, 12, "depth"))
end
function handlers.search(context, payload)
    local query = text(payload.query, "", 512, "query"):lower()
    local class = text(payload.class_filter, "", 128, "class_filter")
    local limit = integer(payload.limit, 100, 1, 1000, "limit")
    local matches = {}
    visit(context, resolve(payload.root), function(object)
        if (class == "" or object:IsA(class)) and (query == "" or object.Name:lower():find(query, 1, true)) then
            table.insert(matches, { Name = object.Name, ClassName = object.ClassName, Path = object:GetFullName() })
            if #matches >= limit then return false end
        end
    end)
    return { count = #matches, results = matches }
end
function handlers.exec(context, payload)
    assert(type(loadstring) == "function", "Executor missing loadstring")
    local compiled, reason = loadstring(text(payload.code, "", MAX_REQUEST_BYTES, "code"), "McpPcExec")
    assert(compiled, tostring(reason))
    checkpoint(context)
    local result = compiled()
    checkpoint(context)
    return { output = tostring(result) }
end
function handlers.decompile_script(context, payload)
    assert(type(decompile) == "function", "Executor missing decompile")
    local object = resolve(payload.path)
    assert(object:IsA("LuaSourceContainer"), "Target is not a LocalScript/ModuleScript/Script")
    local source = decompile(object)
    checkpoint(context)
    assert(type(source) == "string", "decompile did not return source text")
    return { source = source }
end
handlers.dump_animations = animations
function handlers.save_place(context, payload)
    local name = filename(payload.prefix)
    local save = saver()
    local temporaryName = temporary(context, ".rbxlx")
    save({ FilePath = temporaryName, Decompile = payload.decompile ~= false,
        SaveTerrain = payload.terrain ~= false, NilInstances = payload.nil_instances ~= false,
        RemovePlayerCharacters = true, ShowStatus = false })
    local bytes = readSaved(context, temporaryName)
    local transferId, chunks = HttpService:GenerateGUID(false), 0
    for offset = 1, #bytes, CHUNK_SIZE do
        checkpoint(context)
        send(context.session, { type = "file_chunk", transfer_id = transferId, index = chunks,
            data = base64Encode(bytes:sub(offset, offset + CHUNK_SIZE - 1)) })
        chunks = chunks + 1
        setHud("SAVING", name .. " | " .. math.floor(math.min(offset + CHUNK_SIZE - 1, #bytes) * 100 / #bytes) .. "%")
        checkpoint(context, true)
    end
    return { transfer_id = transferId, total_chunks = chunks, filename = name, place_id = tostring(game.PlaceId) }
end

local function newSession(ws)
    local session = { ws = ws, alive = true, connections = {}, queue = {}, worker = nil, context = nil }
    function session.Close(remoteClosed)
        if not session.alive then return end
        trace("SOCKET_DETACH", remoteClosed and "remote" or "local")
        session.alive = false
        disconnectAll(session.connections)
        cancelThread(session.worker)
        if session.context then cleanup(session.context); session.context = nil end
        session.queue = {}
        -- OnClose already means the native socket has closed. Calling Close again is not portable.
        if not remoteClosed then
            trace("SOCKET_CLOSE_BEGIN")
            pcall(function() ws:Close() end)
            trace("SOCKET_CLOSE_END")
        end
        if state.session == session then state.session = nil end
    end
    state.session = session

    local function startWorker()
        if session.worker or not live(session) then return end
        session.worker = task.defer(function()
            while live(session) and #session.queue > 0 do
                local request = table.remove(session.queue, 1)
                local context = { session = session, deadline = request.deadline, cleanup = {} }
                session.context = context
                setHud("BUSY", request.action)
                trace("COMMAND_BEGIN", request.action)
                local ok, result = pcall(function()
                    checkpoint(context)
                    local handler = handlers[request.action]
                    assert(handler, "Unknown action: " .. request.action)
                    return handler(context, request.payload)
                end)
                cleanup(context)
                session.context = nil
                if live(session) then
                    if ok then
                        local sent, sendError = pcall(send, session, { id = request.id, type = "response", data = result })
                        if not sent then ok, result = false, sendError; failure(session, request.id, sendError) end
                    else failure(session, request.id, result) end
                    if not ok then state.lastError = tostring(result) end
                    setHud("CONNECTED", request.action .. (ok and " [ok]" or " [err]"), not ok)
                    trace(ok and "COMMAND_OK" or "COMMAND_ERROR", request.action)
                end
            end
            session.worker = nil
        end)
    end

    local function receive(message)
        if not live(session) or type(message) ~= "string" then return end
        if #message > MAX_REQUEST_BYTES then setHud("CONNECTED", "Request exceeds 1 MiB", true); return end
        local ok, request = pcall(function() return HttpService:JSONDecode(message) end)
        if not ok or type(request) ~= "table" then setHud("CONNECTED", "Invalid JSON request", true); return end
        if type(request.id) ~= "string" or #request.id == 0 or #request.id > 128 then return end
        if type(request.action) ~= "string" then failure(session, request.id, "action must be a string"); return end
        if request.payload ~= nil and type(request.payload) ~= "table" then
            failure(session, request.id, "payload must be an object"); return
        end
        if #session.queue >= MAX_QUEUE then failure(session, request.id, "Command queue is full"); return end
        state.count = state.count + 1
        table.insert(session.queue, { id = request.id, action = request.action, payload = request.payload or {},
            deadline = os.clock() + (DEADLINES[request.action] or 8) })
        startWorker()
    end
    local attached, reason = pcall(function()
        trace("EVENTS_BEGIN")
        table.insert(session.connections, ws.OnMessage:Connect(receive))
        table.insert(session.connections, ws.OnClose:Connect(function() session.Close(true) end))
    end)
    if not attached then session.Close(); error("Unsupported WebSocket event API: " .. tostring(reason)) end
    trace("EVENTS_READY")
    return session
end

state.manager = task.defer(function()
    while not state.stopped do
        if not state.connectionRequested then
            setHud("READY", "R: connect | Python server must be running")
            trace("WAITING_CONNECT")
            repeat task.wait(0.1) until state.stopped or state.connectionRequested
        end
        if state.stopped then return end
        state.connectionRequested = false
        local epoch = state.epoch
        setHud("CONNECTING", "Connecting to " .. WS_URL)
        state.connecting = true
        trace("CONNECT_BEGIN", WS_URL)
        local ok, result = pcall(function() return connector()(WS_URL) end)
        state.connecting = false
        if ok then trace("CONNECT_RETURN") else trace("CONNECT_ERROR", result) end
        if state.stopped or epoch ~= state.epoch then
            if ok and result then pcall(function() result:Close() end) end
        elseif ok and result then
            local attached, session = pcall(newSession, result)
            if attached then
                setHud("CONNECTED", "Ready | PC bridge v2")
                while live(session) do task.wait(0.25) end
                session.Close()
            else
                state.lastError = tostring(session)
            end
        else
            state.lastError = tostring(result)
        end
        if not state.stopped then
            setHud("OFFLINE", (state.lastError ~= "" and state.lastError or "Socket closed") .. " | R: connect", true)
            if options.AutoReconnect == true then
                task.wait(2)
                state.connectionRequested = true
            else
                -- Leave the failure visible; a new native connection attempt requires an explicit R.
                trace("WAITING_RETRY")
                repeat task.wait(0.1) until state.stopped or state.connectionRequested
            end
        end
    end
end)
