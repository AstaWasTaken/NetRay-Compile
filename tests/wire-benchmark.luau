-- Prints packet sizes before and after zstd, and CPU time, for game-like data that changes every frame.
-- Roblox's own framing and compression differ, so use Benchmark/ in Studio for real network KB/s.
local roblox = require("@lune/roblox")
local serde = require("@lune/serde")
local Compiler = require("../src/Compiler")
local loadRuntime = require("./RuntimeHarness")

local CFrame, Vector3 = roblox.CFrame, roblox.Vector3
local FRAMES, TIMING_FRAMES = 60, 600

local function walk(id, frame)
    local angle = id * 0.7 + frame * 0.03
    return Vector3.new(id * 11 + math.cos(angle) * 40, 5 + math.abs(math.sin(frame * 0.2 + id)) * 3, math.sin(angle) * 40), angle
end
local function pose(id, frame)
    local position, angle = walk(id, frame)
    return CFrame.new(position) * CFrame.fromOrientation(0, math.atan2(math.sin(angle), math.cos(angle)), 0)
end
local function stats(id, frame)
    return id, 100 - (id * 7 + frame // 3) % 100, (id * 31 + frame) % 250, (id * 1313 + frame * 5) % 60000
end

local cases = {
    { "Movement, cframe", "u16 id, cframe pose", 40, function(fire, id, frame) fire(id, pose(id, frame)) end },
    { "Movement, cframe<f32, f16>", "u16 id, cframe<f32, f16> pose", 40, function(fire, id, frame) fire(id, pose(id, frame)) end },
    { "Movement, cframe<f32, i16>", "u16 id, cframe<f32, i16> pose", 40, function(fire, id, frame) fire(id, pose(id, frame)) end },
    { "Stats, plain u32", "u32 id, u32 health, u32 ammo, u32 score", 40, function(fire, id, frame) fire(stats(id, frame)) end },
    { "Stats, u32 with ranges", "u32(0..200) id, u32(0..100) health, u32(0..250) ammo, u32(0..60000) score", 40, function(fire, id, frame) fire(stats(id, frame)) end },
    { "Flags, 6 bool + 2 optional", "u8 id, bool a, bool b, bool c, bool d, bool e, bool f, optional u8 g, optional u8 h", 40, function(fire, id, frame)
        local bits = id * 37 + frame // 4
        fire(id, bits % 2 == 0, bits % 3 == 0, bits % 5 == 0, bits % 7 == 0, id % 2 == 0, true, if bits % 4 == 0 then id else nil, nil)
    end },
}

local function run(schema, count, send)
    local output = Compiler.compile(schema)
    local client, _, sent = loadRuntime(output.client)
    local server, remotes = loadRuntime(output.server)
    local received = 0
    server.Value.On(function() received += 1 end)
    local fire, receive = client.Value.Fire, remotes.NetRay_RELIABLE.OnServerEvent.callback
    local raw, compressed = 0, 0
    for frame = 1, FRAMES do
        for id = 1, count do send(fire, id, frame) end
        client.StepReplication()
    end
    for _, packet in sent do
        raw += buffer.len(packet[1])
        compressed += #serde.compress("zstd", buffer.tostring(packet[1]), 3)
    end

    -- Includes building the test data, which is the same for every compiler version.
    local bestSend, bestReceive = math.huge, math.huge
    for _ = 1, 5 do
        table.clear(sent)
        local start = os.clock()
        for frame = 1, TIMING_FRAMES do
            for id = 1, count do send(fire, id, frame) end
            client.StepReplication()
        end
        bestSend = math.min(bestSend, os.clock() - start)
        received = 0
        start = os.clock()
        for _, packet in sent do receive("player", packet[1]) end
        bestReceive = math.min(bestReceive, os.clock() - start)
        assert(received == TIMING_FRAMES * count, "benchmark lost messages")
    end
    local messages, timed = FRAMES * count, TIMING_FRAMES * count
    return raw / messages, compressed / messages, bestSend / timed * 1e6, bestReceive / timed * 1e6
end

print(("%-30s %10s %10s %10s %10s"):format("Per message", "raw B", "zstd B", "send us", "receive us"))
for _, case in cases do
    print(("%-30s %10.2f %10.2f %10.3f %10.3f"):format(case[1], run("event reliable Value(" .. case[2] .. ");", case[3], case[4])))
end
