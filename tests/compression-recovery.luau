local Compiler = require("../src/Compiler")
local loadRuntime = require("./RuntimeHarness")

local output = Compiler.compile([[
event State { From: Server, Call: SingleSync, Compression: Fields, Data: (u32, u32, u32) }
event Label { From: Server, Call: SingleSync, Compression: Repeat, Data: string }
event Plain { From: Server, Call: SingleSync, Data: u8 }
]])

-- A server and one client joined by a connection the test controls. deliver() carries one round trip.
local function connect()
    local now = 0
    local player = { IsA = function(_, name) return name == "Player" end }
    local options = { players = { player }, clock = function() return now end, typeof = function(value)
        return if value == player then "Instance" else type(value)
    end }
    local server, serverRemotes, down, services = loadRuntime(output.server, nil, options)
    local client, clientRemotes, up, _, warnings = loadRuntime(output.client, nil, options)
    local link = { server = server, player = player, services = services, states = {}, labels = {}, plain = {}, warnings = warnings, down = down, up = up, remote = serverRemotes.NetRay_RELIABLE }
    client.State.On(function(a, b, c) link.states[#link.states + 1] = ("%d,%d,%d"):format(a, b, c) end)
    client.Label.On(function(text) link.labels[#link.labels + 1] = text end)
    client.Plain.On(function(value) link.plain[#link.plain + 1] = value end)
    function link.answer()
        for _, packet in up do serverRemotes.NetRay_RELIABLE.OnServerEvent.callback(player, table.unpack(packet, 1, packet.n)) end
        table.clear(up)
    end
    function link.deliver(change)
        server.StepReplication()
        for _, packet in down do
            local payload = if change then change(packet[1]) else packet[1]
            if payload then clientRemotes.NetRay_RELIABLE.OnClientEvent.callback(payload) end
        end
        table.clear(down)
        link.answer()
    end
    function link.wait(seconds) now += seconds end
    return link
end
local function lose() return nil end
local function truncate(payload)
    local result = buffer.create(buffer.len(payload) - 1)
    buffer.copy(result, 0, payload, 0, buffer.len(result))
    return result
end

local function check(link, name)
    table.clear(link.states); table.clear(link.labels)
    -- Deltas against missed values may be skipped but must never produce values that were not sent.
    for step = 1, 5 do
        link.server.State.FireAll(step, 9, 3); link.server.Label.FireAll("two"); link.server.Plain.FireAll(step)
        link.deliver()
        link.wait(0.5)
    end
    for _, state in link.states do assert(state:find(",9,3", 1, true), name .. " led to wrong values: " .. state) end
    for _, label in link.labels do assert(label == "two", name .. " led to an old label") end
    assert(link.states[#link.states] == "5,9,3" and link.labels[#link.labels] == "two", name .. " was never recovered from")
    assert(link.plain[#link.plain] == 5, name .. " blocked other events")
    -- Recovered streams go back to sending only what changed, once the shared history may restart.
    link.wait(5)
    link.server.State.FireAll(5, 9, 3); link.deliver()
    link.server.State.FireAll(6, 9, 3); link.server.StepReplication()
    assert(buffer.len(link.down[1][1]) == 7, name .. " left compression off")
end

-- Roblox drops events once its queue is full, until the client starts listening.
local link = connect()
local ready = table.clone(link.up)
table.clear(link.up)
link.server.State.FireAll(1, 2, 3); link.server.Label.FireAll("one"); link.deliver()
for _ = 1, 3 do link.server.Label.FireAll("two"); link.server.State.FireAll(1, 9, 3); link.deliver(lose) end
table.move(ready, 1, #ready, 1, link.up)
link.answer()
check(link, "packets lost before loading")
assert(#link.states == 6 and #link.warnings == 0, "a loading client must not miss later values")

-- The failing batch is cut short, including a compressed record that the server has already remembered.
for _, count in { 1, 3 } do
    link = connect()
    link.answer()
    link.server.State.FireAll(1, 2, 3); link.server.Label.FireAll("one"); link.deliver()
    for _ = 1, count do
        link.server.Plain.FireAll(1); link.server.Label.FireAll("two"); link.server.State.FireAll(1, 9, 3)
        link.deliver(truncate)
    end
    check(link, "an undecodable packet")
end
-- A batch that stops early without an error has the same effect.
link = connect()
link.answer()
link.server.State.FireAll(1, 2, 3); link.server.Label.FireAll("one"); link.deliver()
link.server.Plain.FireAll(1); link.server.State.FireAll(1, 9, 3); link.server.Label.FireAll("two")
link.deliver(function(payload) buffer.writeu8(payload, 0, 200); return payload end)
check(link, "an unknown event")
-- A send that throws never reaches the client, so the server must forget what it held.
link = connect()
link.answer()
link.server.State.FireAll(1, 2, 3); link.server.Label.FireAll("one"); link.deliver()
local send = link.remote.FireAllClients
link.remote.FireAllClients = function() error("send failed") end
link.server.State.FireAll(1, 9, 3); link.server.Label.FireAll("two")
assert(not pcall(link.deliver), "the shared packet was not used")
link.remote.FireAllClients = send
check(link, "a failed send")
assert(#link.states == 6, "a failed send must not cost later values")
print("PASS compressed events recover after a missed packet")

-- One player who keeps asking for full values must not cost the others theirs.
local alice, bob = { IsA = function() return true end }, { IsA = function() return true end }
local clock = 0
local server, remotes, sent, services = loadRuntime(output.server, nil, { players = { alice, bob }, clock = function() return clock end, typeof = function(value)
    return if value == alice or value == bob then "Instance" else type(value)
end })
local announce = remotes.NetRay_RELIABLE.OnServerEvent.callback
announce(alice); announce(bob)
local function update(value)
    table.clear(sent)
    server.State.FireAll(value, 2, 3); server.StepReplication()
end
update(1)
assert(#sent == 1 and sent[1].target == nil and buffer.readu8(sent[1][1], 1) == 7, "players who are ready must share one packet")
for step = 1, 49 do
    clock = step / 10
    announce(bob)
    update(step + 1)
    for _, packet in sent do
        assert(buffer.readu8(packet[1], 1) == if packet.target == alice then 6 else 7, "a repeated request reached other players")
    end
    assert(#sent == 2)
end
clock = 5
update(60)
assert(#sent == 1 and buffer.readu8(sent[1][1], 1) == 7, "a waiting player must rejoin the shared packet")
services.Players.PlayerRemoving.callback(bob)
update(61)
assert(#sent == 2, "a player who is leaving must not count as ready")
print("PASS FireAll shares one packet")

local oneWay = Compiler.compile("event State { From: Client, Call: SingleSync, Compression: Repeat, Data: u32 }")
local _, _, sent = loadRuntime(oneWay.client)
assert(#sent == 0, "clients that receive no compressed events must not ask for a history")

local NAMES = { "State", "Wide", "Label", "Keyed", "Moved" }
local function describe(name, ...)
    local values = { ... }
    for index, value in values do values[index] = if type(value) == "table" then value.id .. "," .. value.health else tostring(value) end
    return name .. table.concat(values, ",")
end

-- Players who join at different times or hold different histories must each get exactly what was sent to them.
for _, limit in { "", "option MaxBatchBytes = 60; option MaxUnreliableBytes = 60;" } do
    local schema = Compiler.compile(limit .. [[
event State { From: Server, Call: SingleSync, Compression: Fields, Data: (u32, u32, u32) }
event Wide { From: Server, Call: SingleSync, Compression: Fields, Data: (u8, u8, u8, u8, u8, u8, u8, u8, u8, u8) }
event Label { From: Server, Call: SingleSync, Compression: Repeat, Data: string<20> }
struct Entity { id: u16, health: u8 }
event Keyed { From: Server, Call: SingleSync, Compression: Keyed, Data: (u8, u16, u8) }
event Moved { From: Server, Call: SingleSync, Compression: Keyed, Data: (Entity, i32(0..200), bool) }
]])
    local players, isPlayer, now = {}, {}, 0
    local options = { players = players, clock = function() return now end, typeof = function(value)
        return if isPlayer[value] then "Instance" else type(value)
    end }
    local server, serverRemotes, down, services = loadRuntime(schema.server, nil, options)
    local sharedPackets, left = 0, {}
    math.randomseed(11)
    local function join()
        local player = { IsA = function(_, name) return name == "Player" end, expected = {}, received = {} }
        local client, remotes, up, _, warnings = loadRuntime(schema.client, nil, options)
        isPlayer[player], player.up, player.warnings = true, up, warnings
        player.receive = remotes.NetRay_RELIABLE.OnClientEvent.callback
        for _, name in NAMES do
            client[name].On(function(...) table.insert(player.received, describe(name, ...)) end)
        end
        players[#players + 1] = player
        services.Players.PlayerAdded.callback(player)
    end
    local function expect(player, name, ...) table.insert(player.expected, describe(name, ...)) end
    local function exchange()
        server.StepReplication()
        for _, packet in down do
            if packet.target then packet.target.receive(packet[1])
            else sharedPackets += 1; for _, player in players do player.receive(packet[1]) end end
        end
        table.clear(down)
        for _, player in players do
            -- Some requests take a while, as they do for a client that is still loading.
            for _ = 1, if math.random(8) == 1 then #player.up else 0 do table.remove(player.up); serverRemotes.NetRay_RELIABLE.OnServerEvent.callback(player) end
        end
    end
    join()
    for step = 1, 600 do
        now += 0.2
        if step % 40 == 0 and #players < 8 then join() end
        if step % 110 == 0 then
            local player = table.remove(players, math.random(#players))
            services.Players.PlayerRemoving.callback(player)
            left[#left + 1] = player
        end
        for _ = 1, math.random(0, 4) do
            local name = NAMES[math.random(#NAMES)]
            local values = if name == "Label" then { ("x"):rep(math.random(0, 3)) } else {}
            if name == "Keyed" then values = { math.random(0, 9), math.random(0, 1), math.random(0, 1) }
            elseif name == "Moved" then values = { { id = math.random(250, 260), health = math.random(0, 1) }, math.random(0, 1), math.random(2) == 1 }
            elseif name ~= "Label" then for index = 1, if name == "State" then 3 else 10 do values[index] = if math.random(6) == 1 then math.random(0, 2) else 1 end end
            local target, way = players[math.random(#players)], math.random(4)
            if way == 1 then server[name].Fire(target, table.unpack(values))
            elseif way == 2 then server[name].FireExcept(target, table.unpack(values))
            elseif way == 3 then server[name].FireList({ target, target }, table.unpack(values))
            else server[name].FireAll(table.unpack(values)) end
            for _, player in players do
                if way == 4 or (way == 2) ~= (player == target) then
                    expect(player, name, table.unpack(values))
                    if way == 3 then expect(player, name, table.unpack(values)) end
                end
            end
        end
        exchange()
    end
    assert(sharedPackets > 100, "FireAll stopped sharing packets")
    table.move(left, 1, #left, #players + 1, players)
    for index, player in players do
        assert(#player.warnings == 0 and #player.expected > 0, "player " .. index .. " warned")
        -- Order is kept within each event, not between a FireAll of one and a Fire of another.
        for _, name in NAMES do
            local function only(list)
                local result = {}
                for _, entry in list do if entry:sub(1, #name) == name then result[#result + 1] = entry end end
                return table.concat(result, ";")
            end
            assert(only(player.expected) == only(player.received), "player " .. index .. " received other values for " .. name)
        end
    end
end
print("PASS shared compression keeps each player's values")
