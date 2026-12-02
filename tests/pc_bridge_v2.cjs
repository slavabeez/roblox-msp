// Built by Olivia — https://discord.gg/ojailbreaks
/* Offline behavioral checks. No Roblox process, network socket, or executor is used. */
const fs = require('node:fs');
const path = require('node:path');
const assert = require('node:assert/strict');
const dependencyRoot = path.resolve(__dirname, '../.codex/pc-v2-validation/node_modules');
const { lua, lauxlib, lualib, to_luastring, to_jsstring } = require(path.join(dependencyRoot, 'fengari'));
const luaparse = require(path.join(dependencyRoot, 'luaparse'));

const sourcePath = path.resolve(__dirname, '../bridge_client_pc_v2.luau');
const source = fs.readFileSync(sourcePath, 'utf8');
luaparse.parse(source, { luaVersion: '5.3' });

function toJS(L, index, seen = new Set()) {
  index = lua.lua_absindex(L, index);
  const kind = lua.lua_type(L, index);
  if (kind === lua.LUA_TNIL) return null;
  if (kind === lua.LUA_TBOOLEAN) return !!lua.lua_toboolean(L, index);
  if (kind === lua.LUA_TNUMBER) return lua.lua_tonumber(L, index);
  if (kind === lua.LUA_TSTRING) return to_jsstring(lua.lua_tolstring(L, index));
  if (kind !== lua.LUA_TTABLE) throw new Error(`JSON cannot encode Lua type ${kind}`);
  const identity = lua.lua_topointer(L, index);
  if (seen.has(identity)) throw new Error('cyclic JSON table');
  seen.add(identity);
  const entries = [];
  lua.lua_pushnil(L);
  while (lua.lua_next(L, index)) {
    entries.push([toJS(L, -2, seen), toJS(L, -1, seen)]);
    lua.lua_pop(L, 1);
  }
  seen.delete(identity);
  const array = entries.length > 0 && entries.every(([key]) => Number.isInteger(key) && key > 0)
    && entries.length === Math.max(...entries.map(([key]) => key));
  if (array) {
    const out = new Array(entries.length);
    for (const [key, value] of entries) out[key - 1] = value;
    return out;
  }
  return Object.fromEntries(entries);
}

function toLua(L, value) {
  if (value === null || value === undefined) return lua.lua_pushnil(L);
  if (typeof value === 'boolean') return lua.lua_pushboolean(L, value);
  if (typeof value === 'number') return lua.lua_pushnumber(L, value);
  if (typeof value === 'string') return lua.lua_pushstring(L, to_luastring(value));
  lua.lua_newtable(L);
  if (Array.isArray(value)) {
    value.forEach((item, index) => { toLua(L, item); lua.lua_rawseti(L, -2, index + 1); });
  } else {
    for (const [key, item] of Object.entries(value)) {
      toLua(L, item);
      lua.lua_setfield(L, -2, to_luastring(key));
    }
  }
}

