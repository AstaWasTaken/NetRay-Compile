local Compiler = require("../src/Compiler")
local loadRuntime = require("./RuntimeHarness")
local luau = require("@lune/luau")

local function compile(schema)
    local output = Compiler.compile(schema)
    luau.load(output.server)
    luau.load(output.client)
    luau.load(output.types)
    return output
end

for _, level in { "Off", "Basic", "Full" } do
    for _, dataType in { "string(2..4)", "buffer(2..4)", "array<u8, 4>", "map<u8, u8, 4>" } do
        local output = compile("option Validate = " .. level .. "; event reliable Value(" .. dataType .. " value);")
        local client = loadRuntime(output.client)
        local tooLong = if string.sub(dataType, 1, 6) == "string" then "12345"
            elseif string.sub(dataType, 1, 6) == "buffer" then buffer.create(5)
            else { 1, 2, 3, 4, 5 }
        assert(not pcall(client.Value.Fire, tooLong), dataType .. " overflow " .. level)
        if string.sub(dataType, 1, 6) == "string" then
            assert(not pcall(client.Value.Fire, "x"), "minimum string length " .. level)
        end
    end
    local output = compile("option Validate = " .. level .. "; event reliable Value(f32(0..1) value);")
    local server, remotes = loadRuntime(output.server)
    local calls = 0
    server.Value.On(function() calls += 1 end)
    for _, value in { 0 / 0, -1, 2 } do
        local payload = buffer.create(5)
        buffer.writeu8(payload, 0, 1)
        buffer.writef32(payload, 1, value)
        remotes.NetRay_RELIABLE.OnServerEvent.callback({}, payload)
    end
    assert(calls == (if level == "Off" then 3 else 0), "bounded numeric reads " .. level)
    print("PASS codec validation", level)
end

local function roundTrip(dataType, value, expectedBytes)
    local output = compile("event reliable Value(" .. dataType .. " value);")
    local client, _, sent = loadRuntime(output.client)
    local server, remotes = loadRuntime(output.server)
    local received
    server.Value.On(function(_, decoded) received = decoded end)
    client.Value.Fire(value)
    client.StepReplication()
    if expectedBytes then assert(buffer.len(sent[1][1]) == expectedBytes, dataType .. " wire size " .. buffer.len(sent[1][1])) end
    remotes.NetRay_RELIABLE.OnServerEvent.callback({}, table.unpack(sent[1], 1, sent[1].n))
    if typeof(value) == "buffer" then
        assert(buffer.tostring(received) == buffer.tostring(value))
    elseif type(value) == "table" then
        for k, v in value do assert(received[k] == v, dataType) end
    else
        assert(received == value, dataType)
    end
end

roundTrip("string(300..555)", string.rep("x", 300), 302)
roundTrip("string(300..556)", string.rep("x", 300), 303)
roundTrip("string(3)", "abc", 4)
roundTrip("string(0)", "", 1)
roundTrip("buffer(3)", buffer.fromstring("abc"), 4)
roundTrip("buffer(300..555)", buffer.create(300), 302)
roundTrip("u8[300..555]", table.create(300, 7), 302)
roundTrip("u8[300..556]", table.create(300, 7), 303)
roundTrip("optional string(3)", "abc", 5)
roundTrip("optional buffer(3)", buffer.fromstring("abc"), 5)
roundTrip("array<string(3), 2>", { "abc", "def" }, 8)
roundTrip("map<u8, string(3), 2>", { [1] = "abc", [2] = "def" }, 10)
print("PASS exact and relative length prefixes")

for _, level in { "Off", "Basic", "Full" } do
    local output = compile("option Validate = " .. level .. "; event reliable Value(fixedarray<u8, 2> value);")
    local client = loadRuntime(output.client)
    assert(not pcall(client.Value.Fire, { 1, 2, 3 }), "fixedarray truncation " .. level)
end

