local Compiler = require("../src/Compiler")
local loadRuntime = require("./RuntimeHarness")
local luau = require("@lune/luau")

local declarations = {}
for index = 1, 300 do
    declarations[index] = "event reliable E" .. index .. "(u16 value);"
end
local output = Compiler.compile(table.concat(declarations, "\n"))
for _, key in {"server", "client", "types"} do luau.load(output[key]) end
local client, _, sent = loadRuntime(output.client)
local server, remotes = loadRuntime(output.server)
local received = {}
for index = 1, 300 do
    server["E" .. index].On(function(_, value) received[index] = value end)
    client["E" .. index].Fire(index)
end
client.StepReplication()
local player = {}
for _, message in sent do
    remotes.NetRay_RELIABLE.OnServerEvent.callback(player, table.unpack(message, 1, message.n))
end
for index = 1, 300 do assert(received[index] == index, "large schema dispatch " .. index) end
print("PASS 300-event schema compiles and dispatches")

for _, validation in {"Off", "Basic", "Full"} do
    output = Compiler.compile("option Validate = " .. validation .. [[;
        event reliable Values(array<array<u16,8>,4> data, string<16> label);
    ]])
    local fuzzServer, fuzzRemotes = loadRuntime(output.server, nil, {clock = function() return 0 end})
    local receive = fuzzRemotes.NetRay_RELIABLE.OnServerEvent.callback
    local state = 12345
    for size = 0, 80 do
        local payload = buffer.create(size)
        for index = 0, size - 1 do
            state = (state * 48271) % 2147483647
            buffer.writeu8(payload, index, state % 256)
        end
        if size > 0 then buffer.writeu8(payload, 0, 1) end
        assert(pcall(receive, player, payload), "malformed input escaped receive boundary")
    end
    local fuzzClient, _, valid = loadRuntime(output.client)
    local values, label
    fuzzServer.Values.On(function(_, decoded, text) values = decoded; label = text end)
    fuzzClient.Values.Fire({{1, 2}, {}, {65535}}, "after errors")
    fuzzClient.StepReplication()
    receive(player, table.unpack(valid[1], 1, valid[1].n))
    assert(label == "after errors" and values[1][2] == 2 and values[3][1] == 65535)
end
print("PASS malformed input recovery across validation levels")

output = Compiler.compile([[option MaxBatchBytes = 1024;
    function Echo(string value) -> (string value);
]])
local rpcClient, clientRemotes = loadRuntime(output.client)
local rpcServer, serverRemotes = loadRuntime(output.server)
local requests = 0
clientRemotes.NetRay_FUNCTION.InvokeServer = function(_, payload)
    requests += 1
    return serverRemotes.NetRay_FUNCTION.OnServerInvoke(player, payload)
end
rpcServer.Echo.On(function(_, value) return value end)
assert(rpcClient.Echo.Call("hello") == "hello")
assert(not pcall(rpcClient.Echo.Call, string.rep("x", 1024)))
assert(requests == 1, "oversized request reached transport")
rpcServer.Echo.On(function() return string.rep("x", 1024) end)
assert(not pcall(rpcClient.Echo.Call, "small"), "oversized handler response accepted")
clientRemotes.NetRay_FUNCTION.InvokeServer = function() return buffer.create(1025) end
assert(not pcall(rpcClient.Echo.Call, "small"), "oversized remote response accepted")
print("PASS function request and response size limits")

local function budgetReceiver(settings)
    local compiled = Compiler.compile(settings .. [[
        event reliable Value(u8 value);
        event unreliable Fast(u8 value);
    ]])
    local now = 0
    local receiver, channels = loadRuntime(compiled.server, nil, {clock = function() return now end})
    local hits = 0
    receiver.Value.On(function() hits += 1 end)
    receiver.Fast.On(function() hits += 1 end)
    return channels, function() return hits end, function(value) now = value end
end
local channels, hits, setTime = budgetReceiver("option ReceiveCallsPerSecond = 1; option ReceiveCallBurst = 2;")
local packet = buffer.fromstring(string.char(1, 42))
channels.NetRay_RELIABLE.OnServerEvent.callback(player, "invalid")
channels.NetRay_UNRELIABLE.OnServerEvent.callback(player, packet)
channels.NetRay_RELIABLE.OnServerEvent.callback(player, packet)
assert(hits() == 1, "call admission must precede validation and span channels")
setTime(1)
channels.NetRay_RELIABLE.OnServerEvent.callback(player, packet)
assert(hits() == 2)
channels, hits, setTime = budgetReceiver("option ReceiveBytesPerSecond = 2; option ReceiveByteBurst = 2;")
channels.NetRay_RELIABLE.OnServerEvent.callback(player, packet)
channels.NetRay_UNRELIABLE.OnServerEvent.callback(player, packet)
assert(hits() == 1, "byte budget must span channels")
setTime(1)
channels.NetRay_UNRELIABLE.OnServerEvent.callback(player, packet)
assert(hits() == 2)
channels, hits = budgetReceiver("option ReceiveMessagesPerSecond = 1; option ReceiveMessageBurst = 2;")
channels.NetRay_RELIABLE.OnServerEvent.callback(player, buffer.fromstring(string.rep(string.char(1, 42), 3)))
assert(hits() == 2, "batch must consume per-player message tokens")
print("PASS predecode shared call, byte, and message admission")

local task = require("@lune/task")
local mixed = Compiler.compile([[
    event Gate { From: Server, Call: SingleSync }
    event Value { From: Server, Compression: Repeat, Data: string<64> }
]])
local mixedPlayer = { IsA = function(_, name) return name == "Player" end }
local mixedServer, _, mixedPackets = loadRuntime(mixed.server, nil, {
    players = {mixedPlayer},
    typeof = function(value)
        return if value == mixedPlayer then "Instance" else typeof(value)
    end,
})
local mixedClient, mixedRemote = loadRuntime(mixed.client)
local mixedValues = {}
mixedClient.Gate.On(function() task.wait(0.02) end)
mixedClient.Value.On(function(value) mixedValues[#mixedValues + 1] = value end)
mixedServer.Value.Fire(mixedPlayer, "first")
mixedServer.StepReplication()
mixedServer.Gate.Fire(mixedPlayer)
mixedServer.Value.Fire(mixedPlayer, "first")
mixedServer.StepReplication()
mixedServer.Value.Fire(mixedPlayer, "second")
mixedServer.StepReplication()
local mixedReceive = mixedRemote.NetRay_RELIABLE.OnClientEvent.callback
mixedReceive(mixedPackets[1][1])
task.spawn(mixedReceive, mixedPackets[2][1])
mixedReceive(mixedPackets[3][1])
task.wait(0.03)
assert(table.concat(mixedValues, ",") == "first,first,second", "ordinary Sync callback reordered compression baseline")
print("PASS ordinary yielding callback preserves compressed record order")
