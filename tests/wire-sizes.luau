local roblox = require("@lune/roblox")
local Compiler = require("../src/Compiler")
local loadRuntime = require("./RuntimeHarness")

-- Sends one value from client to server and returns its body size and the decoded value.
local function trip(level, dataType, value)
    local output = Compiler.compile(("option Validate = %s; event reliable Value(%s value);"):format(level, dataType))
    local client, _, sent = loadRuntime(output.client)
    local server, remotes, _, _, warnings = loadRuntime(output.server)
    local result
    server.Value.On(function(_, decoded) result = decoded end)
    client.Value.Fire(value)
    client.StepReplication()
    remotes.NetRay_RELIABLE.OnServerEvent.callback({}, table.unpack(sent[1], 1, sent[1].n))
    assert(#warnings == 0, dataType .. ": " .. tostring(warnings[1] and warnings[1][1]))
    return buffer.len(sent[1][1]) - 1, result
end

for _, level in { "Off", "Basic", "Full" } do
    for _, case in {
        { "u32(0..100)", 1, { 0, 57, 100 } },
        { "i32(0..255)", 1, { 0, 255 } },
        { "i16(-100..100)", 1, { -100, 0, 100 } },
        { "u32(..255)", 1, { 0, 255 } },
        { "u32(0..256)", 2, { 0, 256 } },
        { "i32(-129..0)", 2, { -129, 0 } },
        { "u32(0..65536)", 4, { 0, 65536 } },
        { "i32(..100)", 4, { -2147483648, 100 } },
        { "u32(5..)", 4, { 5, 4294967295 } },
        { "u32", 4, { 4294967295 } },
    } do
        for _, value in case[3] do
            local bytes, decoded = trip(level, case[1], value)
            assert(bytes == case[2] and decoded == value, ("%s %s: %d bytes, %s"):format(level, case[1], bytes, tostring(decoded)))
        end
    end
    -- Inside containers, with a one-byte count for the bounded array.
    local bytes, list = trip(level, "array<u32(0..100), 8>", { 1, 50, 100 })
    assert(bytes == 4 and table.concat(list, ",") == "1,50,100", level .. " narrowed array")
    local _, map = trip(level, "map<u32(0..9), i32(-5..5), 4>", { [3] = -5, [9] = 5 })
    assert(map[3] == -5 and map[9] == 5, level .. " narrowed map")
    if level ~= "Off" then
        assert(not pcall(trip, level, "u32(0..100)", 101), level .. " must reject values outside the declared range")
        assert(not pcall(trip, level, "u32(0..100)", 300), level .. " must reject values that would wrap")
    end
end
local types = Compiler.compile("struct Row { id: u32(0..100) } event reliable Value(Row row, i32(0..9) count);").types
assert(types:find("id: u32", 1, true) and types:find("count: i32", 1, true), "narrowing must keep the declared Luau types")
print("PASS ranges choose the integer size")

local function angleBetween(a, b)
    local dot = a.LookVector:Dot(b.LookVector) + a.UpVector:Dot(b.UpVector) + a.RightVector:Dot(b.RightVector)
    return math.deg(math.acos(math.clamp((dot - 1) / 2, -1, 1)))
end
for _, level in { "Off", "Basic", "Full" } do
    for _, case in {
        { "cframe<f32, i8>", 15, 2 }, { "cframe<f32, u8>", 15, 2 },
        { "cframe<f32, i16>", 18, 0.05 }, { "cframe<f32, u16>", 18, 0.05 },
        { "cframe<f32, i32>", 24, 0.05 }, { "cframe<f32, u32>", 24, 0.05 },
        { "cframe<i16>", 12, 0.05 }, { "cframe<i16(0..100)>", 9, 0.05 }, { "cframe<f32(0..100)>", 24, 0.05 },
    } do
        for _, yaw in { -math.pi, -1.5, -0.001, 0, 0.5, 1.5, 3.1, math.pi } do
            for _, pitch in { -1.2, 0, 0.7 } do
                for _, roll in { -math.pi, 0, 2.5 } do
                    local sent = roblox.CFrame.new(10, 20, 30) * roblox.CFrame.fromOrientation(pitch, yaw, roll)
                    local bytes, decoded = trip(level, case[1], sent)
                    assert(bytes == case[2], case[1] .. " size " .. bytes)
                    assert((decoded.Position - sent.Position).Magnitude < 0.001, case[1] .. " position")
                    local difference = angleBetween(sent, decoded)
                    assert(difference < case[3], ("%s rotation is off by %.3f degrees"):format(case[1], difference))
                end
            end
        end
    end
end
local ok, message = pcall(Compiler.compile, "event reliable Value(cframe<f32, i16(-3..3)> value);")
assert(not ok and tostring(message):find("cannot limit an integer rotation", 1, true), tostring(message))
print("PASS integer CFrame rotation keeps its angle")

-- Booleans and optional tags share flag bytes.
local function equal(a, b, path)
    assert(type(a) == type(b), path .. " type")
    if type(a) ~= "table" then return assert(a == b, ("%s: %s ~= %s"):format(path, tostring(a), tostring(b))) end
    for key, value in a do equal(value, b[key], path .. "." .. tostring(key)) end
    for key in b do assert(a[key] ~= nil, path .. "." .. tostring(key) .. " is extra") end
end
local FLAG_SCHEMA = [[
option Validate = %s;
option DecodeStruct = %s;
struct Inner { on: bool, level: optional u8, id: u8 }
struct Outer { live: bool, inner: Inner, other: Inner, name: optional string<20> }
event reliable Plain(u8 id, bool a, bool b, bool c);
event reliable OnlyBools(bool a, bool b);
event reliable One(u8 id, bool a);
event reliable Nine(bool a, bool b, bool c, bool d, bool e, bool f, bool g, bool h, bool i);
event reliable Nested(Outer first, array<Inner, 4> list, Inner last, optional Inner maybe, bool flag);
event reliable Frame(cframe pose, bool a, bool b);
event Compressed { From: Both, Call: ManySync, Compression: Repeat, Data: (u8, bool, bool) }
event Fields { From: Both, Call: ManySync, Compression: Fields, Data: (u8, bool, bool) }
event KeyedFrame { From: Both, Call: ManySync, Compression: Keyed, Data: (u8, cframe<f32, i16>, u8[3]) }
event KeyedVector { From: Both, Call: ManySync, Compression: Keyed, Data: (i16(-100..100), vector<i16>, bool) }
event Limited { From: Client, Call: ManySync, Rate: 1, Burst: 1, Data: (bool, optional u8, Inner) }
event LimitedFixed { From: Client, Call: ManySync, Rate: 1, Burst: 1, Data: (u8, bool, bool) }
function Ask(bool a, optional u16 b, bool c) -> (bool x, optional string<9> y, bool z);
]]
local function inner(on, level, id) return { on = on, level = level, id = id } end
for _, level in { "Off", "Basic", "Full" } do
    for _, mode in { "Locals", "Table" } do
        local output = Compiler.compile(FLAG_SCHEMA:format(level, mode))
        local player = { IsA = function(_, name) return name == "Player" end }
        local options = { players = { player }, typeof = function(value)
            if value == player then return "Instance" end
            return typeof(value)
        end }
        local client, clientRemotes, up, _, clientWarnings = loadRuntime(output.client, nil, options)
        local server, serverRemotes, down, _, serverWarnings = loadRuntime(output.server, nil, options)
        local received = {}
        local events = { "Plain", "OnlyBools", "One", "Nine", "Nested", "Frame", "Compressed", "Fields", "KeyedFrame", "KeyedVector" }
        for _, name in events do
            server[name].On(function(_, ...) received[#received + 1] = table.pack(...) end)
            client[name].On(function(...) received[#received + 1] = table.pack(...) end)
        end
        -- Every way to send must produce the same values; returns the client's body size.
        local function check(name, expected, ...)
            table.clear(up); table.clear(down); table.clear(received)
            client[name].Fire(...); client[name].Fire(...)
            client.StepReplication()
            server[name].Fire(player, ...); server.StepReplication()
            server[name].FireAll(...); server.StepReplication()
            for _, packet in up do serverRemotes.NetRay_RELIABLE.OnServerEvent.callback(player, table.unpack(packet, 1, packet.n)) end
            for _, packet in down do clientRemotes.NetRay_RELIABLE.OnClientEvent.callback(table.unpack(packet, 1, packet.n)) end
            local label = ("%s %s %s"):format(level, mode, name)
            assert(#serverWarnings + #clientWarnings == 0, label .. " warned")
            assert(#received == 4, ("%s received %d"):format(label, #received))
            for _, values in received do values.n = nil; equal(expected, values, label) end
            table.clear(up); client[name].Fire(...); client.StepReplication()
            return buffer.len(up[1][1]) - 1
        end
        for bits = 0, 7 do
            local a, b, c = bits % 2 == 1, bits // 2 % 2 == 1, bits // 4 == 1
            assert(check("Plain", { 9, a, b, c }, 9, a, b, c) == 2, "three booleans share a byte")
            assert(check("OnlyBools", { a, b }, a, b) == 1, "two booleans share a byte")
            assert(check("One", { 9, a }, 9, a) == 2, "one boolean keeps its byte")
            check("Compressed", { 9, a, b }, 9, a, b)
            check("Fields", { 9, a, b }, 9, a, b)
            local x, y = if a then "hi" else nil, if b then 500 else nil
            clientRemotes.NetRay_FUNCTION.InvokeServer = function(_, ...) return serverRemotes.NetRay_FUNCTION.OnServerInvoke(player, ...) end
            server.Ask.On(function(_, p, q, r) assert(p == a and q == y and r == c); return c, x, a end)
            local p, q, r = client.Ask.Call(a, y, c)
            assert(p == c and q == x and r == a, level .. " function flags")
        end
        for position = 1, 9 do
            local values = {}
            for index = 1, 9 do values[index] = index == position end
            assert(check("Nine", values, table.unpack(values)) == 2, "nine booleans take two bytes")
        end
        local pose = roblox.CFrame.new(1, 2, 3)
        assert(check("Frame", { pose, false, true }, pose, false, true) == 25, "flags beside a cframe")
        for step = 1, 12 do
            local moved = roblox.CFrame.new(step // 3, 2, step // 2)
            check("KeyedFrame", { step % 2, moved, { 1, step // 4, 3 } }, step % 2, moved, { 1, step // 4, 3 })
            local point = roblox.Vector3.new(step // 3, -2, step // 2)
            check("KeyedVector", { step % 3 - 1, point, step % 4 == 1 }, step % 3 - 1, point, step % 4 == 1)
        end
        for bits = 0, 31 do
            local function bit(index) return bits // 2 ^ index % 2 == 1 end
            local first = { live = bit(0), inner = inner(bit(1), if bit(2) then 0 else nil, 1), other = inner(bit(3), if bit(4) then 7 else nil, 2), name = if bit(0) then "" else nil }
            local list = { inner(bit(2), if bit(3) then 4 else nil, 3), inner(not bit(2), nil, 4) }
            local last, maybe = inner(bit(4), nil, 5), if bit(1) then inner(bit(0), 8, 6) else nil
            local expected = if mode == "Table"
                then { first, list, last, maybe, bit(3) }
                else { first.live, first.inner, first.other, first.name, list, last.on, last.level, last.id, maybe, bit(3) }
            check("Nested", expected, first, list, last, maybe, bit(3))
        end
        -- Messages over the rate limit are skipped without losing the ones after them.
        table.clear(up); table.clear(received)
        local limited = 0
        server.Limited.On(function() limited += 1 end)
        server.LimitedFixed.On(function() limited += 1 end)
        for index = 1, 3 do
            client.Limited.Fire(true, if index == 2 then 5 else nil, inner(true, 3, 1))
            client.LimitedFixed.Fire(index, true, false)
        end
        client.One.Fire(4, true); client.StepReplication()
        serverRemotes.NetRay_RELIABLE.OnServerEvent.callback(player, up[1][1])
        assert(#up == 1 and limited == 2 and #received == 1 and received[1][1] == 4, level .. " skipping flags")
        if level ~= "Off" then
            table.clear(up); table.clear(received)
            client.Plain.Fire(9, true, true, true); client.StepReplication()
            local packet = up[1][1]
            buffer.writeu8(packet, 1, 8)
            pcall(serverRemotes.NetRay_RELIABLE.OnServerEvent.callback, player, packet)
            assert(#received == 0, level .. " must reject unused flag bits")
        end
        table.clear(up); table.clear(received)
        client.Nine.Fire(true, true, true, true, true, true, true, true, true); client.StepReplication()
        for length = 1, 2 do
            local cut = buffer.create(length)
            buffer.copy(cut, 0, up[1][1], 0, length)
            pcall(serverRemotes.NetRay_RELIABLE.OnServerEvent.callback, player, cut)
        end
        assert(#received == 0, level .. " must reject cut-off flags")
    end
end
print("PASS booleans and optional tags share flag bytes")