for _, dataType in { "string(3)", "buffer(3)", "u8[300..555]", "optional string(3)", "array<string(3), 2>" } do
    local output = compile("event reliable Ignored(" .. dataType .. " value); event reliable Marker(u8 value);")
    local client, _, sent = loadRuntime(output.client)
    local server, remotes, _, _, warnings = loadRuntime(output.server)
    local value = if dataType == "buffer(3)" then buffer.fromstring("abc")
        elseif dataType == "u8[300..555]" then table.create(300, 7)
        elseif dataType == "array<string(3), 2>" then { "abc", "def" }
        else "abc"
    local marker
    server.Marker.On(function(_, v) marker = v end)
    client.Ignored.Fire(value)
    client.Marker.Fire(42)
    client.StepReplication()
    remotes.NetRay_RELIABLE.OnServerEvent.callback({}, table.unpack(sent[1], 1, sent[1].n))
    assert(marker == 42 and #warnings == 0, "skip layout " .. dataType)
end
print("PASS exact lengths in skip paths and fixedarray overflow")

for _, level in { "Off", "Basic", "Full" } do
    local output = compile("option MaxDecodeWork = 65535; option Validate = " .. level .. "; struct Empty {} event reliable Value(array<array<Empty>> value);")
    for _, listen in { false, true } do
        local server, remotes, _, _, warnings = loadRuntime(output.server)
        local calls = 0
        if listen then server.Value.On(function() calls += 1 end) end
        local payload = buffer.fromstring(string.char(1, 2, 128, 128, 2, 128, 128, 2))
        remotes.NetRay_RELIABLE.OnServerEvent.callback({}, payload)
        assert(calls == 0 and #warnings == 1, "nested collection work budget " .. level)
    end
end
print("PASS nested collection work budgets in decode and skip paths")

local half = compile("event reliable Value(f16 value);")
local halfClient, _, halfSent = loadRuntime(half.client)
for _, case in {
    { 0, 0 }, { -1 / math.huge, 32768 }, { 1, 15360 }, { -2, 49152 },
    { 2 ^ -24, 1 }, { 2 ^ -25, 0 }, { 3 * 2 ^ -25, 2 },
    { 2 ^ -14 - 2 ^ -25, 1024 }, { 1 + 2 ^ -11, 15360 },
    { 1 + 3 * 2 ^ -11, 15362 }, { 65504, 31743 }, { 65520, 31744 },
    { math.huge, 31744 }, { -math.huge, 64512 },
} do
    halfClient.Value.Fire(case[1]); halfClient.StepReplication()
    assert(buffer.readu16(halfSent[#halfSent][1], 1) == case[2], "half rounding " .. tostring(case[1]))
end
print("PASS half float nearest-even rounding and signed zero")

for _, level in { "Off", "Basic", "Full" } do
    local output = compile("option Validate = " .. level .. "; event reliable Value(vector<f32(0..1)> value);")
    local server, remotes, _, _, warnings = loadRuntime(output.server)
    local calls = 0
    server.Value.On(function() calls += 1 end)
    local payload = buffer.create(13)
    buffer.writeu8(payload, 0, 1)
    buffer.writef32(payload, 1, -1)
    remotes.NetRay_RELIABLE.OnServerEvent.callback({}, payload)
    local accepted = level == "Off"
    assert(calls == (if accepted then 1 else 0) and #warnings == (if accepted then 0 else 1), "vector component bounds " .. level)
end
print("PASS vector component decode bounds")

local roblox = require("@lune/roblox")
for _, level in { "Basic", "Full" } do
    for _, case in {
        { "vector<f32(0..1)>", roblox.Vector3.new(-1, 0, 0) },
        { "cframe<f32(0..1),f32>", roblox.CFrame.new(-1, 0, 0) },
        { "cframe<f32,f32(0..1)>", roblox.CFrame.fromOrientation(-0.5, 0, 0) },
    } do
        local output = compile("option Validate = " .. level .. "; event reliable Value(" .. case[1] .. " value);")
        local client = loadRuntime(output.client)
        assert(not pcall(client.Value.Fire, case[2]), "component encoding bounds " .. case[1])
    end
end
print("PASS vector and CFrame component encoding bounds")

local peer = { IsA = function(_, name) return name == "Player" end }
local peerOptions = { players = { peer }, typeof = function(value)
    return if value == peer then "Instance" else typeof(value)
end }
local mixed = compile([[
    event Packed { From: Server, Compression: Repeat, Data: (string(3), optional buffer(2), u16) }
    event Plain { From: Server, Data: u8 }
    event Delta { From: Server, Compression: Fields, Data: (u32, fixedarray<bool,9>, u16) }
]])
local mixServer, _, mixPackets = loadRuntime(mixed.server, nil, peerOptions)
local mixClient, mixRemote, _, _, mixWarnings = loadRuntime(mixed.client)
local mixSeen = {}
mixClient.Packed.On(function(text, bytes, number)
    mixSeen[#mixSeen + 1] = text .. (bytes and buffer.tostring(bytes) or "nil") .. number
end)
mixClient.Plain.On(function(n) mixSeen[#mixSeen + 1] = tostring(n) end)
mixClient.Delta.On(function(n, flags, suffix)
    assert(flags[1] and flags[9] and suffix == 7)
    mixSeen[#mixSeen + 1] = "delta" .. n
end)
for _ = 1, 2 do
    mixServer.Packed.Fire(peer, "abc", buffer.fromstring("de"), 5)
    mixServer.Plain.Fire(peer, 6)
    mixServer.Delta.Fire(peer, 100, { true, false, false, false, false, false, false, false, true }, 7)
    mixServer.Delta.Fire(peer, 101, { true, false, false, false, false, false, false, false, true }, 7)
    mixServer.Packed.Fire(peer, "xyz", nil, 8)
    mixServer.StepReplication()
end
for _, message in mixPackets do mixRemote.NetRay_RELIABLE.OnClientEvent.callback(message[1]) end
assert(#mixWarnings == 0)
assert(table.concat(mixSeen, ",") == "abcde5,6,delta100,delta101,xyznil8,abcde5,6,delta100,delta101,xyznil8")
print("PASS mixed compression canonical bodies, fields, and ordering")

local fs = require("@lune/fs")
local sourceCount = 0
local function parseSources(path)
    for _, name in fs.readDir(path) do
        local file = path .. "/" .. name
        if fs.isDir(file) then parseSources(file)
        elseif string.sub(name, -5) == ".luau" then
            luau.load(fs.readFile(file))
            sourceCount += 1
        end
    end
end
parseSources("src")
print("PASS source module syntax", sourceCount)

for _, fixture in {
    {"event Value { From: Server, Data: struct { values: array<u8> } }", {values = {7, 8}}},
    {"enum Choice { Items { values: array<u8> }, Empty } event Value { From: Server, Data: Choice }", {Type = "Items", values = {7, 8}}},
} do
    local output = compile(fixture[1])
    local sender, _, sent = loadRuntime(output.server)
    local receiver, remotes = loadRuntime(output.client)
    local received
    receiver.Value.On(function(value) received = value end)
    sender.Value.FireAll(fixture[2])
    sender.StepReplication()
    remotes.NetRay_RELIABLE.OnClientEvent.callback(sent[1][1])
    assert(received and received.values[2] == 8, "nested collection budget was not initialized")
end
print("PASS inline and tagged collection budget initialization")