const mocks = String.raw`
MOCK_TIME = 0
MOCK_SOCKETS = {}
MOCK_CONNECTIONS = {}
MOCK_WARNINGS = {}
MOCK_FS = {}
MOCK_ASSETS = {}
MOCK_ENV = {}
MOCK_GUID = 0
MOCK_JOBS = {}
MOCK_CANCELLED = {}
MOCK_FAIL_CONNECT = 0
MOCK_NATIVE_CALLS = {gethui = 0, protect_gui = 0, coregui = 0, identifyexecutor = 0, connect = 0, http = 0}
MOCK_PLACE_CONTENT = "<roblox>pc-v2" .. string.char(0, 255, 1) .. "</roblox>"

local function resumeJob(job)
    if MOCK_CANCELLED[job.thread] or coroutine.status(job.thread) == "dead" then return end
    local result = {coroutine.resume(job.thread, table.unpack(job.args or {}))}
    if not result[1] then error(result[2], 0) end
    if coroutine.status(job.thread) ~= "dead" and not MOCK_CANCELLED[job.thread] then
        table.insert(MOCK_JOBS, {thread = job.thread, at = MOCK_TIME + math.max(tonumber(result[2]) or 0.001, 0.001)})
    end
end
task = {}
function task.spawn(fn, ...)
    local thread = type(fn) == "thread" and fn or coroutine.create(fn)
    resumeJob({thread = thread, args = {...}})
    return thread
end
function task.defer(fn, ...)
    local thread = type(fn) == "thread" and fn or coroutine.create(fn)
    table.insert(MOCK_JOBS, {thread = thread, at = MOCK_TIME, args = {...}})
    return thread
end
function task.delay(delay, fn, ...)
    local thread = coroutine.create(fn)
    table.insert(MOCK_JOBS, {thread = thread, at = MOCK_TIME + delay, args = {...}})
    return thread
end
function task.wait(delay) return coroutine.yield(delay or 1 / 60) end
function task.cancel(thread) MOCK_CANCELLED[thread] = true end
function advance(seconds)
    local stop = MOCK_TIME + (seconds or 0)
    local runs = 0
    while true do
        local nextIndex, nextAt
        for index, job in ipairs(MOCK_JOBS) do
            if job.at <= stop and (not nextAt or job.at < nextAt) then
                nextIndex, nextAt = index, job.at
            end
        end
        if not nextIndex then break end
        local job = table.remove(MOCK_JOBS, nextIndex)
        MOCK_TIME = job.at
        resumeJob(job)
        runs = runs + 1
        assert(runs < 100000, "mock scheduler failed to yield")
    end
    MOCK_TIME = stop
end
os.clock = function() return MOCK_TIME end
tick = function() return MOCK_TIME end
time = tick
wait = task.wait

function signal()
    local out = {listeners = {}}
    function out:Connect(fn)
        local connection = {Connected = true, callback = fn}
        function connection:Disconnect() self.Connected = false end
        table.insert(self.listeners, connection)
        table.insert(MOCK_CONNECTIONS, connection)
        return connection
    end
    function out:Fire(...)
        local copy = {}
        for index, connection in ipairs(self.listeners) do copy[index] = connection end
        for _, connection in ipairs(copy) do
            if connection.Connected then connection.callback(...) end
        end
    end
    return out
end

local instanceMethods = {}
function instanceMethods:GetChildren()
    local out = {}
    for _, child in ipairs(self._children) do if not child._destroyed then table.insert(out, child) end end
    return out
end
function instanceMethods:GetDescendants()
    local out = {}
    local function add(parent)
        for _, child in ipairs(parent:GetChildren()) do table.insert(out, child); add(child) end
    end
    add(self)
    return out
end
function instanceMethods:FindFirstChild(name)
    for _, child in ipairs(self:GetChildren()) do if child.Name == name then return child end end
end
function instanceMethods:WaitForChild(name) return assert(self:FindFirstChild(name), "missing mock child " .. name) end
function instanceMethods:IsA(class)
    return self.ClassName == class or class == "Instance"
        or (class == "LuaSourceContainer" and (self.ClassName == "ModuleScript" or self.ClassName == "LocalScript" or self.ClassName == "Script"))
end
function instanceMethods:GetFullName()
    if self._parent and self._parent.Name ~= "game" then return self._parent:GetFullName() .. "." .. self.Name end
    return self.Name
end
function instanceMethods:Destroy()
    self._destroyed = true
    for _, child in ipairs(self:GetChildren()) do child:Destroy() end
    self.Parent = nil
end
function instanceMethods:Clone() error("Clone not mocked") end
function instanceMethods:GetAttribute(name) return (self._attributes or {})[name] end
function instanceMethods:SetAttribute(name, value) self._attributes = self._attributes or {}; self._attributes[name] = value end
function instanceMethods:GetPropertyChangedSignal(name)
    self._propertySignals = self._propertySignals or {}
    self._propertySignals[name] = self._propertySignals[name] or signal()
    return self._propertySignals[name]
end
function instanceMethods:IsDescendantOf(parent)
    local current = self._parent
    while current do if current == parent then return true end; current = current._parent end
    return false
end

Instance = {}
function Instance.new(class)
    local object = {ClassName = class, Name = class, _children = {}, __type = "Instance", Visible = true, Enabled = true}
    local eventNames = {"InputBegan", "InputChanged", "InputEnded", "MouseButton1Click", "Activated", "Destroying", "AncestryChanged", "FocusLost"}
    for _, name in ipairs(eventNames) do object[name] = signal() end
    return setmetatable(object, {
        __index = function(self, key)
            if key == "Parent" then return rawget(self, "_parent") end
            return instanceMethods[key]
        end,
        __newindex = function(self, key, value)
            if key ~= "Parent" then rawset(self, key, value); return end
            local old = rawget(self, "_parent")
            if old then
                for index, child in ipairs(old._children) do if child == self then table.remove(old._children, index); break end end
            end
            rawset(self, "_parent", value)
            if value then table.insert(value._children, self) end
        end
    })
end

local function enumLevel(prefix)
    return setmetatable({}, {__index = function(self, key)
        local value = prefix and setmetatable({Name = key, __type = "EnumItem"}, {
            __tostring = function() return prefix .. "." .. key end
        }) or enumLevel("Enum." .. key)
        rawset(self, key, value)
        return value
    end})
end
Enum = enumLevel()
Color3 = {fromRGB = function(...) return {...} end, new = function(...) return {...} end}
UDim = {new = function(scale, offset) return {Scale = scale, Offset = offset} end}
UDim2 = {new = function(xs, xo, ys, yo) return {X = UDim.new(xs, xo), Y = UDim.new(ys, yo)} end}
UDim2.fromOffset = function(x, y) return UDim2.new(0, x, 0, y) end
UDim2.fromScale = function(x, y) return UDim2.new(x, 0, y, 0) end
Vector2 = {new = function(x, y) return {X = x, Y = y} end}
Vector3 = {new = function(x, y, z) return {X = x, Y = y, Z = z} end}
function typeof(value) return type(value) == "table" and value.__type or type(value) end
table.clear = function(value) for key in pairs(value) do value[key] = nil end end
math.clamp = function(value, min, max) return math.max(min, math.min(max, value)) end
function getgenv() return MOCK_ENV end
function warn(...) table.insert(MOCK_WARNINGS, table.concat({...}, " ")) end
print = function() end
function identifyexecutor()
    MOCK_NATIVE_CALLS.identifyexecutor = MOCK_NATIVE_CALLS.identifyexecutor + 1
    return "OfflineMock", "1.0"
end
function getexecutorname() return "OfflineMock" end
syn = {protect_gui = function() MOCK_NATIVE_CALLS.protect_gui = MOCK_NATIVE_CALLS.protect_gui + 1 end}

game = Instance.new("DataModel")
game.Name = "game"
game.PlaceId = 12345
game.GameId = 67890
game.JobId = "offline-job"
local services = {}
for _, name in ipairs({"HttpService", "CoreGui", "Players", "UserInputService", "Workspace", "RunService", "GuiService"}) do
    local service = Instance.new(name)
    service.Name = name
    service.Parent = game
    services[name] = service
    game[name] = service
end
local player = Instance.new("Player")
player.Name = "OfflinePlayer"
player.UserId = 42
player.DisplayName = "OfflinePlayer"
local playerGui = Instance.new("PlayerGui")
playerGui.Name = "PlayerGui"
playerGui.Parent = player
player.PlayerGui = playerGui
services.Players.LocalPlayer = player
workspace = services.Workspace
services.UserInputService.GetFocusedTextBox = function() return nil end
services.UserInputService.KeyboardEnabled = true
services.UserInputService.MouseEnabled = true
services.RunService.IsClient = function() return true end
function game:GetService(name)
    if name == "CoreGui" then MOCK_NATIVE_CALLS.coregui = MOCK_NATIVE_CALLS.coregui + 1 end
    return assert(services[name], "unmocked service " .. name)
end
function game:IsLoaded() return true end
function gethui()
    MOCK_NATIVE_CALLS.gethui = MOCK_NATIVE_CALLS.gethui + 1
    return services.CoreGui
end
function services.HttpService:JSONEncode(value) return __jsonEncode(value) end
function services.HttpService:JSONDecode(value) return __jsonDecode(value) end
function services.HttpService:GenerateGUID()
    MOCK_GUID = MOCK_GUID + 1
    return string.format("00000000-0000-0000-0000-%012d", MOCK_GUID)
end
function game:HttpGet(url)
    MOCK_NATIVE_CALLS.http = MOCK_NATIVE_CALLS.http + 1
    return "return function(options) writefile(options.FilePath, MOCK_PLACE_CONTENT) end"
end
function game:GetObjects(uri) return MOCK_ASSETS[uri] or {} end
function isfile(filename) return MOCK_FS[filename] ~= nil end
function writefile(filename, value) MOCK_FS[filename] = value end
function readfile(filename) return assert(MOCK_FS[filename], "mock file missing: " .. filename) end
function delfile(filename) MOCK_FS[filename] = nil end
function saveinstance(options) writefile(options.FilePath, MOCK_PLACE_CONTENT) end
function decompile(target) return target.Source or "return 42" end
loadstring = load
WebSocket = {}
function WebSocket.connect(url)
    MOCK_NATIVE_CALLS.connect = MOCK_NATIVE_CALLS.connect + 1
    if MOCK_FAIL_CONNECT > 0 then MOCK_FAIL_CONNECT = MOCK_FAIL_CONNECT - 1; error("mock connect failure") end
    local socket = {url = url, sent = {}, raw = {}, OnMessage = signal(), OnClose = signal(), closed = false, closeCalls = 0}
    function socket:Send(message)
        assert(not self.closed, "send on closed socket")
        table.insert(self.raw, message)
        table.insert(self.sent, __jsonDecode(message))
    end
    function socket:Close()
        self.closeCalls = self.closeCalls + 1
        if self.closed then return end
        self.closed = true
        self.OnClose:Fire()
    end
    function socket:RemoteClose()
        if self.closed then return end
        self.closed = true
        self.OnClose:Fire()
    end
    table.insert(MOCK_SOCKETS, socket)
    return socket
end
function request(socket, id, action, payload)
    socket.OnMessage:Fire(__jsonEncode({id = id, action = action, payload = payload or {}}))
end
function response(socket, id)
    local result
    for _, message in ipairs(socket.sent) do
        if message.id == id then assert(not result, "duplicate response " .. id); result = message end
    end
    return result
end
function countConnections()
    local count = 0
    for _, connection in ipairs(MOCK_CONNECTIONS) do if connection.Connected then count = count + 1 end end
    return count
end
`;

