local Compiler = require("../src/Compiler")
local loadRuntime = require("./RuntimeHarness")
local roblox = require("@lune/roblox")

local peer = { IsA = function(_, name) return name == "Player" end }
local options = { players = { peer }, typeof = function(value) return if value == peer then "Instance" else typeof(value) end }

local function pair(schema)
    local out = Compiler.compile(schema)
    local server, serverRemotes, serverSent = loadRuntime(out.server, nil, options)
    local client, clientRemotes, clientSent, _, clientWarnings = loadRuntime(out.client, nil, options)
    return {
        out = out, server = server, client = client, serverSent = serverSent, clientSent = clientSent,
        clientRemotes = clientRemotes, clientWarnings = clientWarnings,
        toServer = function(...) serverRemotes.NetRay_RELIABLE.OnServerEvent.callback(peer, ...) end,
        toClient = function(...) clientRemotes.NetRay_RELIABLE.OnClientEvent.callback(...) end,
    }
end

-- A six-byte packet claiming 5,000,000 empty messages must not run the loop, with or without Rate.
for _, rate in { "", ", Rate: 5" } do
    local net = pair("event Respawn { From: Client" .. rate .. " }")
    local hits = 0
    net.server.Respawn.On(function() hits += 1 end)
    net.toServer(buffer.fromstring(string.char(0, 1, 0xC0, 0x96, 0xB1, 0x02)))
    assert(hits == 0, "oversized run reached the handler")
    for _ = 1, 65536 do net.client.Respawn.Fire() end
    net.client.StepReplication()
    assert(#net.clientSent == 2, "sender must split at the default message limit")
    if rate == "" then
        for _, message in net.clientSent do net.toServer(message[1]) end
        assert(hits == 65536, "legitimate runs must all arrive")
    end
end
print("PASS default message limit")

do
    local net = pair("event unreliable Move(cframe value);")
    for _ = 1, 60 do assert(net.server.Move.FireAll(roblox.CFrame.new(1, 2, 3))) end
    net.server.StepReplication()
    assert(#net.serverSent == 2)
    for _, message in net.serverSent do assert(buffer.len(message[1]) <= 900) end
    assert(Compiler.compile("option MaxBatchBytes = 128;").metadata.limits.MaxUnreliableBytes == 128)
    assert(Compiler.compile("option MaxUnreliableBytes = 0;").metadata.limits.MaxUnreliableBytes == 0)
    assert(Compiler.compile("option MaxBatchMessages = 0;").metadata.limits.MaxBatchMessages == 0)
end
print("PASS default unreliable byte limit")

for _, level in { "Basic", "Full" } do
    local net = pair("option Validate = " .. level .. [[;
event Ref { From: Server, Call: SingleSync, Data: (string, Instance) }
event State { From: Server, Call: SingleSync, Compression: Fields, Data: (u32, u32, u32) }
]])
    local refs, states = 0, {}
    net.client.Ref.On(function() refs += 1 end)
    net.client.State.On(function(a, b, c) states[#states + 1] = table.concat({ a, b, c }, ",") end)
    net.server.State.Fire(peer, 1, 1, 1)
    net.server.StepReplication()
    net.server.Ref.Fire(peer, "name", peer)
    net.server.State.Fire(peer, 1, 99, 1)
    net.server.StepReplication()
    net.server.State.Fire(peer, 5, 99, 1)
    net.server.StepReplication()
    for index, message in net.serverSent do
        -- Batch two: the instance has not replicated to this client.
        net.toClient(message[1], if index == 2 then {} else message[2])
    end
    assert(refs == 0, "missing instance must not reach the handler")
    assert(table.concat(states, " ") == "1,1,1 1,99,1 5,99,1", table.concat(states, " "))
end
print("PASS a rejected message does not discard the rest of its batch")

do
    local net = pair("event Health { From: Server, Call: SingleSync, Data: u8(0..100) } event Next { From: Server, Call: SingleSync, Data: u8 }")
    local seen = {}
    net.client.Health.On(function(value) seen[#seen + 1] = value end)
    net.client.Next.On(function(value) seen[#seen + 1] = value end)
    net.server.Health.Fire(peer, 200)
    net.server.Next.Fire(peer, 7)
    net.server.StepReplication()
    net.toClient(net.serverSent[1][1])
    assert(table.concat(seen, ",") == "200,7" and #net.clientWarnings == 0, "Validate = Off must not check ranges")
end

for _, case in {
    { "f32(0..0.1)", 0.1, 0.11 }, { "f32(0.7..1)", 0.7, 0.69 }, { "f32(-0.7..0)", -0.7, -0.71 },
    { "f16(0..0.3)", 0.3, 0.31 }, { "f16(0.1..1)", 0.1, 0.09 }, { "f16(0..0.00001)", 0.00001, 0.00002 },
} do
    for _, level in { "Basic", "Full" } do
        for _, shape in { "%s", "optional %s", "fixedarray<%s, 1>", "array<%s>", "struct { v: %s, s: string }", "(%s, string)", "(fixedarray<%s, 1>, string)", "map<u8, %s>" } do
            local net = pair(("option Validate = %s; option DecodeStruct = Table; event Value { From: Client, Call: SingleSync, Data: %s }"):format(level, shape:format(case[1])))
            local hits = 0
            net.server.Value.On(function() hits += 1 end)
            local function wrap(value)
                if shape:find("struct") then return { v = value, s = "x" } end
                return if shape:find("array") or shape:find("map") then { value } else value
            end
            net.client.Value.Fire(wrap(case[2]), "x")
            net.client.StepReplication()
            net.toServer(net.clientSent[1][1])
            assert(hits == 1, level .. " rejected its own limit: " .. shape:format(case[1]))
            assert(not pcall(net.client.Value.Fire, wrap(case[3]), "x"), level .. " sent out of range: " .. shape:format(case[1]))
        end
    end
end
print("PASS ranges: unchecked when Off, limits survive float rounding")

for _, level in { "Off", "Basic", "Full" } do
    local net = pair("option Validate = " .. level .. [[;
struct Row { id: u8, grid: fixedarray<u16, 3> }
event Mixed { Call: SingleSync, Max: 64, Data: (fixedarray<u8, 3>, string, fixedarray<bool, 9>, array<u8>, fixedarray<Row, 2>, u16) }
event After { Call: SingleSync, Data: string }
]])
    local rows = { { id = 1, grid = { 1, 2, 3 } }, { id = 2, grid = { 4, 5, 600 } } }
    local log
    local function mixed(a, text, flags, list, gotRows, last)
        log[#log + 1] = table.concat({ table.concat(a, ","), text, tostring(flags[1]) .. tostring(flags[9]), table.concat(list, ","), gotRows[2].id, gotRows[2].grid[3], last }, "|")
    end
    local function after(text) log[#log + 1] = text end
    net.server.Mixed.On(function(_, ...) mixed(...) end)
    net.server.After.On(function(_, text) after(text) end)
    net.client.Mixed.On(mixed)
    net.client.After.On(after)
    local flags = { true, false, false, false, false, false, false, false, true }
    local function send(api, method, ...)
        local args = { ... }
        for _ = 1, 2 do
            log = {}
            local function fire(event, ...)
                if args[1] then event[method](args[1], ...) else event[method](...) end
            end
            fire(api.Mixed, { 7, 8, 9 }, "hey", flags, { 4, 5 }, rows, 500)
            fire(api.After, "next")
        end
    end
    local function check(sent, receive, label)
        for _, message in sent do receive(message[1]) end
        table.clear(sent)
        local expected = "7,8,9|hey|truetrue|4,5|2|600|500 next"
        assert(table.concat(log, " ") == expected .. " " .. expected, label .. " " .. level .. ": " .. table.concat(log, " "))
    end
    send(net.client, "Fire"); net.client.StepReplication(); check(net.clientSent, net.toServer, "client Fire")
    send(net.server, "FireAll"); net.server.StepReplication(); check(net.serverSent, net.toClient, "FireAll")
    send(net.server, "Fire", peer); net.server.StepReplication(); check(net.serverSent, net.toClient, "server Fire")
end
print("PASS fixed arrays combined with variable-length data")

do
    local net = pair("event Value(u8 id, passthrough any extra);")
    local remote = net.clientRemotes.NetRay_RELIABLE
    local send = remote.FireServer
    remote.FireServer = function() error("tables cannot be cyclic") end
    net.client.Value.Fire(1, "lost")
    assert(not pcall(net.client.StepReplication))
    remote.FireServer = send
    net.client.StepReplication()
    assert(#net.clientSent == 0, "a failed batch must not be resent without its values")
    net.client.Value.Fire(2, "kept")
    net.client.StepReplication()
    local id, extra
    net.server.Value.On(function(_, a, b) id, extra = a, b end)
    net.toServer(table.unpack(net.clientSent[1], 1, net.clientSent[1].n))
    assert(id == 2 and extra == "kept")
end
print("PASS failed send does not corrupt the next batch")

for _, name in { "len", "create", "writeu8", "copy", "math", "error", "player", "players", "payload", "Players", "RELIABLE_CURSOR", "callback", "excludedPlayer" } do
    for _, dataType in { "u16", "array<u16>" } do
        local net = pair(("event Value(%s %s); function Echo(%s %s) -> (%s %s);"):format(dataType, name, dataType, name, dataType, name))
        local value = if dataType == "u16" then 7 else { 7 }
        local got = 0
        local function receive(result) got += if type(result) == "table" then result[1] else result end
        net.client.Value.On(receive)
        net.server.Value.On(function(_, result) receive(result) end)
        net.client.Value.Fire(value)
        net.client.StepReplication()
        net.toServer(net.clientSent[1][1])
        net.server.Value.Fire(peer, value)
        net.server.Value.FireList({ peer }, value)
        net.server.Value.FireAll(value)
        net.server.StepReplication()
        for _, message in net.serverSent do net.toClient(message[1]) end
        assert(got == 28, name .. " " .. got)
    end
end
print("PASS parameter names cannot shadow generated code")

local function reject(schema, expected)
    local ok, err = pcall(Compiler.compile, schema)
    assert(not ok, "Expected rejection: " .. schema)
    assert(string.find(tostring(err), expected, 1, true), tostring(err))
end
reject("option Validat = Full;", "Unknown option 'Validat'. Did you mean 'Validate'?")
reject("option Banana = 1;", "Unknown option 'Banana'.")
reject("struct A { x: u8, x: u16 }", "A has duplicate field 'x'")
reject("event E { Data: struct { x: u8, x: u8 } }", "duplicate field 'x'")
reject("enum K = { A, A }", "K has duplicate value 'A'")
reject("event E(enum { A, A } k);", "duplicate value 'A'")
reject("set S { A, A }", "S has duplicate value 'A'")
reject('enum K = "kind" { A { x: u8 }, A { y: u8 } }', "K has duplicate variant 'A'")
reject('enum K = "kind" { A { kind: u8 } }', "clashes with the enum's tag field")
reject("event E(u8(5..1) a);", "reversed range")
reject("event E(array<u8(0..300)> a);", "does not fit in u8")
reject("event E(i8(0..1.5) a);", "whole-number")
reject("event E(string(..1.5) a);", "whole-number")
reject("struct A { next: optional A } event E(A a);", "Type 'A' contains itself")
reject("struct A { b: array<B> } struct B { a: A }", "recursive types are not supported")
reject('enum T = "kind" { Leaf { v: u8 }, Node { left: T } }', "Type 'T' contains itself")
reject("struct Vector { x: f32 }", "already a built-in type at 1:8")
reject("event coroutine_start();", "Event name 'coroutine_start' contains the banned word 'coroutine'. Please rename it.")
reject("struct S { coroutine: u8 }", "Field name 'coroutine'")
reject('option remote_scope = "coroutine";', "Remote scope name")
Compiler.compile("option validate = full; struct P { x: f32 } event E(P a, P b, array<P> c, f32(-1.5..2.5) d, vector(0..1.5) e);")
print("PASS schema mistakes are compile errors")

do
    local out = Compiler.compile("event Value(u8 value);")
    assert(not string.find(out.server .. out.client, "_SKIP", 1, true))
    assert(not string.find(out.server .. out.client, "Skip_", 1, true))
    assert(not string.find(out.client, "Encode_", 1, true))
end
print("PASS no dead generated code")

-- Per-player limits and histories are weak tables, so the runtime must hold each player until they leave.
do
    local _, _, _, services = loadRuntime(Compiler.compile("event Ping { From: Client, Rate: 1, Burst: 1 }").server)
    local probe = setmetatable({}, { __mode = "k" })
    local function remaining()
        for _ = 1, 1000 do
            local garbage = {}
            for index = 1, 5000 do garbage[index] = {} end
        end
        local count = 0
        for _ in probe do count += 1 end
        return count
    end
    local function join()
        local player = {}
        probe[player] = true
        services.Players.PlayerAdded.callback(player)
    end
    for _ = 1, 20 do join() end
    assert(remaining() == 20, "a connected player's state was collected")
    for player in table.clone(probe) do services.Players.PlayerRemoving.callback(player) end
    assert(remaining() < 5, "players who left are still held")
    print("PASS connected players keep their limits")
end
