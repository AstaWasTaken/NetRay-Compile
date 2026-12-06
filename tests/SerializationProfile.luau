-- Measures generated codecs with an in-memory transport, independently of network scheduling.
return function(loadSource, versions, rounds)
    rounds = rounds or 7
    local function signal()
        return { Connect = function(self, callback)
            self.callback = callback
            return { Disconnect = function() end }
        end }
    end
    local function runtime(source)
        local packets, warnings, remotes = {}, {}, {}
        for suffix, className in { RELIABLE = "RemoteEvent", UNRELIABLE = "UnreliableRemoteEvent", FUNCTION = "RemoteFunction" } do
            local remote = { ClassName = className, OnServerEvent = signal(), OnClientEvent = signal() }
            remote.FireServer = function(_, payload) packets[#packets + 1] = payload end
            remotes["NetRay2_" .. suffix] = remote
        end
        local services = {
            RunService = {Heartbeat = signal()},
            ReplicatedStorage = {
                FindFirstChild = function(_, name) return remotes[name] end,
                WaitForChild = function(_, name) return remotes[name] end,
            },
            Players = {GetPlayers = function() return {} end, PlayerRemoving = signal()},
            warn = function(message) warnings[#warnings + 1] = message end,
        }
        source = source:gsub('local Types = require%(script.Parent.Types%)', 'local Types = {}', 1)
        source = source:gsub('local RunService = game:GetService%("RunService"%)', 'local services = ...\nlocal RunService = services.RunService', 1)
        source = source:gsub('game:GetService%("ReplicatedStorage"%)', 'services.ReplicatedStorage')
        source = source:gsub('game:GetService%("Players"%)', 'services.Players')
        source = source:gsub('warn%(message%)', 'services.warn(message)')
        return loadSource(source)(services), remotes, packets, warnings
    end
    local data = {Booleans = {}, Numbers = {}, Entities = {}, Strings = {}, Dictionary = {}, Vectors = {}}
    for i = 1, 1000 do data.Booleans[i] = i % 3 == 0; data.Numbers[i] = i % 256 end
    for i = 1, 100 do
        data.Entities[i] = {id = i, x = i + 1, y = i + 2, z = i + 3, orientation = i + 4, animation = i + 5}
        data.Vectors[i] = Vector3.new(i / 7, -i / 11, i / 13)
    end
    for i = 1, 300 do data.Strings[i] = string.format("%08d", i) end
    for i = 1, 200 do data.Dictionary["Key" .. i] = i % 256 end
    local function change(name, value, i)
        if name == "Booleans" then value[1] = i % 2 == 0
        elseif name == "Numbers" then value[1] = i % 256
        elseif name == "Entities" then value[1].id = i % 256
        elseif name == "Strings" then value[1] = string.format("%08d", i)
        elseif name == "Dictionary" then value.Key1 = i % 256
        else value[1] = Vector3.new(i / 7, -i / 11, i / 13) end
    end
    local instances, results = {}, {}
    for _, version in versions do
        local client, _, packets, clientWarnings = runtime(version.client)
        local server, remotes, _, serverWarnings = runtime(version.server)
        instances[#instances + 1] = {name = version.name, client = client, server = server, packets = packets,
            receive = remotes.NetRay2_RELIABLE.OnServerEvent.callback, clientWarnings = clientWarnings, serverWarnings = serverWarnings}
        results[version.name] = {}
    end
    for _, name in {"Booleans", "Entities", "Strings", "Numbers", "Dictionary", "Vectors"} do
        for _, pattern in {"repeat", "changing"} do
            local key = name .. "/" .. pattern
            for _, instance in instances do results[instance.name][key] = {enqueue = {}, flush = {}, decode = {}} end
            for round = 0, rounds do
                for step = 1, #instances do
                    local instance = instances[(step + round - 1) % #instances + 1]
                    local row = results[instance.name][key]
                    local count = 0
                    instance.server[name].On(function() count += 1 end)
                    table.clear(instance.packets)
                    local fire, value = instance.client[name].Fire, data[name]
                    local start = os.clock()
                    for i = 1, 1000 do
                        if pattern == "changing" then change(name, value, i) end
                        assert(fire(value) ~= false)
                    end
                    local enqueued = os.clock()
                    instance.client.StepReplication()
                    local flushed = os.clock()
                    local bytes = 0
                    for _, packet in instance.packets do
                        bytes += buffer.len(packet)
                        instance.receive("profile-player", packet)
                    end
                    local decoded = os.clock()
                    assert(count == 1000 and #instance.clientWarnings == 0 and #instance.serverWarnings == 0, "profile dropped messages")
                    if round > 0 then
                        row.enqueue[#row.enqueue + 1] = (enqueued - start) * 1000
                        row.flush[#row.flush + 1] = (flushed - enqueued) * 1000
                        row.decode[#row.decode + 1] = (decoded - flushed) * 1000
                    end
                    row.bytes, row.packets = bytes, #instance.packets
                    task.wait()
                end
            end
        end
    end
    for _, cases in results do
        for _, row in cases do
            for _, phase in {"enqueue", "flush", "decode"} do
                table.sort(row[phase])
                row[phase .. "Ms"] = row[phase][math.ceil(#row[phase] / 2)]
                row[phase] = nil
            end
        end
    end
    return results
end