function runtime() {
  const L = lauxlib.luaL_newstate();
  lualib.luaL_openlibs(L);
  lua.lua_pushjsfunction(L, state => {
    try { lua.lua_pushstring(state, to_luastring(JSON.stringify(toJS(state, 1)))); return 1; }
    catch (error) { return lauxlib.luaL_error(state, to_luastring(String(error))); }
  });
  lua.lua_setglobal(L, to_luastring('__jsonEncode'));
  lua.lua_pushjsfunction(L, state => {
    try { toLua(state, JSON.parse(to_jsstring(lua.lua_tolstring(state, 1)))); return 1; }
    catch (error) { return lauxlib.luaL_error(state, to_luastring(String(error))); }
  });
  lua.lua_setglobal(L, to_luastring('__jsonDecode'));
  function execute(code, name = 'test') {
    const loaded = lauxlib.luaL_loadbuffer(L, to_luastring(code), null, to_luastring(name));
    assert.equal(loaded, lua.LUA_OK, loaded === lua.LUA_OK ? '' : to_jsstring(lua.lua_tolstring(L, -1)));
    const result = lua.lua_pcall(L, 0, 0, 0);
    assert.equal(result, lua.LUA_OK, result === lua.LUA_OK ? '' : to_jsstring(lua.lua_tolstring(L, -1)));
  }
  execute(mocks, 'roblox-mocks');
  return {
    L,
    execute,
    start(autoOptions = true) {
      if (autoOptions) execute(`
        MOCK_ENV.McpBridgePcOptions = MOCK_ENV.McpBridgePcOptions or {}
        MOCK_ENV.McpBridgePcOptions.AutoConnect = true
        MOCK_ENV.McpBridgePcOptions.AutoReconnect = true
      `);
      execute(source, 'bridge-client-pc-v2');
      execute('advance(0)');
    }
  };
}

let passed = 0;
function check(name, fn) {
  const rt = runtime();
  try { fn(rt); passed++; console.log(`PASS ${name}`); }
  finally { lua.lua_close(rt.L); }
}

check('default bootstrap uses PlayerGui and makes no native executor calls', rt => {
  rt.start(false);
  rt.execute(`
    advance(30)
    assert(MOCK_ENV.__McpPcBridgeV2, "bridge did not finish bootstrap")
    local gui = assert(game.Players.LocalPlayer.PlayerGui:FindFirstChild("McpBridgePcV2"), "HUD was not placed in PlayerGui")
    assert(gui:FindFirstChild("Card"):FindFirstChild("Info").Text:find("127.0.0.1:8876", 1, true), "default HUD port is not 8876")
    for name, count in pairs(MOCK_NATIVE_CALLS) do
        assert(count == 0, "default bootstrap called native API: " .. name)
    end
    assert(#MOCK_SOCKETS == 0, "default bootstrap opened a socket")
  `);
});

