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
