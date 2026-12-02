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
    decompile_script = 43, dump_animations = 58, save_place = 295,
    list_scripts = 25, read_scripts = 43, edit_script = 28, revert_script = 15, get_properties = 12,
    set_properties = 12, create_instance = 15, delete_instance = 12, clone_instance = 12, undo = 15,
    get_history = 8, get_output = 8 }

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

-- Instance references. "@ref:N" ids are stable for the life of this client and identify instances whose
-- dotted path is ambiguous (duplicate sibling names, dots in names) or that are parented to nil.
local refs = { byId = setmetatable({}, { __mode = "v" }), byObject = setmetatable({}, { __mode = "k" }), last = 0 }
local function refOf(object)
    local id = refs.byObject[object]
    if not id then
        refs.last = refs.last + 1
        id = "@ref:" .. refs.last
        refs.byObject[object] = id
        refs.byId[id] = object
    end
    return id
end

-- Unambiguous path form: game.Workspace["Name.With.Dots"].Part. Returns nil outside the DataModel.
local function pathOf(object)
    local parts, current = {}, object
    while current and current ~= game do
        local name = current.Name
        if name ~= "" and not name:find("[%.%[%]\"\\]") then
            table.insert(parts, 1, "." .. name)
        else
            table.insert(parts, 1, "[\"" .. (name:gsub("[\\\"]", "\\%0")) .. "\"]")
        end
        current = current.Parent
    end
    if current ~= game then return nil end
    return "game" .. table.concat(parts)
end