check('manual R connects and remote close stays offline until another R', rt => {
  rt.start(false);
  rt.execute(`
    local gui = assert(game.Players.LocalPlayer.PlayerGui:FindFirstChild("McpBridgePcV2"))
    local reconnect = assert(gui:FindFirstChild("Card"):FindFirstChild("DragHandle"):FindFirstChild("Reconnect"))
    reconnect.MouseButton1Click:Fire()
    advance(0.5)
    assert(MOCK_NATIVE_CALLS.connect == 1 and #MOCK_SOCKETS == 1, "R did not connect")
    local old = MOCK_SOCKETS[1]
    assert(old.url == "ws://127.0.0.1:8876", "default socket port is not 8876")
    request(old, "manual-info", "get_info")
    advance(0.1)
    assert(assert(response(old, "manual-info")).data.bridge.executor == "unspecified")
    assert(MOCK_NATIVE_CALLS.identifyexecutor == 0, "get_info called identifyexecutor")
    old:RemoteClose()
    advance(10)
    assert(old.closeCalls == 0, "remote close re-entered native Close")
    assert(MOCK_NATIVE_CALLS.connect == 1, "default bridge automatically reconnected")
    reconnect.MouseButton1Click:Fire()
    advance(0.5)
    assert(MOCK_NATIVE_CALLS.connect == 2 and #MOCK_SOCKETS == 2, "later R did not reconnect")
  `);
});

check('failed manual connection makes no automatic retry and permits later R', rt => {
  rt.execute('MOCK_FAIL_CONNECT = 1');
  rt.start(false);
  rt.execute(`
    local gui = assert(game.Players.LocalPlayer.PlayerGui:FindFirstChild("McpBridgePcV2"))
    local reconnect = assert(gui:FindFirstChild("Card"):FindFirstChild("DragHandle"):FindFirstChild("Reconnect"))
    reconnect.MouseButton1Click:Fire()
    advance(15)
    assert(MOCK_NATIVE_CALLS.connect == 1 and #MOCK_SOCKETS == 0, "failed attempt automatically retried")
    reconnect.MouseButton1Click:Fire()
    advance(0.5)
    assert(MOCK_NATIVE_CALLS.connect == 2 and #MOCK_SOCKETS == 1, "manual retry failed")
  `);
});

check('Port override selects both websocket URL and HUD address', rt => {
  rt.execute('MOCK_ENV.McpBridgePcOptions = {Port = 8765}');
  rt.start();
  rt.execute(`
    assert(#MOCK_SOCKETS == 1)
    assert(MOCK_SOCKETS[1].url == "ws://127.0.0.1:8765", "Port override did not reach WebSocket.connect")
    local gui = assert(game.Players.LocalPlayer.PlayerGui:FindFirstChild("McpBridgePcV2"))
    assert(gui:FindFirstChild("Card"):FindFirstChild("Info").Text:find("127.0.0.1:8765", 1, true), "Port override did not reach HUD")
  `);
});

for (const invalidPort of ['0', '-1', '65536', '8876.5', '"8876"', 'math.huge', 'false']) {
  check(`invalid Port ${invalidPort} fails before native connect`, rt => {
    rt.execute(`MOCK_ENV.McpBridgePcOptions = {Port = ${invalidPort}}`);
    assert.throws(() => rt.start(), /port/i);
    rt.execute(`
      advance(10)
      assert(MOCK_NATIVE_CALLS.connect == 0, "invalid port reached native connect")
      assert(#MOCK_SOCKETS == 0)
    `);
  });
}

check('get_info matches unchanged Python protocol', rt => {
  rt.start();
  rt.execute(`
    assert(#MOCK_SOCKETS == 1, "expected one initial connection")
    request(MOCK_SOCKETS[1], "info", "get_info")
    advance(0.1)
    local answer = assert(response(MOCK_SOCKETS[1], "info"), "get_info has no response")
    assert(answer.type == "response" and not answer.error)
    assert(answer.data.place_id == 12345 and answer.data.game_id == 67890)
    assert(answer.data.player.name == "OfflinePlayer" and answer.data.player.user_id == 42)
  `);
});

check('unknown commands return an error and connection remains usable', rt => {
  rt.start();
  rt.execute(`
    local socket = MOCK_SOCKETS[1]
    request(socket, "unknown", "not_a_command")
    request(socket, "after-error", "get_info")
    advance(0.1)
    assert(type(assert(response(socket, "unknown")).error) == "string")
    assert(assert(response(socket, "after-error")).data.place_id == 12345)
  `);
});

check('tree, search, exec and decompile retain expected response fields', rt => {
  rt.start();
  rt.execute(`
    local folder = Instance.new("Folder")
    folder.Name, folder.Parent = "Fixture", workspace
    local part = Instance.new("Part")
    part.Name, part.Parent = "Marker", folder
    local module = Instance.new("ModuleScript")
    module.Name, module.Source, module.Parent = "Code", "return 42", folder
    local socket = MOCK_SOCKETS[1]
    request(socket, "tree", "get_tree", {root = "game.Workspace", depth = 1})
    request(socket, "search", "search", {root = "game.Workspace", query = "MARK", class_filter = "Part", limit = 1})
    request(socket, "exec", "exec", {code = "return 6 * 7"})
    request(socket, "decompile", "decompile_script", {path = "game.Workspace.Fixture.Code"})
    advance(0.1)
    local tree = assert(response(socket, "tree")).data
    assert(tree.Name == "Workspace" and tree.Children[1].Name == "Fixture")
    assert(next(tree.Children[1].Children) == nil, "depth limit not honored")
    local search = assert(response(socket, "search")).data
    assert(search.count == 1 and search.results[1].Path == "Workspace.Fixture.Marker")
    assert(assert(response(socket, "exec")).data.output == "42")
    assert(assert(response(socket, "decompile")).data.source == "return 42")
  `);
});

