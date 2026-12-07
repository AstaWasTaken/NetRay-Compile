local Compiler = require("../src/Compiler")
local loadRuntime = require("./RuntimeHarness")
local luau = require("@lune/luau")
local function compile(schema)
    local output = Compiler.compile(schema)
    luau.load(output.server)
    luau.load(output.client)
    return output
end
local function player()
    return { IsA = function(_, name) return name == "Player" end }
end
local function options(players)
    return { players = players, typeof = function(value)
        return if type(value) == "table" and value.IsA then "Instance" else typeof(value)
    end }
end
local a, b = player(), player()
local output = compile("event Value { From: Server, Data: u8 }")
local server, _, sent = loadRuntime(output.server, nil, options({a,b}))
local client, remotes = loadRuntime(output.client)
local values = {}
client.Value.On(function(value) values[#values+1] = value end)
server.Value.Fire(a, 1)
server.Value.FireList({a,b}, 2)
server.Value.FireExcept(b, 3)
assert(#sent == 0, "targeted reliable sends must batch")
server.StepReplication()
assert(#sent == 2, "one batch per recipient")
for _, packet in sent do
    if packet.target == a then remotes.NetRay_RELIABLE.OnClientEvent.callback(table.unpack(packet,1,packet.n)) end
end
assert(table.concat(values,",") == "1,2,3", "targeted order changed")
table.clear(sent)
server.Value.FireAll(4)
server.Value.Fire(a,5)
server.Value.FireAll(6)
server.StepReplication()
assert(#sent == 3 and sent[1].target == nil and sent[2].target == a and sent[3].target == nil, "broadcast order changed")
print("PASS targeted batching and broadcast order")

local out = compile("option MaxPollingMessages = 2; event Value { From: Client, Call: Polling, Data: u8 }")
local sender, _, packets = loadRuntime(out.client)
local receiver, remote = loadRuntime(out.server)
for i=1,4 do sender.Value.Fire(i) end
sender.StepReplication()
remote.NetRay_RELIABLE.OnServerEvent.callback(a, packets[1][1])
local iter = receiver.Value.Iter()
local _, _, first = iter()
local _, _, second = iter()
assert(first == 1 and second == 2 and iter() == nil, "polling bound failed")
print("PASS bounded polling")

local timed = compile("event Value { From: Client, Rate: 1, Burst: 2, Data: u8 }")
local now = 0
local receiver2, remote2 = loadRuntime(timed.server, nil, {clock = function() return now end})
local sender2, _, packets2 = loadRuntime(timed.client)
local count = 0
receiver2.Value.On(function() count += 1 end)
for i=1,3 do sender2.Value.Fire(i) end
sender2.StepReplication()
remote2.NetRay_RELIABLE.OnServerEvent.callback(a, packets2[1][1])
assert(count == 2, "event burst failed")
now = 1
remote2.NetRay_RELIABLE.OnServerEvent.callback(a, packets2[1][1])
assert(count == 3, "event refill failed")
remote2.NetRay_RELIABLE.OnServerEvent.callback(b, packets2[1][1])
assert(count == 5, "event budgets must be per player")
print("PASS per-player event buckets")

local many = {}
for i=1,120 do many[#many+1] = "event E" .. i .. " { From: Both, Data: u8 }" end
compile(table.concat(many,"\n"))
print("PASS large event schemas compile")


local mixed = compile("event Limited { From: Client, Rate: 1, Burst: 1, Data: u8 } event Allowed { From: Client, Data: u8 }")
local mixedSender, _, mixedPackets = loadRuntime(mixed.client)
local mixedReceiver, mixedRemote = loadRuntime(mixed.server)
local limitedCount, allowedCount = 0, 0
mixedReceiver.Limited.On(function() limitedCount += 1 end)
mixedReceiver.Allowed.On(function() allowedCount += 1 end)
mixedSender.Limited.Fire(1)
mixedSender.Limited.Fire(2)
mixedSender.Allowed.Fire(3)
mixedSender.StepReplication()
mixedRemote.NetRay_RELIABLE.OnServerEvent.callback(a, mixedPackets[1][1])
assert(limitedCount == 1 and allowedCount == 1, "rate rejection must only drop its event")
print("PASS event rejection preserves unrelated events")

local compressed = compile("event Value { From: Server, Compression: Repeat, Data: string<64> }")
local compressedServer, compressedServerRemotes, compressedPackets = loadRuntime(compressed.server,nil,options({a,b}))
for _, player in {a,b} do compressedServerRemotes.NetRay_RELIABLE.OnServerEvent.callback(player) end -- Both clients are listening.
local compressedClient, compressedRemote = loadRuntime(compressed.client)
local compressedValues = {}
compressedClient.Value.On(function(value) compressedValues[#compressedValues+1] = value end)
compressedServer.Value.Fire(a,"same value")
compressedServer.Value.Fire(a,"same value")
compressedServer.StepReplication()
assert(#compressedPackets == 1, "compressed target should batch")
compressedRemote.NetRay_RELIABLE.OnClientEvent.callback(compressedPackets[1][1])
assert(#compressedValues == 2 and compressedValues[2] == "same value", "repeat callback lost")
assert(buffer.len(compressedPackets[1][1]) < 2 * 12, "repeat failed to save bytes")
local lateClient, lateRemote = loadRuntime(compressed.client)
local lateValue
lateClient.Value.On(function(value) lateValue = value end)
compressedServer.Value.FireAll("same value")
compressedServer.StepReplication()
for index=2,#compressedPackets do
    local packet=compressedPackets[index]
    if packet.target ~= a then lateRemote.NetRay_RELIABLE.OnClientEvent.callback(packet[1]) end
end
assert(lateValue == "same value", "new recipient needs full baseline")
print("PASS repeat compression and late recipient baseline")

local fields = compile("event Value { From: Server, Compression: Fields, Data: (u32, u32, u32) }")
local fieldServer,_,fieldPackets = loadRuntime(fields.server,nil,options({a}))
local fieldClient,fieldRemote = loadRuntime(fields.client)
local fieldValues={}
fieldClient.Value.On(function(x,y,z) fieldValues[#fieldValues+1]={x,y,z} end)
fieldServer.Value.Fire(a,1,2,3)
fieldServer.Value.Fire(a,1,8,3)
fieldServer.Value.Fire(a,5,6,7)
fieldServer.StepReplication()
fieldRemote.NetRay_RELIABLE.OnClientEvent.callback(fieldPackets[1][1])
assert(#fieldValues==3 and fieldValues[2][2]==8 and fieldValues[3][1]==5, "field delta or full fallback failed")
print("PASS field masks and full fallback")


local noListenerClient, noListenerRemote = loadRuntime(compressed.client)
noListenerRemote.NetRay_RELIABLE.OnClientEvent.callback(compressedPackets[1][1])
local lateListen
noListenerClient.Value.On(function(value) lateListen = value end)
compressedServer.Value.Fire(a,"same value")
compressedServer.StepReplication()
local finalPacket = compressedPackets[#compressedPackets]
noListenerRemote.NetRay_RELIABLE.OnClientEvent.callback(finalPacket[1])
assert(lateListen == "same value", "baseline must advance without listener")
print("PASS compression baseline without listeners")

local atomic = compile("event reliable Value(u8 value);")
local brokenBuffer = table.clone(buffer)
local shouldFail = false
brokenBuffer.writeu8 = function(payload, offset, value)
    if shouldFail and value == 2 then error("injected write failure") end
    buffer.writeu8(payload, offset, value)
end
local atomicClient, _, atomicSent = loadRuntime(atomic.client,nil,{buffer=brokenBuffer})
local atomicServer, atomicRemote = loadRuntime(atomic.server)
local atomicValues={}
atomicServer.Value.On(function(_,value) atomicValues[#atomicValues+1]=value end)
atomicClient.Value.Fire(1)
shouldFail=true
assert(not pcall(atomicClient.Value.Fire,2))
shouldFail=false
atomicClient.Value.Fire(3)
atomicClient.StepReplication()
atomicRemote.NetRay_RELIABLE.OnServerEvent.callback(a,atomicSent[1][1])
assert(table.concat(atomicValues,",")=="1,3", "failed write corrupted committed queue")
print("PASS atomic outgoing queue writes")

local removalServer, removalRemotes, removalPackets, removalServices = loadRuntime(compressed.server,nil,options({a}))
removalRemotes.NetRay_RELIABLE.OnServerEvent.callback(a) -- The client is listening.
removalServer.Value.Fire(a,"same value")
removalServer.StepReplication()
removalServices.Players.PlayerRemoving.callback(a)
removalServer.Value.Fire(a,"same value")
removalServer.StepReplication()
assert(buffer.readu8(removalPackets[2][1],1)==3, "removed player retained stale compression cache")
print("PASS player removal clears compression state")

local reset = compile("option MaxBatchBytes = 16; option MaxUnreliableBytes = 16; event First { From: Server, Compression: Repeat, Data: string<8> } event Second { From: Server, Compression: Repeat, Data: string<8> }")
local resetServer,_,resetPackets = loadRuntime(reset.server,nil,options({a}))
local resetClient,resetRemote = loadRuntime(reset.client)
local resetCount = 0
resetClient.First.On(function() resetCount += 1 end)
resetClient.Second.On(function() resetCount += 1 end)
resetServer.First.Fire(a,"12345678")
resetServer.Second.Fire(a,"abcdefgh")
resetServer.First.Fire(a,"12345678")
resetServer.StepReplication()
assert(buffer.readu8(resetPackets[2][1],1)==3, "cache budget needs explicit reset frame")
for _, packet in resetPackets do resetRemote.NetRay_RELIABLE.OnClientEvent.callback(packet[1]) end
assert(resetCount==3, "compression cache reset lost callback")
print("PASS bounded compression cache reset")

local references = compile("event reliable Value(u8 value, passthrough any extra);")
local refServer,_,refPackets = loadRuntime(references.server,nil,options({a}))
local refClient,refRemote = loadRuntime(references.client)
local reference = {}
local refValues = {}
refClient.Value.On(function(value,extra) refValues[#refValues+1]={value,extra} end)
refServer.Value.Fire(a,1,reference)
refServer.Value.Fire(a,2,nil)
refServer.StepReplication()
assert(#refPackets==1, "target references must batch")
refRemote.NetRay_RELIABLE.OnClientEvent.callback(table.unpack(refPackets[1],1,refPackets[1].n))
assert(#refValues==2 and refValues[1][2]==reference and refValues[2][2]==nil, "target references corrupted")
print("PASS targeted passthrough identity and nil")


local emptyEvents, functions = {}, {}
for index=1,120 do
    emptyEvents[#emptyEvents+1] = "event Empty" .. index .. " { From: Both }"
    functions[#functions+1] = "function Request" .. index .. "() -> ();"
end
compile(table.concat(emptyEvents,"\n"))
compile(table.concat(functions,"\n"))
print("PASS large empty event and function schemas compile")

local admission = compile("option ReceiveCallsPerSecond = 1; option ReceiveCallBurst = 1; option ReceiveBytesPerSecond = 2; option ReceiveByteBurst = 2; option ReceiveMessagesPerSecond = 1; option ReceiveMessageBurst = 1; event reliable Value(u8 value);")
local admissionTime = 0
local admissionServer,admissionRemote=loadRuntime(admission.server,nil,{clock=function() return admissionTime end})
local admitted=0
admissionServer.Value.On(function() admitted+=1 end)
local accept=admissionRemote.NetRay_RELIABLE.OnServerEvent.callback
accept(a,buffer.fromstring(string.char(1,8)))
accept(a,buffer.fromstring(string.char(1,8)))
accept(b,buffer.fromstring(string.char(1,8)))
assert(admitted==2,"global receive budgets must isolate players")
admissionTime=1
accept(a,buffer.fromstring(string.char(1,8)))
assert(admitted==3,"global receive budgets must refill")
print("PASS global receive token budgets")

local failingServer,failingRemotes,failingPackets=loadRuntime(compressed.server,nil,options({a,b}))
local fireClient=failingRemotes.NetRay_RELIABLE.FireClient
local failTarget=true
failingRemotes.NetRay_RELIABLE.FireClient=function(self,target,...)
    if target==a and failTarget then error("injected transport failure") end
    fireClient(self,target,...)
end
failingRemotes.NetRay_RELIABLE.OnServerEvent.callback(a)
failingRemotes.NetRay_RELIABLE.OnServerEvent.callback(b)
failingServer.Value.FireList({a,b},"same value")
failingServer.StepReplication()
assert(#failingPackets==1 and failingPackets[1].target==b,"failed recipient suppressed other recipients")
failTarget=false
failingServer.Value.Fire(a,"same value")
failingServer.StepReplication()
assert(buffer.readu8(failingPackets[2][1],1)==3,"failed transport advanced baseline")
assert(failingServer.Stats.GetReliableDropped()==1,"failed transport needs explicit drop count")
print("PASS target transport failure isolation")


local task = require("@lune/task")
local yieldingServer,_,yieldingPackets=loadRuntime(compressed.server,nil,options({a}))
local yieldingClient,yieldingRemote=loadRuntime(compressed.client)
local yieldingValues={}
yieldingClient.Value.On(function(value)
    yieldingValues[#yieldingValues+1]=value
    if #yieldingValues==1 then task.wait(0.02) end
end)
yieldingServer.Value.Fire(a,"first")
yieldingServer.Value.Fire(a,"first")
yieldingServer.StepReplication()
yieldingServer.Value.Fire(a,"second")
yieldingServer.StepReplication()
task.spawn(yieldingRemote.NetRay_RELIABLE.OnClientEvent.callback,yieldingPackets[1][1])
yieldingRemote.NetRay_RELIABLE.OnClientEvent.callback(yieldingPackets[2][1])
task.wait(0.03)
assert(table.concat(yieldingValues,",")=="first,first,second","yielding callback reordered compression baseline")
print("PASS yielding compressed callback isolation")

for _, rate in { "", " Rate: 1, Burst: 1," } do
    local bounded = compile("option MaxDecodeWork = 65535; struct Empty {} event Value { From: Client," .. rate .. " Data: array<Empty> }")
    local allocations = 0
    local trackedTable = table.clone(table)
    trackedTable.create = function(size, value)
        allocations += size
        return table.create(size, value)
    end
    local budgetTime = 0
    local boundedServer, boundedRemote, _, _, boundedWarnings = loadRuntime(bounded.server, trackedTable, {clock=function() return budgetTime end})
    local boundedCalls = 0
    boundedServer.Value.On(function() boundedCalls += 1 end)
    local receive = boundedRemote.NetRay_RELIABLE.OnServerEvent.callback
    local before = allocations
    -- Two tiny bodies request 80,000 zero-byte struct allocations in one packet.
    receive(a, buffer.fromstring(string.char(1,192,184,2,1,192,184,2)))
    assert(boundedCalls == 1 and #boundedWarnings == 1, "packet budget must span decode and rate-rejected skip")
    assert(allocations - before <= 40000, "packet budget must reject before allocating the second array")
    budgetTime = 1
    receive(a, buffer.fromstring(string.char(1,1)))
    assert(boundedCalls == 2 and #boundedWarnings == 1, "next packet must receive a fresh decode budget")
end
print("PASS aggregate packet decode and skip budgets reset per receive")
