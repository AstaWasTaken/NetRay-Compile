local Compiler = require("../src/Compiler")
local loadRuntime = require("./RuntimeHarness")

local function equal(actual, expected)
    if type(expected) ~= "table" then assert(actual == expected); return end
    assert(type(actual) == "table")
    for key, value in expected do equal(actual[key], value) end
    for key in actual do assert(expected[key] ~= nil) end
end

local function runtime(schema)
    local compiled = Compiler.compile(schema)
    local client, _, sent = loadRuntime(compiled.client)
    local server, remotes, _, _, warnings = loadRuntime(compiled.server)
    local received, result = 0, nil
    server.Value.On(function(_, value) received += 1; result = value end)
    local function roundTrip(value)
        table.clear(sent)
        client.Value.Fire(value)
        client.StepReplication()
        assert(#sent == 1)
        local before, beforeWarnings = received, #warnings
        remotes.NetRay_RELIABLE.OnServerEvent.callback("player", sent[1][1])
        assert(received == before + 1 and #warnings == beforeWarnings)
        equal(result, value)
        return sent[1][1]
    end
    return roundTrip, remotes.NetRay_RELIABLE.OnServerEvent.callback, function() return received end
end

for _, level in {"Off", "Basic", "Full"} do
    local prefix = "option Validate = " .. level .. "; option DecodeStruct = Table; "
    local roundTrip, receive, calls = runtime(prefix .. "event Value { From: Client, Call: SingleSync, Data: array<bool> }")
    for pattern = 0, 255 do
        local value = {}
        for bit = 0, 7 do value[bit + 1] = bit32.band(pattern, 2 ^ bit) ~= 0 end
        local wire = roundTrip(value)
        assert(buffer.tostring(wire) == string.char(1, 8, pattern), "Boolean bit order changed")
    end
    for length = 0, 33 do
        for _, fill in {true, false} do
            local value = table.create(length, fill)
            local wire = roundTrip(value)
            local fullBytes = length // 8
            local expected = string.char(1, length) .. string.rep(fill and string.char(255) or string.char(0), fullBytes)
            if length % 8 ~= 0 then expected ..= string.char(fill and (2 ^ (length % 8) - 1) or 0) end
            assert(buffer.tostring(wire) == expected, "partial byte or reused arena contains stale bits")
            local before = calls()
            for cut = 0, buffer.len(wire) - 1 do
                local truncated = buffer.create(cut)
                buffer.copy(truncated, 0, wire, 0, cut)
                receive("player", truncated)
                assert(calls() == before, "truncated Boolean array reached callback")
            end
        end
    end
    for _, dataType in {"optional array<bool>", "fixedarray<bool, 9>", "array<fixedarray<bool, 9>>"} do
        local test = runtime(prefix .. "event Value { From: Client, Call: SingleSync, Data: " .. dataType .. " }")
        local bits = {true, false, true, false, false, false, false, true, true}
        test(dataType == "array<fixedarray<bool, 9>>" and {bits, bits} or bits)
    end
    local rows = runtime(prefix .. [[
struct Row { id: u8, weight: f32(0..10), flags: fixedarray<bool, 9> }
event Value { From: Client, Call: SingleSync, Data: array<Row> }
]])
    rows({{id = 255, weight = 1.5, flags = table.create(9, true)}, {id = 0, weight = 10, flags = table.create(9, false)}})
    local numbers, read, count = runtime(prefix .. [[
struct Numeric { id: u8, weight: f32(0..10) }
event Value { From: Client, Call: SingleSync, Data: array<Numeric> }
]])
    local valid = numbers({{id = 7, weight = 2.5}})
    for _, bad in {-1, 11, 0 / 0} do
        local wire = buffer.fromstring(buffer.tostring(valid))
        buffer.writef32(wire, 3, bad)
        local before = count()
        read("player", wire)
        assert(count() == before + (if level == "Off" then 1 else 0), "fixed struct numeric bounds " .. level)
    end
end
print("PASS Boolean wire compatibility, all byte patterns, tails, fixed/nested arrays and numeric struct bounds")

local output = Compiler.compile([[
option MaxDecodeWork = 7;
event Value { From: Client, Call: SingleSync, Data: array<fixedarray<u16, 3>> }
]])
local client, _, packets = loadRuntime(output.client)
local server, remotes, _, _, warnings = loadRuntime(output.server)
local called = false
server.Value.On(function() called = true end)
client.Value.Fire({{1, 2, 3}, {4, 5, 6}})
client.StepReplication()
remotes.NetRay_RELIABLE.OnServerEvent.callback("player", packets[1][1])
assert(not called and #warnings == 1, "fixed array fast path bypassed nested decode budget")
print("PASS nested fixed-array decode budget")