check('animation manifest and keyframes survive extraction with cleanup', rt => {
  rt.start();
  rt.execute(`
    local animation = Instance.new("Animation")
    animation.Name, animation.AnimationId, animation.Parent = "Idle", "rbxassetid://321", workspace
    local sequence = Instance.new("KeyframeSequence")
    sequence.Name = "FixtureClip"
    local frame = Instance.new("Keyframe")
    frame.Name, frame.Time, frame.Parent = "Frame0", 0, sequence
    local pose = Instance.new("Pose")
    pose.Name, pose.Weight, pose.Parent = "Torso", 1, frame
    pose.EasingStyle, pose.EasingDirection = Enum.PoseEasingStyle.Linear, Enum.PoseEasingDirection.In
    pose.CFrame = {GetComponents = function() return 0, 1, 2, 1, 0, 0, 0, 1, 0, 0, 0, 1 end}
    MOCK_ASSETS["rbxassetid://321"] = {sequence}
    request(MOCK_SOCKETS[1], "animation", "dump_animations", {root = "game.Workspace", save_files = true})
    advance(0.1)
    local answer = assert(response(MOCK_SOCKETS[1], "animation"))
    assert(not answer.error, answer.error)
    local entry = answer.data.animations[1]
    assert(entry.name == "Idle" and entry.asset_id == "321")
    assert(entry.keyframes[1].time == 0 and entry.keyframes[1].poses[1].name == "Torso")
    assert(entry.keyframes[1].poses[1].cframe[2] == 1)
    assert(type(entry.rbxm_base64) == "string" and not entry.fetch_error)
    assert(sequence._destroyed, "loaded animation instance was not destroyed")
    assert(next(MOCK_FS) == nil, "temporary animation file leaked")
  `);
});

check('animation keyframe JSON remains available when model saver is missing', rt => {
  rt.execute('saveinstance = nil');
  rt.start();
  rt.execute(`
    local animation = Instance.new("Animation")
    animation.Name, animation.AnimationId, animation.Parent = "Idle", "rbxassetid://654", workspace
    local sequence = Instance.new("KeyframeSequence")
    local frame = Instance.new("Keyframe")
    frame.Name, frame.Time, frame.Parent = "Start", 0, sequence
    MOCK_ASSETS["rbxassetid://654"] = {sequence}
    request(MOCK_SOCKETS[1], "json-only-animation", "dump_animations", {root = "game.Workspace"})
    advance(0.1)
    local answer = assert(response(MOCK_SOCKETS[1], "json-only-animation"))
    assert(not answer.error, answer.error)
    local entry = answer.data.animations[1]
    assert(entry.keyframes[1].name == "Start" and entry.keyframes[1].time == 0)
    assert(not entry.rbxm_base64 and entry.fetch_error:find("missing saveinstance", 1, true))
    assert(sequence._destroyed, "loaded instance leaked after saver error")
    assert(next(MOCK_FS) == nil)
  `);
});

check('SetSaveInstance replaces a cached native saver after its failure', rt => {
  rt.execute(`
    MOCK_NATIVE_SAVE_CALLS = 0
    MOCK_CUSTOM_SAVE_CALLS = 0
    saveinstance = function(options)
      MOCK_NATIVE_SAVE_CALLS = MOCK_NATIVE_SAVE_CALLS + 1
      error("native saver fixture failed")
    end
  `);
  rt.start();
  rt.execute(`
    local socket = MOCK_SOCKETS[1]
    request(socket, "failed-native", "save_place")
    advance(0.1)
    assert(assert(response(socket, "failed-native")).error:find("native saver fixture failed", 1, true))
    assert(MOCK_NATIVE_SAVE_CALLS == 1)
    assert(next(MOCK_FS) == nil, "failed native export leaked a file")
    local state = assert(MOCK_ENV.__McpPcBridgeV2)
    assert(not pcall(state.SetSaveInstance, {}), "invalid saver was accepted")
    state.SetSaveInstance(function(options)
      MOCK_CUSTOM_SAVE_CALLS = MOCK_CUSTOM_SAVE_CALLS + 1
      writefile(options.FilePath, MOCK_PLACE_CONTENT)
    end)
    request(socket, "custom-saver", "save_place")
    advance(0.1)
    local answer = assert(response(socket, "custom-saver"))
    assert(not answer.error, answer.error)
    assert(answer.data.total_chunks == 1)
    assert(MOCK_NATIVE_SAVE_CALLS == 1, "cached native saver ran again")
    assert(MOCK_CUSTOM_SAVE_CALLS == 1)
    for _, message in ipairs(socket.sent) do
      if message.type == "file_chunk" and message.transfer_id == answer.data.transfer_id then
        MOCK_REPLACED_BASE64 = message.data
      end
    end
    assert(next(MOCK_FS) == nil, "custom export leaked its temporary file")
    state.Stop()
    assert(not pcall(state.SetSaveInstance, function() end), "stopped bridge accepted a saver")
  `);
  lua.lua_getglobal(rt.L, to_luastring('MOCK_REPLACED_BASE64'));
  const encoded = to_jsstring(lua.lua_tolstring(rt.L, -1));
  const expected = Buffer.concat([Buffer.from('<roblox>pc-v2'), Buffer.from([0, 255, 1]), Buffer.from('</roblox>')]);
  assert.deepEqual(Buffer.from(encoded, 'base64'), expected);
});

check('file chunks precede final response and contain exact binary bytes', rt => {
  rt.start();
  rt.execute(`
    request(MOCK_SOCKETS[1], "place", "save_place", {prefix = "offline_test"})
    advance(5)
    local socket = MOCK_SOCKETS[1]
    local final = assert(response(socket, "place"), "save_place has no response")
    assert(not final.error, final.error)
    assert(final.data.total_chunks > 0)
    local chunks, finalIndex = {}, nil
    for index, message in ipairs(socket.sent) do
        if message.type == "file_chunk" then
            assert(not finalIndex, "chunk sent after final response")
            assert(message.transfer_id == final.data.transfer_id)
            chunks[#chunks + 1] = message
            assert(message.index == #chunks - 1, "non-contiguous chunk index")
        elseif message.id == "place" then finalIndex = index end
    end
    assert(#chunks == final.data.total_chunks)
    MOCK_SAVED_BASE64 = table.concat((function()
        local out = {}; for _, chunk in ipairs(chunks) do out[#out + 1] = chunk.data end; return out
    end)())
    assert(next(MOCK_FS) == nil, "temporary place file was not cleaned up")
  `);
  lua.lua_getglobal(rt.L, to_luastring('MOCK_SAVED_BASE64'));
  const encoded = to_jsstring(lua.lua_tolstring(rt.L, -1));
  const expected = Buffer.concat([Buffer.from('<roblox>pc-v2'), Buffer.from([0, 255, 1]), Buffer.from('</roblox>')]);
  assert.deepEqual(Buffer.from(encoded, 'base64'), expected);
});

