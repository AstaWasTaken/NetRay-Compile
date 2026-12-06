local Compiler = require("../src/Compiler")
local loadRuntime = require("./RuntimeHarness")

local function player()
    return { IsA = function(_, name) return name == "Player" end }
end
local function start(schema, players)
    local output = Compiler.compile(schema)
    local server, _, sent, services = loadRuntime(output.server, nil, { players = players, typeof = function(value)
        return if type(value) == "table" and value.IsA then "Instance" else typeof(value)
    end })
    local clients = {}
    for index, target in players do
        local net, remotes = loadRuntime(output.client)
        clients[index] = { net = net, remotes = remotes, player = target }
    end
    local function deliver()
        for _, packet in sent do
            for _, client in clients do
                if packet.target == nil or packet.target == client.player then
                    client.remotes["NetRay_" .. packet.channel].OnClientEvent.callback(table.unpack(packet, 1, packet.n))
                end
            end
        end
        table.clear(sent)
    end
    return server, sent, clients, deliver, services
end

local a, b, c = player(), player(), player()

for _, channel in { "reliable", "unreliable" } do
    local server, sent, clients, deliver, services = start(
        ("event %s One(u8 value); event %s Two(u8 value);"):format(channel, channel), { a, b })

    for value = 1, 50 do
        server.One.FireAll(value)
        server.Two.Fire(a, value)
    end
    assert(#sent == 0, "server sends must wait for the flush")
    server.StepReplication()
    assert(#sent == 2, "mixing Fire and FireAll must not split batches")
    assert(buffer.len(sent[1][1]) == 53 and buffer.len(sent[2][1]) == 53, "broadcast and targeted batches must both group IDs")
    table.clear(sent)

    local values = {}
    clients[1].net.One.On(function(value) values[#values + 1] = value end)
    server.One.FireAll(1)
    server.One.Fire(a, 2)
    server.One.FireAll(3)
    server.One.Fire(a, 4)
    server.StepReplication()
    deliver()
    assert(table.concat(values, ",") == "1,2,3,4", "one event must keep its order across Fire and FireAll")

    -- A player leaving with queued messages must not leave the event marked as pending.
    local getSize = if channel == "reliable" then server.Stats.GetReliableQueueSize else server.Stats.GetUnreliableQueueSize
    server.One.Fire(a, 1)
    assert(getSize() == 1, "targeted messages must count as queued")
    services.Players.PlayerRemoving.callback(a)
    assert(getSize() == 0, "a removed player's messages must not stay queued")
    server.One.FireAll(1)
    server.One.FireAll(2)
    server.One.FireAll(3)
    server.StepReplication()
    assert(#sent == 1, "a removed player must not split later broadcasts")
end
print("PASS mixed Fire and FireAll batching, grouping and same-event order")

do
    local server, sent, clients, deliver = start("event unreliable Move(u32 id, u32 x, u32 y);", { a, b })
    local count, sum = 0, 0
    clients[1].net.Move.On(function(id) count += 1; sum += id end)
    for id = 1, 200 do server.Move.FireList({ a, b }, id, 1, 2) end
    server.StepReplication()
    assert(#sent == 6, "200 13-byte messages need three packets per player")
    for _, packet in sent do assert(buffer.len(packet[1]) <= 900, "unreliable packet over the limit") end
    deliver()
    assert(count == 200 and sum == 20100, "split unreliable batches lost messages")
end
print("PASS unreliable targeted batches split per player")

-- Costs measured through UnreliableRemoteEvent in Studio: 1 byte per empty slot, 2 + length per string.
do
    local server, sent, clients, deliver = start("event unreliable Plain(u16 value); event unreliable Ref(u16 value, passthrough any extra);", { a })
    local count = 0
    clients[1].net.Plain.On(function() count += 1 end)
    clients[1].net.Ref.On(function(_, extra) count += 1; assert(extra ~= nil, "passthrough value lost") end)
    for index = 1, 300 do
        server.Plain.Fire(a, index)
        server.Ref.FireAll(index, "0123456789")
    end
    server.Ref.Fire(a, 1, {})
    server.Ref.Fire(a, 2, {})
    server.StepReplication()
    for _, packet in sent do
        assert(packet.n == 2, "only the buffer and one value list belong on the wire")
        local bytes, values, tables = buffer.len(packet[1]), 0, 0
        for index = 1, #packet[2] do
            local value = packet[2][index]
            values += if value ~= nil then 1 else 0
            tables += if type(value) == "table" then 1 else 0
            bytes += if type(value) == "string" then #value + 2 else 1
        end
        assert(bytes <= 950, "unreliable packet over Roblox's limit: " .. bytes)
        assert(tables == 0 or values == 1, "a table must travel alone")
    end
    deliver()
    assert(count == 602, "lost unreliable messages")
end
print("PASS unreliable batches count passthrough values")

-- Random sends: every player must receive each event's messages completely and in call order.
for _, options in { "", "option MaxBatchMessages = 3; ", "option MaxBatchBytes = 40; option MaxUnreliableBytes = 20; " } do
    for _, compression in { "", "Compression: Repeat, ", "Compression: Fields, " } do
        math.randomseed(7)
        local players = { a, b, c }
        local server, _, clients, deliver = start(options .. [[
            event Plain { From: Server, Data: (u16, string<6>) }
            event Packed { From: Server, ]] .. compression .. [[Data: (u16, u8) }
            event Empty { From: Server }
            event reliable Ref(u16 value, passthrough any extra);
            event unreliable Fast(u16 value);
            event unreliable FastRef(u16 value, passthrough any extra, passthrough any more);
        ]], players)
        local names = { "Plain", "Packed", "Empty", "Ref", "Fast", "FastRef" }
        local expected, received = {}, {}
        for index, client in clients do
            expected[index], received[index] = {}, {}
            for _, name in names do
                expected[index][name], received[index][name] = {}, {}
                local log = received[index][name]
                client.net[name].On(function(...)
                    local parts = table.pack(...)
                    for part = 1, parts.n do parts[part] = tostring(parts[part]) end
                    log[#log + 1] = table.concat(parts, "/")
                end)
            end
        end
        for step = 1, 1500 do
            local name = names[math.random(#names)]
            local value = math.random(1, 3)
            local args = if name == "Plain" then { value, string.rep("x", value) }
                elseif name == "Packed" then { value, 9 }
                elseif name == "Empty" then {}
                elseif name == "Ref" then { step, "r" .. step }
                elseif name == "Fast" then { step }
                else { step, "f" .. step, value }
            local api, log = server[name], table.concat(args, "/")
            local targets
            local method = math.random(4)
            if method == 1 then
                targets = { true, true, true }
                api.FireAll(table.unpack(args))
            elseif method == 2 then
                local index = math.random(3)
                targets = { index == 1, index == 2, index == 3 }
                api.Fire(players[index], table.unpack(args))
            elseif method == 3 then
                targets = { true, false, true }
                api.FireList({ a, c }, table.unpack(args))
            else
                local index = math.random(3)
                targets = { index ~= 1, index ~= 2, index ~= 3 }
                api.FireExcept(players[index], table.unpack(args))
            end
            for index, included in targets do
                if included then table.insert(expected[index][name], log) end
            end
            if math.random(20) == 1 then server.StepReplication(); deliver() end
        end
        server.StepReplication()
        deliver()
        for index in clients do
            for _, name in names do
                assert(table.concat(expected[index][name], " ") == table.concat(received[index][name], " "),
                    ("%s differs for player %d (%s%s)"):format(name, index, options, compression))
            end
        end
    end
end
print("PASS random sends keep every message and per-event order")
