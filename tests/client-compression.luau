local Compiler = require("../src/Compiler")
local loadRuntime = require("./RuntimeHarness")

local function compile(options)
    return Compiler.compile((options or "") .. [[
event State { From: Both, Call: SingleSync, Compression: Fields, Data: (u32, u32, u32) }
event Label { From: Client, Call: SingleSync, Compression: Repeat, Data: string }
event Plain { From: Client, Call: SingleSync, Data: u8 }
]])
end

local output = compile()
local server, remotes, _, _, warnings = loadRuntime(output.server)
local clientA, _, packetsA = loadRuntime(output.client)
local clientB, _, packetsB = loadRuntime(output.client)
assert(#packetsA == 1 and packetsA[1].n == 0, "a loaded client must announce itself")
table.clear(packetsA)
table.clear(packetsB)
local received = {}
server.State.On(function(player, a, b, c) received[#received + 1] = {player, a, b, c} end)
server.Label.On(function(player, text) received[#received + 1] = {player, text} end)
server.Plain.On(function(player, value) received[#received + 1] = {player, value} end)
local receive = remotes.NetRay_RELIABLE.OnServerEvent.callback

for client, base in { [clientA] = 10, [clientB] = 20 } do
    client.State.Fire(base, 2, 3)
    client.State.Fire(base, 2, 3)
    client.State.Fire(base, 9, 3)
    client.Label.Fire("first")
    client.Plain.Fire(42)
    client.Label.Fire("first")
    client.StepReplication()
end
assert(buffer.readu8(packetsA[1][1], 15) == 1, "second record should use repeat mode")
assert(buffer.readu8(packetsA[1][1], 17) == 2, "third record should use field mask")
receive("A", packetsA[1][1])
receive("B", packetsB[1][1])
for index, player in {"A", "B"} do
    local base, start = index * 10, (index - 1) * 6
    for record = start + 1, start + 6 do assert(received[record][1] == player) end
    assert(received[start + 1][2] == base and received[start + 2][2] == base)
    assert(received[start + 3][2] == base and received[start + 3][3] == 9)
    assert(received[start + 4][2] == "first" and received[start + 5][2] == 42 and received[start + 6][2] == "first")
end
assert(#warnings == 0)
print("PASS client repeat/field masks, mixed records and isolated players")

-- Dropping an entire batch must not affect the next admitted batch.
local bounded = compile("option ReceiveCallsPerSecond = 1; option ReceiveCallBurst = 1;")
local now = 0
local boundedServer, boundedRemotes, _, _, boundedWarnings = loadRuntime(bounded.server, nil, {clock = function() return now end})
local boundedClient, _, boundedPackets = loadRuntime(bounded.client)
table.clear(boundedPackets)
local values = {}
boundedServer.State.On(function(_, value) values[#values + 1] = value end)
for sequence = 1, 3 do
    boundedClient.State.Fire(sequence, 0, 0)
    boundedClient.State.Fire(sequence, 0, 0)
    boundedClient.StepReplication()
    if sequence == 3 then now = 1 end
    boundedRemotes.NetRay_RELIABLE.OnServerEvent.callback("A", boundedPackets[sequence][1])
end
assert(table.concat(values, ",") == "1,1,3,3" and #boundedWarnings == 0)
print("PASS compressed stream recovery after packet admission drop")

local limited = Compiler.compile([[
event State { From: Client, Call: SingleSync, Rate: 1, Burst: 1, Compression: Repeat, Data: u32 }
event Plain { From: Client, Call: SingleSync, Data: u8 }
]])
local limitedServer, limitedRemotes, _, _, limitedWarnings = loadRuntime(limited.server, nil, {clock = function() return 0 end})
local limitedClient, _, limitedPackets = loadRuntime(limited.client)
local hits, marker = 0, nil
limitedServer.State.On(function() hits += 1 end)
limitedServer.Plain.On(function(_, value) marker = value end)
limitedClient.State.Fire(1)
limitedClient.State.Fire(2)
limitedClient.State.Fire(2)
limitedClient.Plain.Fire(7)
limitedClient.StepReplication()
limitedRemotes.NetRay_RELIABLE.OnServerEvent.callback("A", limitedPackets[1][1])
assert(hits == 1 and marker == 7 and #limitedWarnings == 0, "event rate rejection broke subsequent decoding")
print("PASS compressed event rate drops preserve later records")

local capped = compile("option MaxBatchBytes = 20; option MaxBatchMessages = 2;")
local cappedClient, _, cappedPackets = loadRuntime(capped.client)
local cappedServer, cappedRemotes, _, _, cappedWarnings = loadRuntime(capped.server)
table.clear(cappedPackets)
local count = 0
cappedServer.State.On(function() count += 1 end)
for i = 1, 20 do cappedClient.State.Fire(i, i, i) end
cappedClient.StepReplication()
for _, packet in cappedPackets do
    assert(buffer.len(packet[1]) <= 20, "compression exceeded configured byte cap")
    cappedRemotes.NetRay_RELIABLE.OnServerEvent.callback("A", packet[1])
end
assert(count == 20 and #cappedWarnings == 0)
print("PASS explicit compressed batch limits")

-- A malformed repeat without a baseline is rejected, then the next batch recovers.
receive("A", buffer.fromstring(string.char(1, 1)))
local before = #received
receive("A", packetsA[1][1])
assert(#received == before + 6 and #warnings == 1)
print("PASS malformed compression rejection and next-batch recovery")