check('rerunning replaces singleton and disconnects old callbacks', rt => {
  rt.start();
  rt.execute('oldState = assert(getgenv().__McpPcBridgeV2); oldSocket = MOCK_SOCKETS[1]; oldConnections = countConnections()');
  rt.start();
  rt.execute(`
    assert(getgenv().__McpPcBridgeV2 ~= oldState, "singleton was reused")
    assert(oldSocket.closed, "old websocket still open")
    assert(#MOCK_SOCKETS == 2, "rerun did not establish one replacement connection")
    local count = #oldSocket.sent
    request(oldSocket, "stale", "get_info")
    advance(0.1)
    assert(#oldSocket.sent == count, "old socket still handles requests")
    assert(countConnections() == oldConnections, "rerun leaked input/socket connections")
  `);
});

check('Stop is idempotent and prevents reconnection', rt => {
  rt.start();
  rt.execute(`
    local state = assert(getgenv().__McpPcBridgeV2)
    state:Stop()
    state:Stop()
    advance(30)
    assert(#MOCK_SOCKETS == 1, "stopped bridge reconnected")
    assert(MOCK_SOCKETS[1].closed)
    assert(countConnections() == 0, "Stop leaked event connections")
  `);
});

check('remote close reconnects once and never handles old socket requests', rt => {
  rt.start();
  rt.execute(`
    local old = MOCK_SOCKETS[1]
    old:RemoteClose()
    advance(8)
    assert(old.closeCalls == 0, "OnClose called native Close again")
    assert(#MOCK_SOCKETS == 2, "expected exactly one reconnect")
    request(old, "stale", "get_info")
    request(MOCK_SOCKETS[2], "new", "get_info")
    advance(0.1)
    assert(not response(old, "stale"))
    assert(assert(response(MOCK_SOCKETS[2], "new")).data.place_id == 12345)
  `);
});

check('bounded queue rejects overflow then drains accepted requests', rt => {
  rt.start();
  rt.execute(`
    local socket = MOCK_SOCKETS[1]
    for index = 1, 10 do request(socket, "queued-" .. index, "get_info") end
    advance(0.1)
    for index = 1, 8 do
        assert(assert(response(socket, "queued-" .. index)).data.place_id == 12345)
    end
    for index = 9, 10 do
        assert(assert(response(socket, "queued-" .. index)).error:find("queue is full", 1, true))
    end
    request(socket, "drained", "get_info")
    advance(0.1)
    assert(assert(response(socket, "drained")).data.place_id == 12345)
  `);
});

check('disconnect cancels yielding export, cleans its file and drops queued commands', rt => {
  rt.execute(`
    MOCK_ENV.McpBridgePcOptions = {SaveInstance = function(options)
        writefile(options.FilePath, MOCK_PLACE_CONTENT)
        task.wait(5)
    end}
  `);
  rt.start();
  rt.execute(`
    local old = MOCK_SOCKETS[1]
    request(old, "cancelled-place", "save_place")
    request(old, "cancelled-info", "get_info")
    advance(0.1)
    assert(next(MOCK_FS) ~= nil, "fixture did not begin export")
    old:Close()
    assert(next(MOCK_FS) == nil, "disconnect leaked temporary export")
    advance(10)
    assert(#MOCK_SOCKETS == 2)
    assert(not response(old, "cancelled-place"), "cancelled export replied late")
    assert(not response(old, "cancelled-info"), "queued request ran after disconnect")
    assert(#MOCK_SOCKETS[2].sent == 0, "old requests replayed on new connection")
    request(MOCK_SOCKETS[2], "fresh-info", "get_info")
    advance(0.1)
    assert(assert(response(MOCK_SOCKETS[2], "fresh-info")).data.place_id == 12345)
  `);
});

check('base64 fallback encodes all byte values and one/two-byte tails', rt => {
  rt.start();
  const cases = [Buffer.from('x'), Buffer.from('xy'), Buffer.from('xyz'), Buffer.from(Array.from({length: 256}, (_, i) => i))];
  for (let index = 0; index < cases.length; index++) {
    const bytes = cases[index];
    rt.execute(`
      MOCK_PLACE_CONTENT = "${[...bytes].map(byte => '\\x' + byte.toString(16).padStart(2, '0')).join('')}"
      request(MOCK_SOCKETS[1], "base64-${index}", "save_place")
      advance(0.1)
      local final = assert(response(MOCK_SOCKETS[1], "base64-${index}"))
      assert(not final.error, final.error)
      assert(final.data.total_chunks == 1)
      for _, message in ipairs(MOCK_SOCKETS[1].sent) do
        if message.transfer_id == final.data.transfer_id and message.type == "file_chunk" then
          MOCK_LAST_BASE64 = message.data
        end
      end
    `);
    lua.lua_getglobal(rt.L, to_luastring('MOCK_LAST_BASE64'));
    const encoded = to_jsstring(lua.lua_tolstring(rt.L, -1));
    lua.lua_pop(rt.L, 1);
    assert.equal(encoded, bytes.toString('base64'));
  }
});

check('invalid payload and malformed JSON do not poison later requests', rt => {
  rt.start();
  rt.execute(`
    local socket = MOCK_SOCKETS[1]
    socket.OnMessage:Fire("not valid json")
    socket.OnMessage:Fire(__jsonEncode({id = "bad-payload", action = "get_info", payload = 42}))
    request(socket, "after-malformed", "get_info")
    advance(0.1)
    assert(assert(response(socket, "bad-payload")).error:find("payload must be an object", 1, true))
    assert(assert(response(socket, "after-malformed")).data.place_id == 12345)
  `);
});

