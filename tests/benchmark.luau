local fs = require("@lune/fs")
local luau = require("@lune/luau")
local Compiler = require("../src/Compiler")
local loadRuntime = require("./RuntimeHarness")
luau.load(fs.readFile("Benchmark/Benchmark.client.luau"))
local compiled = Compiler.compile(fs.readFile("Benchmark/Benchmark.idl"))
for _, key in { "server", "client", "types" } do luau.load(compiled[key]) end
local callbacks, sent = {}, {}
local reject = false
local net = { StepReplication = function() end }
for _, name in { "MyEvent", "Ping", "RawState", "RepeatState", "FieldState" } do
	net[name] = {
		On = function(callback) callbacks[name] = callback end,
		Fire = function(_, x, y, z)
			if reject then return false end
			sent[#sent + 1] = { x, y, z }
			return true
		end,
	}
end
local server, remotes = loadRuntime(compiled.server)
local client, _, packets = loadRuntime(compiled.client)
net.MyEvent = server.MyEvent
local reliable = remotes.NetRay_RELIABLE
local storage = {}
function storage:WaitForChild(name)
	if name == "NetRay_RELIABLE" then return reliable end
	return self
end
local players = { PlayerRemoving = { Connect = function(_, callback) callbacks.remove = callback end } }
local player = { Parent = players }
local control
local environment = setmetatable({
	game = { GetService = function(_, name)
		if name == "Players" then return players elseif name == "ReplicatedStorage" then return storage end
		return { DataSendKbps = 1, IsStudio = function() return true end, Heartbeat = { Wait = function() end } }
	end },
	require = function() return net end,
	Instance = { new = function() control = {}; return control end },
	typeof = function(value) return if type(value) == "buffer" then "buffer" else type(value) end,
}, { __index = getfenv() })
luau.load(fs.readFile("Benchmark/Benchmark.Server.luau"), { environment = environment })()
local invoke = control.OnServerInvoke
assert(invoke(player, "Begin", 4800))
local first = invoke(player, "Finish")
assert(first.received == 0)
local wireBytes = 0
for _ = 1, 2 do
	invoke(player, "Begin", 4800)
	table.clear(packets)
	for index = 1, 4800 do
		local id = 1 + (index - 1) % 1000
		assert(client.MyEvent.Fire({ brand = "NetRay", carName = "Car" .. id, carId = id,
			available = id % 2 == 0, dealers = id % 16, price = id * 123.5 }) ~= false)
		if index % 40 == 0 then client.StepReplication() end
	end
	wireBytes = 0
	for _, packet in packets do
		wireBytes += buffer.len(packet[1])
		reliable.OnServerEvent.callback(player, table.unpack(packet, 1, packet.n))
	end
	local result = invoke(player, "Finish")
	assert(result.received == 4800 and result.invalid == 0 and result.wireBytes == wireBytes and result.packets == #packets)
end
assert(first.received == 0 and invoke(player, "Finish").received == 4800, "Finish must return a snapshot and allow polling")
for field, badValue in { brand = "Wrong", carName = "Wrong", carId = 2, available = true, dealers = 2, price = 0 } do
	invoke(player, "Begin", 1)
	table.clear(packets)
	local entity = { brand = "NetRay", carName = "Car1", carId = 1, available = false, dealers = 1, price = 123.5 }
	entity[field] = badValue
	assert(client.MyEvent.Fire(entity) ~= false)
	client.StepReplication()
	for _, packet in packets do reliable.OnServerEvent.callback(player, table.unpack(packet, 1, packet.n)) end
	local result = invoke(player, "Finish")
	assert(result.received == 1 and result.invalid == 1, "Must reject wrong " .. field)
end
assert(callbacks.Ping(player, 123) == 123)
for _, pattern in { "repeat", "sparse", "changing" } do
	table.clear(sent)
	local down = invoke(player, "Downstream", "FieldState", 2, 3, pattern)
	assert(down.sent == 6 and #sent == 6)
	assert(sent[6][1] == (if pattern == "changing" then 6 else 1))
	assert(sent[6][2] == (if pattern == "changing" then 18 elseif pattern == "sparse" then 6 else 2))
	assert(sent[6][3] == (if pattern == "changing" then 42 else 3))
end
assert(not pcall(invoke, player, "Downstream", "Unknown", 1, 1, "repeat"))
assert(not pcall(invoke, player, "Downstream", "RawState", 601, 1, "repeat"))
assert(not pcall(invoke, player, "Downstream", "RawState", 1, 201, "repeat"))
reject = true
assert(not pcall(invoke, player, "Downstream", "RawState", 1, 1, "repeat"), "Rejected sends must fail benchmark")
reject = false
assert(invoke(player, "Downstream", "RawState", 1, 1, "repeat").sent == 1, "Failure must release busy flag")
invoke(player, "Begin", 1)
assert(invoke(player, "Finish").received == 0, "Begin must reset counters")
callbacks.remove(player)
assert(not pcall(invoke, player, "Finish"), "PlayerRemoving must clear session")
print("PASS benchmark control snapshots, payloads, patterns, bounds, rejection and cleanup")