local function parsePath(path)
    local segments, index, length, expectName = {}, 1, #path, true
    while index <= length do
        local character = path:sub(index, index)
        if character == "[" then
            assert(path:sub(index + 1, index + 1) == "\"", "Invalid instance path: expected [\"...\"]")
            local cursor, buffer = index + 2, {}
            while true do
                local current = path:sub(cursor, cursor)
                assert(current ~= "", "Invalid instance path: unterminated [\"...\"]")
                if current == "\\" then
                    table.insert(buffer, path:sub(cursor + 1, cursor + 1))
                    cursor = cursor + 2
                elseif current == "\"" then
                    break
                else
                    table.insert(buffer, current)
                    cursor = cursor + 1
                end
            end
            assert(path:sub(cursor + 1, cursor + 1) == "]", "Invalid instance path: expected ] after quoted name")
            table.insert(segments, table.concat(buffer))
            index, expectName = cursor + 2, false
        elseif character == "." then
            assert(not expectName and index < length, "Invalid instance path")
            index, expectName = index + 1, true
        else
            assert(expectName, "Invalid instance path")
            local stop = path:find("[%.%[]", index) or (length + 1)
            table.insert(segments, path:sub(index, stop - 1))
            index, expectName = stop, false
        end
    end
    assert(not expectName or #segments == 0, "Invalid instance path")
    return segments
end

local function resolve(path)
    path = text(path, "game", 4096, "root/path")
    if path == "" or path == "game" then return game end
    local current, rest = game, path
    local id = path:match("^@ref:%d+")
    if id then
        current = refs.byId[id]
        assert(current, "Unknown or expired instance ref: " .. id)
        rest = path:sub(#id + 1)
        if rest:sub(1, 1) == "." then rest = rest:sub(2) end
        if rest == "" then return current end
    end
    for index, segment in ipairs(parsePath(rest)) do
        if not (index == 1 and not id and segment == "game") then
            local child = current:FindFirstChild(segment)
            assert(child, "Instance path not found: " .. path)
            current = child
        end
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
        local output = { Name = object.Name, ClassName = object.ClassName, Path = object:GetFullName(), Ref = refOf(object),
            Children = {} }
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

-- Studio-style inspection and editing ----------------------------------------------------------------
local MAX_HISTORY = 100
local MAX_SOURCE_BYTES = 900 * 1024
local LogService = nil
do
    local ok, service = pcall(function() return game:GetService("LogService") end)
    if ok then LogService = service end
end
local function service(name)
    local ok, value = pcall(function() return game:GetService(name) end)
    return ok and value or nil
end

local function describe(object)
    return { name = object.Name, class = object.ClassName, path = pathOf(object), ref = refOf(object),
        full_name = object:GetFullName() }
end

local encodeValue
local function encodeTable(value, depth, seen)
    if seen[value] then return "<cycle>" end
    seen[value] = true
    local count, isArray = 0, true
    for key in pairs(value) do
        count = count + 1
        if type(key) ~= "number" or key < 1 or key ~= math.floor(key) then isArray = false end
    end
    if isArray and count ~= #value then isArray = false end
    local output, written = {}, 0
    if isArray then
        for index = 1, math.min(#value, 200) do output[index] = encodeValue(value[index], depth + 1, seen) end
        if #value > 200 then output[201] = "<" .. (#value - 200) .. " more>" end
    else
        for key, item in pairs(value) do
            written = written + 1
            if written > 200 then output["<truncated>"] = count - 200; break end
            output[tostring(key)] = encodeValue(item, depth + 1, seen)
        end
    end
    seen[value] = nil
    return output
end

encodeValue = function(value, depth, seen)
    depth, seen = depth or 0, seen or {}
    local kind = typeof(value)
    if kind == "nil" then return nil end
    if kind == "boolean" or kind == "string" then return value end
    if kind == "number" then
        if value ~= value or value == math.huge or value == -math.huge then
            return { ["$type"] = "number", value = tostring(value) }
        end
        return value
    end
    if kind == "table" then
        if depth >= 4 then return "<table>" end
        return encodeTable(value, depth, seen)
    end
    local function typed(data) return { ["$type"] = kind, value = data } end
    local ok, result = pcall(function()
        if kind == "Instance" then
            return { ["$type"] = "Instance", value = pathOf(value) or value:GetFullName(), ref = refOf(value),
                class = value.ClassName }
        elseif kind == "Vector3" then return typed({ value.X, value.Y, value.Z })
        elseif kind == "Vector2" then return typed({ value.X, value.Y })
        elseif kind == "CFrame" then return typed({ value:GetComponents() })
        elseif kind == "Color3" then return typed({ value.R, value.G, value.B })
        elseif kind == "BrickColor" then return typed(value.Name)
        elseif kind == "UDim" then return typed({ value.Scale, value.Offset })
        elseif kind == "UDim2" then return typed({ value.X.Scale, value.X.Offset, value.Y.Scale, value.Y.Offset })
        elseif kind == "EnumItem" then return typed(tostring(value))
        elseif kind == "NumberRange" then return typed({ value.Min, value.Max })
        elseif kind == "Rect" then return typed({ value.Min.X, value.Min.Y, value.Max.X, value.Max.Y })
        elseif kind == "NumberSequence" then
            local points = {}
            for _, point in ipairs(value.Keypoints) do table.insert(points, { point.Time, point.Value, point.Envelope }) end
            return typed(points)
        elseif kind == "ColorSequence" then
            local points = {}
            for _, point in ipairs(value.Keypoints) do
                table.insert(points, { point.Time, point.Value.R, point.Value.G, point.Value.B })
            end
            return typed(points)
        elseif kind == "Font" then return typed({ value.Family, value.Weight.Name, value.Style.Name })
        end
        return typed(tostring(value))
    end)
    if ok then return result end
    return { ["$type"] = kind, value = tostring(value) }
end

local function decodeValue(value)
    if type(value) ~= "table" then return value end
    local kind, data = value["$type"], value.value
    assert(type(kind) == "string", "Structured values need a \"$type\" field")
    local function number(index)
        local item = data[index]
        assert(type(item) == "number", kind .. " value must be a list of numbers")
        return item
    end
    if kind == "nil" then return nil
    elseif kind == "number" then return assert(tonumber(data), "Invalid number")
    elseif kind == "Instance" then
        if data == nil then return nil end
        return resolve(data)
    end
    if kind == "Color3" and type(data) == "string" then return Color3.fromHex(data) end
    if kind == "BrickColor" then return BrickColor.new(data) end
    if kind == "EnumItem" then
        assert(type(data) == "string", "EnumItem value must be a string like Enum.Material.Plastic")
        local enumName, itemName = data:match("^Enum%.([%w_]+)%.([%w_]+)$")
        assert(enumName, "EnumItem value must look like Enum.Material.Plastic")
        return Enum[enumName][itemName]
    end
    assert(type(data) == "table", kind .. " value must be a list")
    if kind == "Vector3" then return Vector3.new(number(1), number(2), number(3))
    elseif kind == "Vector2" then return Vector2.new(number(1), number(2))
    elseif kind == "CFrame" then
        if #data == 3 then return CFrame.new(number(1), number(2), number(3)) end
        assert(#data == 12, "CFrame value needs 3 or 12 numbers")
        return CFrame.new(table.unpack(data))
    elseif kind == "Color3" then
        if value.rgb == true then return Color3.fromRGB(number(1), number(2), number(3)) end
        return Color3.new(number(1), number(2), number(3))
    elseif kind == "UDim" then return UDim.new(number(1), number(2))
    elseif kind == "UDim2" then return UDim2.new(number(1), number(2), number(3), number(4))
    elseif kind == "NumberRange" then return NumberRange.new(number(1), data[2] or data[1])
    elseif kind == "Rect" then return Rect.new(number(1), number(2), number(3), number(4))
    elseif kind == "NumberSequence" then
        local points = {}
        for _, point in ipairs(data) do table.insert(points, NumberSequenceKeypoint.new(point[1], point[2], point[3] or 0)) end
        return NumberSequence.new(points)
    elseif kind == "ColorSequence" then
        local points = {}
        for _, point in ipairs(data) do
            table.insert(points, ColorSequenceKeypoint.new(point[1], Color3.new(point[2], point[3], point[4])))
        end
        return ColorSequence.new(points)
    elseif kind == "Font" then
        return Font.new(data[1], Enum.FontWeight[data[2] or "Regular"], Enum.FontStyle[data[3] or "Normal"])
    end
    error("Unsupported $type: " .. kind)
end

local COMMON_PROPERTIES = {
    "Name", "ClassName", "Parent", "Archivable",
    "Enabled", "Disabled", "RunContext", "LinkedSource",
    "Anchored", "CanCollide", "CanTouch", "CanQuery", "CastShadow", "Massless", "Locked", "Size", "Position",
    "Orientation", "CFrame", "PivotOffset", "Color", "BrickColor", "Material", "MaterialVariant", "Transparency",
    "Reflectance", "Shape", "CollisionGroup", "AssemblyLinearVelocity", "AssemblyAngularVelocity",
    "MeshId", "TextureID", "TextureId", "Texture", "PrimaryPart", "WorldPivot",
    "Visible", "Active", "AnchorPoint", "AutomaticSize", "BackgroundColor3", "BackgroundTransparency",
    "BorderColor3", "BorderSizePixel", "ClipsDescendants", "LayoutOrder", "Rotation", "ZIndex", "Text",
    "TextColor3", "TextSize", "TextScaled", "TextWrapped", "TextTransparency", "TextXAlignment", "TextYAlignment",
    "Font", "FontFace", "RichText", "PlaceholderText", "Image", "ImageColor3", "ImageTransparency", "ScaleType",
    "DisplayOrder", "ResetOnSpawn", "IgnoreGuiInset", "ZIndexBehavior", "Adornee", "AlwaysOnTop", "MaxDistance",
    "StudsOffset", "Value", "Health", "MaxHealth", "WalkSpeed", "JumpPower", "JumpHeight", "UseJumpPower",
    "HipHeight", "DisplayName", "RigType", "SoundId", "Volume", "PlaybackSpeed", "Looped", "Playing",
    "TimePosition", "Brightness", "Range", "Angle", "Face", "Shadows", "AnimationId", "CameraType",
    "CameraSubject", "FieldOfView", "Focus", "Attachment0", "Attachment1", "Part0", "Part1", "C0", "C1",
    "WorldPosition", "ActionText", "ObjectText", "HoldDuration", "MaxActivationDistance", "KeyboardKeyCode",
    "RequiresLineOfSight", "Rate", "Lifetime", "Speed", "SpreadAngle", "Ambient", "ClockTime", "FogColor",
    "FogEnd", "FogStart", "OutdoorAmbient", "GlobalShadows", "UserId", "Team", "TeamColor", "Neutral",
    "RequiresHandle", "CanBeDropped", "ToolTip", "StudsPerTileU", "StudsPerTileV",
}
local INSTANCE_PROPERTIES = { Parent = true, PrimaryPart = true, Adornee = true, CameraSubject = true,
    Attachment0 = true, Attachment1 = true, Part0 = true, Part1 = true, Team = true, Value = true }

local function readProperty(object, name)
    local ok, value = pcall(function() return object[name] end)
    if not ok and type(gethiddenproperty) == "function" then ok, value = pcall(gethiddenproperty, object, name) end
    if not ok then return false end
    local kind = typeof(value)
    if kind == "function" or kind == "RBXScriptSignal" then return false end
    -- Indexing a missing property returns a child of the same name; do not report that child as a property.
    if kind == "Instance" and not INSTANCE_PROPERTIES[name] and value.Parent == object and value.Name == name then
        return false
    end
    return true, value
end

local function attributesOf(object)
    local ok, attributes = pcall(function() return object:GetAttributes() end)
    if not ok or type(attributes) ~= "table" then return {} end
    local output = {}
    for key, value in pairs(attributes) do output[key] = encodeValue(value) end
    return output
end

local function tagsOf(object)
    local collection = service("CollectionService")
    if not collection then return {} end
    local ok, tags = pcall(function() return collection:GetTags(object) end)
    return ok and tags or {}
end

local function writeProperty(object, name, value)
    if type(sethiddenproperty) == "function" then
        local ok = pcall(function() object[name] = value end)
        if not ok then sethiddenproperty(object, name, value) end
    else
        object[name] = value
    end
end

-- Undo history ------------------------------------------------------------------------------------
local history = {}
local function remember(entry)
    entry.at = os.clock()
    table.insert(history, entry)
    if #history > MAX_HISTORY then table.remove(history, 1) end
end

-- Live script overrides -----------------------------------------------------------------------------
-- records[object] = { source, mode, applied, thread, original_enabled, disabled_original, module, snapshot, error }
local records = setmetatable({}, { __mode = "k" })
state.ScriptRecords = records

local function compileFor(object, source)
    assert(type(loadstring) == "function", "Executor missing loadstring")
    assert(type(source) == "string" and #source <= MAX_SOURCE_BYTES, "source must be a string under 900 KiB")
    -- Same line numbers as the original: the binding is placed on line 1 before the user code.
    local compiled, reason = loadstring("local script = ...; " .. source, "=" .. (pathOf(object) or object.Name))
    if not compiled then error("Compile error: " .. tostring(reason), 0) end
    return compiled
end

local function isEnabled(object)
    local ok, value = pcall(function() return object.Enabled end)
    if ok and type(value) == "boolean" then return value end
    ok, value = pcall(function() return object.Disabled end)
    if ok and type(value) == "boolean" then return not value end
    return nil
end

local function setEnabled(object, enabled)
    if not pcall(function() object.Enabled = enabled end) then
        pcall(function() object.Disabled = not enabled end)
    end
end

local function runsOnClient(object)
    if object:IsA("ModuleScript") then return false end
    if object.ClassName == "LocalScript" then
        local player = Players.LocalPlayer
        local holders = { service("ReplicatedFirst") or false }
        if player then
            for _, name in ipairs({ "PlayerScripts", "PlayerGui", "Backpack" }) do
                holders[#holders + 1] = player:FindFirstChild(name) or false
            end
            local ok, character = pcall(function() return player.Character end)
            holders[#holders + 1] = ok and character or false
        end
        for _, holder in ipairs(holders) do
            if holder and object:IsDescendantOf(holder) then return true end
        end
        return false
    end
    local ok, runContext = pcall(function() return object.RunContext end)
    return ok and runContext ~= nil and tostring(runContext) == "Enum.RunContext.Client"
end

local function stopReplacement(record)
    if record.thread then
        cancelThread(record.thread)
        record.thread = nil
    end
end

local function restoreModule(record)
    if record.module and record.snapshot then
        for key in pairs(record.module) do
            if record.snapshot[key] == nil then record.module[key] = nil end
        end
        for key, value in pairs(record.snapshot) do record.module[key] = value end
    end
    record.module, record.snapshot = nil, nil
end

local function revertScript(object)
    local record = records[object]
    if not record then return false end
    stopReplacement(record)
    restoreModule(record)
    if record.disabled_original and record.original_enabled ~= nil then setEnabled(object, record.original_enabled) end
    if record.original_source ~= nil then pcall(function() object.Source = record.original_source end) end
    records[object] = nil
    return true
end

local function applyScript(object, source, mode, prune)
    assert(object:IsA("LuaSourceContainer"), "Target is not a LocalScript/ModuleScript/Script")
    mode = mode or "auto"
    assert(mode == "auto" or mode == "store" or mode == "rerun" or mode == "hot_reload",
        "mode must be auto, store, rerun or hot_reload")
    local compiled = compileFor(object, source)
    local record = records[object]
    if not record then
        local hadSource, original = pcall(function() return object.Source end)
        record = { original_enabled = isEnabled(object), original_source = hadSource and original or nil, new = true }
        records[object] = record
    end
    local requested = mode
    local ok, result = pcall(function()
        local isModule = object:IsA("ModuleScript")
        if mode == "auto" then
            if isModule then mode = "hot_reload"
            elseif runsOnClient(object) then mode = "rerun"
            else mode = "store" end
        end
        local result = { applied = mode, class = object.ClassName }
        if mode == "store" then
            stopReplacement(record)
            result.note = isModule and "Stored only; required copies keep the previous module value"
                or "Stored only; this script does not run on this client"
        elseif mode == "rerun" then
            assert(not isModule, "rerun is for LocalScript/Script; use hot_reload for ModuleScript")
            stopReplacement(record)
            if record.original_enabled ~= false then
                setEnabled(object, false)
                record.disabled_original = true
            end
            local failed
            record.thread = task.spawn(function()
                local ok, reason = xpcall(compiled, debug.traceback, object)
                if not ok then
                    failed = tostring(reason)
                    record.error = failed
                    pcall(warn, "[MCP edit] " .. (pathOf(object) or object.Name) .. ": " .. failed)
                end
            end)
            result.running = record.thread ~= nil and coroutine.status(record.thread) ~= "dead"
            result.error = failed
            result.note = "Original disabled; edited source runs from the executor with script bound to the original. "
                .. "Connections made by a previous edited run are not disconnected automatically."
        else
            assert(isModule, "hot_reload is only for ModuleScript")
            local done, ok, value = false, false, nil
            local thread = task.spawn(function()
                ok, value = xpcall(compiled, debug.traceback, object)
                done = true
            end)
            if not done then
                cancelThread(thread)
                error("Module yielded while evaluating; use mode=\"store\"", 0)
            end
            if not ok then error("Module runtime error: " .. tostring(value), 0) end
            local requiredOk, current = pcall(require, object)
            if requiredOk and type(current) == "table" and type(value) == "table" then
                if type(table.isfrozen) == "function" and table.isfrozen(current) then
                    error("Required module table is frozen; cannot hot reload", 0)
                end
                if not record.snapshot then
                    record.module, record.snapshot = current, {}
                    for key, item in pairs(current) do record.snapshot[key] = item end
                end
                local updated = 0
                for key, item in pairs(value) do current[key] = item; updated = updated + 1 end
                if prune then
                    for key in pairs(current) do if value[key] == nil then current[key] = nil end end
                end
                result.updated_keys = updated
                result.note = "Patched the required module table in place; locals already copied from it keep old values"
            else
                result.applied = "store"
                result.note = requiredOk and "Module value is not a table on both sides; stored only"
                    or ("require failed (" .. tostring(current) .. "); stored only")
            end
        end
        return result
    end)
    if not ok then
        -- A failed edit leaves the previous state (original or earlier edit) in effect.
        if record.new then records[object] = nil end
        error(result, 0)
    end
    record.new = nil
    record.source, record.mode, record.applied, record.error = source, requested, result.applied, result.error
    pcall(function() object.Source = source end)
    return result
end

local function readSource(object)
    local record = records[object]
    if record and record.source then return record.source, "edited" end
    local ok, value = pcall(function() return object.Source end)
    if ok and type(value) == "string" and value ~= "" then return value, "source" end
    assert(type(decompile) == "function", "Executor missing decompile")
    local source = decompile(object)
    assert(type(source) == "string", "decompile did not return source text")
    return source, "decompile"
end

local function scriptInfo(object, running)
    local info = describe(object)
    info.enabled = isEnabled(object)
    local ok, runContext = pcall(function() return object.RunContext end)
    if ok and runContext ~= nil then info.run_context = tostring(runContext) end
    local record = records[object]
    if record then
        info.edited, info.edit_mode = true, record.applied
        if record.error then info.edit_error = string.sub(record.error, 1, 500) end
    end
    if running then info.running = running[object] == true end
    return info
end

local function undoEntry(entry)
    if entry.kind == "properties" then
        for index = #entry.changes, 1, -1 do
            local change = entry.changes[index]
            if change.attribute then
                entry.object:SetAttribute(change.name, change.old)
            else
                writeProperty(entry.object, change.name, change.old)
            end
        end
    elseif entry.kind == "create" then
        entry.object.Parent = nil
    elseif entry.kind == "delete" then
        entry.object.Parent = entry.parent
    elseif entry.kind == "script" or entry.kind == "script_revert" then
        if entry.previous_source then
            applyScript(entry.object, entry.previous_source, entry.previous_mode or "auto")
        else
            revertScript(entry.object)
        end
    end
end

local handlers = {}
local function capabilities()
    local names = {}
    for name in pairs(handlers) do table.insert(names, name) end
    table.sort(names)
    return names
end
function handlers.get_info(context)
    checkpoint(context)
    local player, services = Players.LocalPlayer, {}
    for _, service in ipairs(game:GetChildren()) do table.insert(services, { name = service.Name, class = service.ClassName }) end
    local executor = type(options.ExecutorName) == "string" and options.ExecutorName or "unspecified"
    return { place_id = game.PlaceId, game_id = game.GameId, job_id = game.JobId,
        player = player and { name = player.Name, user_id = player.UserId } or nil,
        services = services, bridge = { version = "2.1", platform = "PC", executor = executor, capabilities = capabilities() } }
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
            table.insert(matches, { Name = object.Name, ClassName = object.ClassName, Path = object:GetFullName(),
                Ref = refOf(object) })
            if #matches >= limit then return false end
        end
    end)
    return { count = #matches, results = matches }
end
function handlers.exec(context, payload)
    assert(type(loadstring) == "function", "Executor missing loadstring")
    local compiled, reason = loadstring(text(payload.code, "", MAX_REQUEST_BYTES, "code"), "McpPcExec")
    assert(compiled, tostring(reason))
    -- Like Studio's command bar: print/warn output of this chunk is returned together with its results.
    local prints = {}
    if type(setfenv) == "function" and type(getfenv) == "function" then
        local base = getfenv(compiled)
        local function capture(kind, original)
            return function(...)
                local parts = {}
                for index = 1, select("#", ...) do parts[index] = tostring((select(index, ...))) end
                if #prints < 500 then table.insert(prints, { type = kind, message = table.concat(parts, " ") }) end
                if type(original) == "function" then return original(...) end
            end
        end
        local env = setmetatable({ print = capture("print", base.print), warn = capture("warn", base.warn) },
            { __index = base, __newindex = base })
        pcall(setfenv, compiled, env)
    end
    checkpoint(context)
    local packed = table.pack(xpcall(compiled, debug.traceback))
    checkpoint(context)
    if not packed[1] then
        local lines = {}
        for _, entry in ipairs(prints) do table.insert(lines, entry.message) end
        error("Runtime error: " .. tostring(packed[2])
            .. (#lines > 0 and ("\nOutput before the error:\n" .. table.concat(lines, "\n")) or ""), 0)
    end
    local results = {}
    for index = 2, packed.n do
        local encoded = encodeValue(packed[index])
        if encoded == nil then encoded = { ["$type"] = "nil" } end
        results[index - 1] = encoded
    end
    return { output = tostring(packed[2]), results = results, prints = prints }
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

function handlers.list_scripts(context, payload)
    local root = resolve(payload.root)
    local limit = integer(payload.limit, 2000, 1, 20000, "limit")
    local class = text(payload.class_filter, "", 128, "class_filter")
    local query = text(payload.query, "", 512, "query"):lower()
    local running
    if type(getrunningscripts) == "function" then
        local ok, list = pcall(getrunningscripts)
        if ok and type(list) == "table" then
            running = {}
            for _, object in ipairs(list) do running[object] = true end
        end
    end
    local found, seen, truncated = {}, {}, false
    local function consider(object)
        if seen[object] or not object:IsA("LuaSourceContainer") then return true end
        seen[object] = true
        if (class == "" or object:IsA(class)) and (query == "" or object:GetFullName():lower():find(query, 1, true)) then
            if #found >= limit then truncated = true; return false end
            table.insert(found, scriptInfo(object, running))
        end
        return true
    end
    consider(root)
    visit(context, root, consider)
    if payload.include_nil == true and not truncated then
        local roots = {}
        if type(getnilinstances) == "function" then
            local ok, list = pcall(getnilinstances)
            if ok and type(list) == "table" then for _, object in ipairs(list) do table.insert(roots, object) end end
        end
        for _, getter in ipairs({ getloadedmodules, getrunningscripts }) do
            if type(getter) == "function" then
                local ok, list = pcall(getter)
                if ok and type(list) == "table" then
                    for _, object in ipairs(list) do
                        if typeof(object) == "Instance" and not object:IsDescendantOf(game) then table.insert(roots, object) end
                    end
                end
            end
        end
        for _, object in ipairs(roots) do
            checkpoint(context)
            if not object:IsDescendantOf(game) then
                if consider(object) == false then break end
                local stop = false
                visit(context, object, function(child)
                    if consider(child) == false then stop = true; return false end
                end)
                if stop then break end
            end
        end
    end
    return { count = #found, truncated = truncated, scripts = found }
end

function handlers.read_scripts(context, payload)
    local paths = payload.paths
    assert(type(paths) == "table" and #paths >= 1 and #paths <= 25, "paths must be a list of 1 to 25 paths")
    local results = {}
    for index, path in ipairs(paths) do
        if os.clock() + 3 > context.deadline then
            results[index] = { path = path, skipped = "deadline" }
        else
            local ok, entry = pcall(function()
                local object = resolve(path)
                assert(object:IsA("LuaSourceContainer"), "Target is not a LocalScript/ModuleScript/Script")
                local source, origin = readSource(object)
                local info = scriptInfo(object)
                info.requested = path
                info.source, info.origin = source, origin
                return info
            end)
            results[index] = ok and entry or { path = path, error = tostring(entry) }
            checkpoint(context, true)
        end
    end
    return { scripts = results }
end

function handlers.edit_script(context, payload)
    local object = resolve(payload.path)
    assert(object:IsA("LuaSourceContainer"), "Target is not a LocalScript/ModuleScript/Script")
    local source = text(payload.source, nil, MAX_SOURCE_BYTES, "source")
    assert(source, "source is required")
    local previous = records[object]
    local previousSource, previousMode = previous and previous.source, previous and previous.mode
    local result = applyScript(object, source, payload.mode, payload.prune == true)
    remember({ kind = "script", object = object, previous_source = previousSource, previous_mode = previousMode,
        summary = "edit_script " .. (pathOf(object) or object:GetFullName()) })
    checkpoint(context)
    for key, value in pairs(describe(object)) do result[key] = value end
    return result
end

function handlers.revert_script(context, payload)
    local object = resolve(payload.path)
    local previous = records[object]
    local reverted = revertScript(object)
    if reverted then
        remember({ kind = "script_revert", object = object, previous_source = previous.source,
            previous_mode = previous.mode, summary = "revert_script " .. (pathOf(object) or object:GetFullName()) })
    end
    checkpoint(context)
    local result = describe(object)
    result.reverted = reverted
    return result
end

function handlers.get_properties(context, payload)
    local object = resolve(payload.path)
    local names = payload.names
    if names ~= nil then
        assert(type(names) == "table" and #names <= 500, "names must be a list of at most 500 property names")
    else
        names = COMMON_PROPERTIES
        if type(getproperties) == "function" then
            local ok, list = pcall(getproperties, object)
            if ok and type(list) == "table" then
                local merged, seen = {}, {}
                for _, name in ipairs(COMMON_PROPERTIES) do merged[#merged + 1] = name; seen[name] = true end
                for key, value in pairs(list) do
                    local name = type(key) == "string" and key or value
                    if type(name) == "string" and not seen[name] then merged[#merged + 1] = name; seen[name] = true end
                end
                names = merged
            end
        end
    end
    local properties, missing = {}, {}
    for _, name in ipairs(names) do
        assert(type(name) == "string" and #name <= 200, "property names must be strings")
        local ok, value = readProperty(object, name)
        if ok then
            local encoded = encodeValue(value)
            if encoded == nil then encoded = { ["$type"] = "nil" } end
            properties[name] = encoded
        elseif payload.names ~= nil then
            table.insert(missing, name)
        end
    end
    checkpoint(context)
    local result = describe(object)
    result.properties, result.attributes, result.tags = properties, attributesOf(object), tagsOf(object)
    result.child_count = #object:GetChildren()
    if #missing > 0 then result.missing = missing end
    if object:IsA("LuaSourceContainer") then result.script = scriptInfo(object) end
    return result
end

local function applyChanges(object, payload, entry)
    local errors, applied = {}, 0
    local properties = payload.properties
    if properties ~= nil then
        assert(type(properties) == "table", "properties must be an object")
        local ordered = {}
        for name in pairs(properties) do
            assert(type(name) == "string", "property names must be strings")
            if name ~= "Parent" then table.insert(ordered, name) end
        end
        table.sort(ordered)
        -- Parent is applied last, like Studio's insert: the object is fully configured before it appears.
        if properties.Parent ~= nil then table.insert(ordered, "Parent") end
        for _, name in ipairs(ordered) do
            local ok, reason = pcall(function()
                local value = decodeValue(properties[name])
                local hadOld, old = readProperty(object, name)
                writeProperty(object, name, value)
                table.insert(entry.changes, { name = name, old = hadOld and old or nil })
            end)
            if ok then applied = applied + 1 else errors[name] = tostring(reason) end
        end
    end
    local attributes = payload.attributes
    if attributes ~= nil then
        assert(type(attributes) == "table", "attributes must be an object")
        for name, raw in pairs(attributes) do
            local ok, reason = pcall(function()
                local value = decodeValue(raw)
                local old = object:GetAttribute(name)
                object:SetAttribute(name, value)
                table.insert(entry.changes, { name = name, old = old, attribute = true })
            end)
            if ok then applied = applied + 1 else errors["attribute:" .. tostring(name)] = tostring(reason) end
        end
    end
    local collection = service("CollectionService")
    for _, field in ipairs({ "add_tags", "remove_tags" }) do
        local tags = payload[field]
        if tags ~= nil then
            assert(type(tags) == "table", field .. " must be a list")
            for _, tag in ipairs(tags) do
                local ok, reason = pcall(function()
                    assert(collection, "CollectionService unavailable")
                    if field == "add_tags" then collection:AddTag(object, tag) else collection:RemoveTag(object, tag) end
                end)
                if ok then applied = applied + 1 else errors["tag:" .. tostring(tag)] = tostring(reason) end
            end
        end
    end
    return applied, errors
end

function handlers.set_properties(context, payload)
    local object = resolve(payload.path)
    local entry = { kind = "properties", object = object, changes = {},
        summary = "set_properties " .. (pathOf(object) or object:GetFullName()) }
    local applied, errors = applyChanges(object, payload, entry)
    if #entry.changes > 0 then remember(entry) end
    checkpoint(context)
    local result = describe(object)
    result.applied, result.errors = applied, next(errors) and errors or nil
    return result
end

function handlers.create_instance(context, payload)
    local class = text(payload.class_name, nil, 128, "class_name")
    assert(class and class ~= "", "class_name is required")
    local parent = resolve(payload.parent)
    local object = Instance.new(class)
    if payload.name ~= nil then object.Name = text(payload.name, nil, 200, "name") end
    local entry = { kind = "properties", object = object, changes = {} }
    local properties = payload.properties
    if type(properties) == "table" then properties.Parent = nil end
    local applied, errors = applyChanges(object, payload, entry)
    local scriptResult
    if payload.source ~= nil then
        assert(object:IsA("LuaSourceContainer"), "source is only valid for script classes")
        object.Parent = parent
        scriptResult = applyScript(object, text(payload.source, nil, MAX_SOURCE_BYTES, "source"), payload.mode or "auto")
    else
        object.Parent = parent
    end
    remember({ kind = "create", object = object, summary = "create_instance " .. class .. " in " .. (pathOf(parent) or parent:GetFullName()) })
    checkpoint(context)
    local result = describe(object)
    result.applied, result.errors, result.script = applied, next(errors) and errors or nil, scriptResult
    return result
end

function handlers.delete_instance(context, payload)
    local object = resolve(payload.path)
    assert(object ~= game and object.Parent ~= game, "Refusing to delete the DataModel or a service")
    local result = describe(object)
    if payload.destroy == true then
        revertScript(object)
        object:Destroy()
        result.destroyed = true
    else
        local parent = object.Parent
        object.Parent = nil
        remember({ kind = "delete", object = object, parent = parent, summary = "delete_instance " .. tostring(result.path) })
        result.removed, result.undoable = true, true
    end
    checkpoint(context)
    return result
end

function handlers.clone_instance(context, payload)
    local object = resolve(payload.path)
    local parent = payload.parent ~= nil and resolve(payload.parent) or object.Parent
    local copy = object:Clone()
    assert(copy, "Instance is not Archivable; set Archivable=true to clone it")
    if payload.name ~= nil then copy.Name = text(payload.name, nil, 200, "name") end
    copy.Parent = parent
    remember({ kind = "create", object = copy, summary = "clone_instance " .. (pathOf(object) or object:GetFullName()) })
    checkpoint(context)
    return describe(copy)
end

function handlers.undo(context, payload)
    local steps = integer(payload.steps, 1, 1, MAX_HISTORY, "steps")
    local undone = {}
    for _ = 1, steps do
        local entry = table.remove(history)
        if not entry then break end
        local ok, reason = pcall(undoEntry, entry)
        table.insert(undone, { summary = entry.summary or entry.kind, ok = ok, error = not ok and tostring(reason) or nil })
        checkpoint(context)
    end
    return { undone = undone, remaining = #history }
end

function handlers.get_history(context)
    checkpoint(context)
    local entries = {}
    for index = #history, 1, -1 do
        local entry = history[index]
        table.insert(entries, { summary = entry.summary or entry.kind, kind = entry.kind,
            seconds_ago = math.floor((os.clock() - entry.at) * 10) / 10 })
    end
    local edited = {}
    for object, record in pairs(records) do
        local info = describe(object)
        info.mode = record.applied
        info.error = record.error
        table.insert(edited, info)
    end
    return { history = entries, edited_scripts = edited }
end

function handlers.get_output(context, payload)
    assert(LogService, "LogService unavailable")
    local limit = integer(payload.limit, 200, 1, 5000, "limit")
    local contains = text(payload.contains, "", 512, "contains"):lower()
    local kinds = {}
    if type(payload.types) == "table" then
        for _, kind in ipairs(payload.types) do kinds["Enum.MessageType." .. tostring(kind)] = true; kinds[tostring(kind)] = true end
    end
    local logs = LogService:GetLogHistory()
    local output = {}
    for index = #logs, 1, -1 do
        local entry = logs[index]
        local message, kind = tostring(entry.message), tostring(entry.messageType)
        if (contains == "" or message:lower():find(contains, 1, true)) and (next(kinds) == nil or kinds[kind]) then
            table.insert(output, 1, { message = string.sub(message, 1, 4000), type = kind:gsub("^Enum%.MessageType%.", ""),
                timestamp = entry.timestamp })
            if #output >= limit then break end
        end
    end
    checkpoint(context)
    return { count = #output, total = #logs, entries = output }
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