check('HUD toggle, collapse and close control existing bridge state', rt => {
  rt.start();
  rt.execute(`
    local gui = assert(game.Players.LocalPlayer.PlayerGui:FindFirstChild("McpBridgePcV2"))
    local card = assert(gui:FindFirstChild("Card"))
    local header = assert(card:FindFirstChild("DragHandle"))
    game.UserInputService.InputBegan:Fire({KeyCode = Enum.KeyCode.RightControl}, false)
    assert(gui.Enabled == false, "RightControl did not hide HUD")
    game.UserInputService.InputBegan:Fire({KeyCode = Enum.KeyCode.RightControl}, false)
    assert(gui.Enabled == true, "RightControl did not restore HUD")
    header:FindFirstChild("Collapse").MouseButton1Click:Fire()
    assert(card.Size.Y.Offset == 36 and card:FindFirstChild("Info").Visible == false)
    header:FindFirstChild("Collapse").MouseButton1Click:Fire()
    assert(card.Size.Y.Offset == 132 and card:FindFirstChild("Info").Visible == true)
    header:FindFirstChild("Close").MouseButton1Click:Fire()
    advance(5)
    assert(gui._destroyed and MOCK_SOCKETS[1].closed)
    assert(countConnections() == 0)
  `);
});

check('queued commands expire before their handler can produce effects', rt => {
  rt.start();
  rt.execute(`
    MOCK_SIDE_EFFECT = 0
    local socket = MOCK_SOCKETS[1]
    request(socket, "slow-exec", "exec", {code = "task.wait(29); return 42"})
    request(socket, "expired-exec", "exec", {code = "MOCK_SIDE_EFFECT = MOCK_SIDE_EFFECT + 1"})
    advance(30)
    assert(assert(response(socket, "slow-exec")).error:find("deadline", 1, true))
    assert(assert(response(socket, "expired-exec")).error:find("deadline", 1, true))
    assert(MOCK_SIDE_EFFECT == 0, "expired queued command executed")
    request(socket, "after-expiry", "get_info")
    advance(0.1)
    assert(assert(response(socket, "after-expiry")).data.place_id == 12345)
  `);
});

check('Stop during yielding connect closes the late socket', rt => {
  rt.execute(`
    local connect = WebSocket.connect
    WebSocket.connect = function(url) task.wait(3); return connect(url) end
  `);
  rt.start();
  rt.execute(`
    assert(#MOCK_SOCKETS == 0)
    local state = assert(MOCK_ENV.__McpPcBridgeV2)
    state.Stop()
    advance(10)
    assert(#MOCK_SOCKETS == 1, "late connector never returned for cleanup")
    assert(MOCK_SOCKETS[1].closed, "Stop leaked late socket")
    assert(countConnections() == 0)
  `);
});

const studioFixture = `
    local socket = MOCK_SOCKETS[1]
    local function call(id, action, payload)
        request(socket, id, action, payload)
        advance(0.1)
        local answer = assert(response(socket, id), "no response for " .. id)
        assert(not answer.error, tostring(answer.error))
        return answer.data
    end
    local function fails(id, action, payload)
        request(socket, id, action, payload)
        advance(0.1)
        return assert(assert(response(socket, id), "no response for " .. id).error, id .. " unexpectedly succeeded")
    end
    local player = game.Players.LocalPlayer
    player.Parent = game.Players
    local playerScripts = Instance.new("PlayerScripts")
    playerScripts.Name, playerScripts.Parent = "PlayerScripts", player
    local folder = Instance.new("Folder")
    folder.Name, folder.Parent = "Lib", workspace
    local dotted = Instance.new("Folder")
    dotted.Name, dotted.Parent = "v1.2", folder
    local module = Instance.new("ModuleScript")
    module.Name, module.Source, module.Parent = "Config", "return {speed = 1}", dotted
    local localScript = Instance.new("LocalScript")
    localScript.Name, localScript.Source, localScript.Parent = "Main", "MOCK_RUNS = (MOCK_RUNS or 0) + 1", playerScripts
`;

check('paths with dots resolve through bracket syntax and refs', rt => {
  rt.start();
  rt.execute(studioFixture + `
    local listed = call("list", "list_scripts", {root = "game"})
    local config
    for _, item in ipairs(listed.scripts) do if item.name == "Config" then config = item end end
    assert(config, "module missing from list_scripts")
    assert(config.path == 'game.Workspace.Lib["v1.2"].Config', "unexpected escaped path " .. tostring(config.path))
    local byPath = call("by-path", "read_scripts", {paths = {config.path}}).scripts[1]
    assert(byPath.source == "return {speed = 1}" and byPath.origin == "source")
    local byRef = call("by-ref", "read_scripts", {paths = {config.ref}}).scripts[1]
    assert(byRef.ref == config.ref and byRef.source == byPath.source)
    local missing = call("missing", "read_scripts", {paths = {"game.Workspace.Nope"}}).scripts[1]
    assert(missing.error:find("not found", 1, true))
    assert(fails("bad-path", "get_properties", {path = "game..Workspace"}):find("Invalid instance path", 1, true))
  `);
});

check('edit_script reruns a client LocalScript and undo restores the original', rt => {
  rt.start();
  rt.execute(studioFixture + `
    local edited = call("edit", "edit_script", {path = "game.Players.OfflinePlayer.PlayerScripts.Main",
        source = "MOCK_EDITED = script.Name"})
    assert(edited.applied == "rerun", "LocalScript in PlayerScripts was not rerun: " .. tostring(edited.applied))
    assert(MOCK_EDITED == "Main", "edited source did not run with script bound to the original")
    assert(localScript.Enabled == false, "original LocalScript stayed enabled")
    local read = call("read", "read_scripts", {paths = {"game.Players.OfflinePlayer.PlayerScripts.Main"}}).scripts[1]
    assert(read.origin == "edited" and read.source == "MOCK_EDITED = script.Name" and read.edited)
    local syntax = fails("syntax", "edit_script", {path = "game.Players.OfflinePlayer.PlayerScripts.Main", source = "local = ("})
    assert(syntax:find("Compile error", 1, true), syntax)
    local history = call("history", "get_history")
    assert(#history.history == 1 and #history.edited_scripts == 1)
    local undone = call("undo", "undo", {steps = 1})
    assert(undone.undone[1].ok and undone.remaining == 0)
    assert(localScript.Enabled == true, "undo did not re-enable original")
    local after = call("after", "read_scripts", {paths = {"game.Players.OfflinePlayer.PlayerScripts.Main"}}).scripts[1]
    assert(after.origin == "source" and not after.edited)
  `);
});

check('edit_script hot reloads a required ModuleScript table and revert restores it', rt => {
  rt.start();
  rt.execute(studioFixture + `
    local required = {speed = 1, old = true}
    require = function(target) assert(target == module, "wrong module"); return required end
    local result = call("edit", "edit_script", {path = 'game.Workspace.Lib["v1.2"].Config',
        source = "return {speed = 5, added = script.Name}", prune = true})
    assert(result.applied == "hot_reload", tostring(result.applied))
    assert(required.speed == 5 and required.added == "Config" and required.old == nil, "module table not patched")
    local reverted = call("revert", "revert_script", {path = 'game.Workspace.Lib["v1.2"].Config'})
    assert(reverted.reverted)
    assert(required.speed == 1 and required.old == true and required.added == nil, "revert did not restore module")
    local stored = call("store", "edit_script", {path = 'game.Workspace.Lib["v1.2"].Config', source = "return 1", mode = "store"})
    assert(stored.applied == "store" and required.speed == 1)
    local broken = fails("broken", "edit_script", {path = 'game.Workspace.Lib["v1.2"].Config', source = "error('nope')"})
    assert(broken:find("Module runtime error", 1, true), broken)
    local still = call("still", "read_scripts", {paths = {'game.Workspace.Lib["v1.2"].Config'}}).scripts[1]
    assert(still.origin == "edited" and still.source == "return 1", "failed edit replaced the stored source")
  `);
});

check('properties, attributes, create, clone, delete and undo behave like Studio edits', rt => {
  rt.start();
  rt.execute(studioFixture + `
    local created = call("create", "create_instance", {class_name = "Part", parent = "game.Workspace.Lib",
        name = "Door", properties = {Transparency = 0.5, Anchored = true}, attributes = {Locked = true}})
    local door = assert(folder:FindFirstChild("Door"), "created part not parented")
    assert(door.Transparency == 0.5 and door.Anchored == true and door:GetAttribute("Locked") == true)
    local props = call("props", "get_properties", {path = created.ref, names = {"Transparency", "Parent", "NoSuch"}})
    assert(props.properties.Transparency == 0.5)
    assert(props.properties.Parent["$type"] == "Instance" and props.properties.Parent.value == "game.Workspace.Lib")
    local set = call("set", "set_properties", {path = created.ref, properties = {Transparency = 1, Name = "Gate"}})
    assert(set.applied == 2 and door.Name == "Gate" and door.Transparency == 1)
    local moved = call("move", "set_properties", {path = created.ref,
        properties = {Parent = {["$type"] = "Instance", value = "game.Workspace"}}})
    assert(door.Parent == workspace and moved.path == "game.Workspace.Gate")
    call("undo-move", "undo")
    assert(door.Parent == folder, "undo did not restore parent")
    call("undo-set", "undo")
    assert(door.Name == "Door" and door.Transparency == 0.5, "undo did not restore properties")
    door.Clone = function(self)
        local copy = Instance.new(self.ClassName)
        copy.Name = self.Name
        return copy
    end
    local clone = call("clone", "clone_instance", {path = created.ref, name = "Door2"})
    assert(folder:FindFirstChild("Door2") and clone.path == "game.Workspace.Lib.Door2")
    call("delete", "delete_instance", {path = created.ref})
    assert(door.Parent == nil and not folder:FindFirstChild("Door"))
    call("undo-delete", "undo")
    assert(door.Parent == folder, "undo did not restore deleted instance")
    assert(fails("service", "delete_instance", {path = "game.Workspace"}):find("Refusing", 1, true))
    local script = call("script", "create_instance", {class_name = "LocalScript", parent = "game.Players.OfflinePlayer.PlayerScripts",
        name = "Injected", source = "MOCK_INJECTED = true"})
    assert(script.script.applied == "rerun" and MOCK_INJECTED == true)
  `);
});

check('exec returns encoded results and get_info lists capabilities', rt => {
  rt.start();
  rt.execute(studioFixture + `
    local result = call("exec", "exec", {code = "return 1, 'two', {a = 3}, nil, workspace"})
    assert(result.output == "1")
    assert(result.results[2] == "two" and result.results[3].a == 3 and result.results[4]["$type"] == "nil")
    assert(result.results[5]["$type"] == "Instance" and result.results[5].value == "game.Workspace")
    local runtime = fails("runtime", "exec", {code = "error('boom')"})
    assert(runtime:find("boom", 1, true))
    local info = call("info", "get_info")
    local names = table.concat(info.bridge.capabilities, ",")
    assert(info.bridge.version == "2.1" and names:find("edit_script", 1, true) and names:find("undo", 1, true))
  `);
});

check('get_output filters LogService history', rt => {
  rt.execute(`
    local logService = Instance.new("LogService")
    function logService:GetLogHistory()
        return {
            {message = "hello", messageType = "Enum.MessageType.MessageOutput", timestamp = 1},
            {message = "bad thing", messageType = "Enum.MessageType.MessageError", timestamp = 2},
            {message = "hello again", messageType = "Enum.MessageType.MessageOutput", timestamp = 3},
        }
    end
    local getService = game.GetService
    function game:GetService(name)
        if name == "LogService" then return logService end
        return getService(self, name)
    end
  `);
  rt.start();
  rt.execute(studioFixture + `
    local all = call("all", "get_output", {limit = 2})
    assert(all.count == 2 and all.entries[1].message == "bad thing" and all.entries[2].message == "hello again")
    local errors = call("errors", "get_output", {types = {"MessageError"}})
    assert(errors.count == 1 and errors.entries[1].type == "MessageError")
    local filtered = call("filtered", "get_output", {contains = "HELLO"})
    assert(filtered.count == 2)
  `);
});

console.log(`${passed} offline checks passed; syntax parsed as Lua 5.3.`);
