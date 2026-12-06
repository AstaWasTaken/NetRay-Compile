local Compiler = require("../src/Compiler")
local loadRuntime = require("./RuntimeHarness")
local fs = require("@lune/fs")
local luau = require("@lune/luau")
local task = require("@lune/task")

local passed = 0
local function test(name, callback)
    callback()
    passed += 1
    print("PASS", name)
end

local function compile(schema)
    local output = Compiler.compile(schema)
    for _, key in { "server", "client", "types" } do luau.load(output[key]) end
    return output
end

local function packet(...)
    return buffer.fromstring(string.char(...))
end

test("benchmark output parses", function()
    compile(fs.readFile("Benchmark/Benchmark.idl"))
end)

test("invalid API and parameter names fail at compile time", function()
    for _, schema in {
        "event reliable Ping(u8 end);",
        "function Ping(u8 x) -> (u8 end);",
        "event reliable Ping(u8 x, u8 x);",
        "event reliable Ping(); event reliable Ping();",
        "event reliable Ping(); function Ping() -> ();",
        "scope Ping {} event reliable Ping();",
        "scope Ping {} scope Ping {}",
        "event reliable StepReplication();",
        "scope Stats {}",
    } do
        assert(not pcall(Compiler.compile, schema), schema)
    end
    compile("scope A { event reliable Ping(); } scope B { event reliable Ping(); }")
end)

for _, level in { "Off", "Basic", "Full" } do
    test("packet work limit " .. level, function()
        local out = compile("option MaxBatchMessages = 2048; option Validate = " .. level .. "; event reliable Ping();")
        local server, remotes = loadRuntime(out.server)
        local hits = 0
        server.Ping.On(function() hits += 1 end)
        local receive = remotes.NetRay_RELIABLE.OnServerEvent.callback
        receive({}, packet(0, 1, 160, 141, 6)) -- 100,000 zero-byte messages
        assert(hits == 0)
        receive({}, packet(0, 1, 128, 16)) -- exactly 2,048
        assert(hits == 2048)
        hits = 0
        receive({}, buffer.fromstring(string.rep(string.char(1), 2049)))
        assert(hits == 2048)
        hits = 0
        receive({}, packet(0, 1, 128, 16, 0, 1, 1))
        assert(hits == 2048, "budget must span segments")
    end)

    test("arrays reject impossible sizes before allocation " .. level, function()
        for _, dataType in { "array<u8>", "array<bool>", "optional array<u8>", "fixedarray<u16, 20>" } do
            local out = compile("option Validate = " .. level .. "; event reliable Items(" .. dataType .. " values);")
            local armed = false
            local allocations = 0
            local guardedTable = table.clone(table)
            guardedTable.create = function(n, ...)
                if armed then allocations += 1 end
                return table.create(n, ...)
            end
            local _, remotes = loadRuntime(out.server, guardedTable)
            armed = true
            local payload = if dataType == "optional array<u8>" then packet(1, 1, 160, 141, 6)
                elseif dataType == "fixedarray<u16, 20>" then packet(1)
                else packet(1, 160, 141, 6)
            assert(pcall(remotes.NetRay_RELIABLE.OnServerEvent.callback, {}, payload))
            assert(allocations == 0, dataType .. " allocated before rejecting")
        end
        local out = compile("option Validate = " .. level .. "; event reliable Items(array<u8> values);")
        local client = loadRuntime(out.client)
        assert(not pcall(client.Items.Fire, table.create(65536, 1)))
    end)
end

test("large outgoing batches split without losing order or passthrough", function()
    local out = compile("option MaxBatchMessages = 2048; event reliable Ping(u16 value, passthrough any extra);")
    local client, _, sent = loadRuntime(out.client)
    local server, remotes = loadRuntime(out.server)
    local received = 0
    local values = {}
    server.Ping.On(function(_, value, extra)
        received += 1
        values[received] = {value, extra}
    end)
    for i = 1, 4097 do client.Ping.Fire(i, i) end
    client.StepReplication()
    assert(#sent == 3)
    for _, message in sent do
        remotes.NetRay_RELIABLE.OnServerEvent.callback({}, table.unpack(message, 1, message.n))
    end
    assert(received == 4097)
    for i, value in values do assert(value[1] == i and value[2] == i) end
end)

test("batch and receive limits default to disabled", function()
    local out = compile("event Ping { From: Client, Call: SingleSync, Data: u16 }")
    local client, _, sent = loadRuntime(out.client)
    local server, remotes, _, _, warnings = loadRuntime(out.server, nil, {clock = function() return 0 end})
    local received = 0
    server.Ping.On(function(_, value)
        received += 1
        assert(value == received)
    end)
    for i = 1, 10000 do client.Ping.Fire(i) end
    client.StepReplication()
    assert(#sent == 1, "default message limit split the batch")
    remotes.NetRay_RELIABLE.OnServerEvent.callback({}, sent[1][1])
    assert(received == 10000 and #warnings == 0, "default receive budget dropped messages")
end)

for _, mode in { "ManySync", "ManyAsync" } do
    test("listener mutations " .. mode, function()
        local out = compile("event Ping { From: Client, Call: " .. mode .. " }")
        local net, remotes = loadRuntime(out.server)
        local seen = {}
        local a, b
        a = net.Ping.On(function()
            seen[#seen + 1] = "A"
            a:Disconnect()
            b:Disconnect()
            net.Ping.On(function() seen[#seen + 1] = "D" end)
        end)
        b = net.Ping.On(function() seen[#seen + 1] = "B" end)
        net.Ping.On(function() seen[#seen + 1] = "C" end)
        local receive = remotes.NetRay_RELIABLE.OnServerEvent.callback
        receive({}, packet(1))
        task.wait()
        assert(table.concat(seen) == "ADC", table.concat(seen))
        table.clear(seen)
        a:Disconnect()
        receive({}, packet(1))
        task.wait()
        table.sort(seen)
        assert(table.concat(seen) == "CD", table.concat(seen))
    end)
end

test("reentrant dispatch survives disconnection", function()
    local out = compile("event reliable Ping();")
    local net, remotes = loadRuntime(out.server)
    local receive = remotes.NetRay_RELIABLE.OnServerEvent.callback
    local seen = {}
    local a
    a = net.Ping.On(function()
        seen[#seen + 1] = "A"
        a:Disconnect()
        receive({}, packet(1))
    end)
    net.Ping.On(function() seen[#seen + 1] = "B" end)
    receive({}, packet(1))
    assert(table.concat(seen) == "ABB")
end)

test("listener slots can be reused after tail removal and callback errors", function()
    local out = compile("event reliable Ping();")
    local net, remotes = loadRuntime(out.server)
    local receive = remotes.NetRay_RELIABLE.OnServerEvent.callback
    local hits = 0
    local first = net.Ping.On(function() hits += 1 end)
    local middle = net.Ping.On(function() error("handler failure") end)
    local last = net.Ping.On(function() hits += 1 end)
    assert(pcall(receive, {}, packet(1)))
    assert(hits == 2, "a failing listener must not prevent later listeners")
    middle:Disconnect()
    last:Disconnect()
    local replacement = net.Ping.On(function() hits += 10 end)
    hits = 0
    receive({}, packet(1))
    assert(hits == 11)
    first:Disconnect(); replacement:Disconnect()
    for _ = 1, 1000 do
        local connection = net.Ping.On(function() hits += 1 end)
        connection:Disconnect()
        connection:Disconnect()
    end
    hits = 0
    net.Ping.On(function() hits += 1 end)
    receive({}, packet(1))
    assert(hits == 1)
end)

test("polling preserves nil payloads and drains the queue", function()
    local out = compile("event Value { From: Both, Call: Polling, Data: optional u8 }")
    for _, side in { "client", "server" } do
        local net, remotes = loadRuntime(out[side])
        local receive = if side == "client" then remotes.NetRay_RELIABLE.OnClientEvent.callback
            else function(payload) remotes.NetRay_RELIABLE.OnServerEvent.callback("player", payload) end
        receive(packet(1, 0, 1, 1, 42))
        local count = 0
        for index, first, second in net.Value.Iter() do
            count += 1
            assert(index == count)
            local value = if side == "server" then second else first
            if side == "server" then assert(first == "player") end
            assert(value == (if count == 1 then nil else 42))
        end
        assert(count == 2 and net.Value.Iter()() == nil)
    end
end)

test("payload round trips", function()
    for _, case in {
        { "u8", 42 }, { "string", "hello" }, { "array<u8>", {1, 2, 3} },
        { "optional u8", nil }, { "bool", false }, { "map<string,u8>", {a = 1, b = 2} },
        { "array<bool>", {true, false, true} }, { "fixedarray<u8,3>", {1, 2, 3} },
        { "array<array<u8>>", {{1, 2}, {}, {3}} },
        { "array<struct {}>", {{}, {}} },
        { "array<fixedarray<string,0>>", {{}, {}} },
        { "array<u8>", table.create(65535, 1) },
    } do
        local out = compile("option Validate = Full; option MaxBatchBytes = 131072; event reliable Value(" .. case[1] .. " value);")
        local client, _, sent = loadRuntime(out.client)
        local server, remotes = loadRuntime(out.server)
        local received = false
        local result
        local function equal(a, b)
            if type(a) ~= "table" then return a == b end
            for k, v in a do if not equal(v, b[k]) then return false end end
            for k in b do if a[k] == nil then return false end end
            return true
        end
        server.Value.On(function(_, value) received = true; result = value end)
        client.Value.Fire(case[2]); client.StepReplication()
        remotes.NetRay_RELIABLE.OnServerEvent.callback({}, table.unpack(sent[1], 1, sent[1].n))
        assert(received)
        assert(equal(case[2], result), case[1])
    end
end)

test("small truncated arrays are rejected before allocation", function()
    for _, dataType in { "array<u16>", "array<bool>", "array<string>" } do
        local out = compile("event reliable Items(" .. dataType .. " values);")
        local armed = false
        local allocations = 0
        local guarded = table.clone(table)
        guarded.create = function(n, ...)
            if armed then allocations += 1 end
            return table.create(n, ...)
        end
        local _, remotes = loadRuntime(out.server, guarded)
        armed = true
        local ok, err = pcall(remotes.NetRay_RELIABLE.OnServerEvent.callback, {}, packet(1, 10))
        assert(ok, tostring(err))
        assert(allocations == 0, "untrusted allocation before payload bounds check")
    end
end)

test("plugin output conflicts leave existing objects untouched", function()
    local source = fs.readFile("Roblox-Plugin/NetRayCompilerPlugin.server.luau")
    local startAt = assert(string.find(source, "local function ensureOutputFolder", 1, true))
    local endAt = assert(string.find(source, "local function createSchemaReferenceSource", startAt, true))
    local fragment = string.sub(source, startAt, endAt - 1) .. "\nreturn ensureOutputFolder, upsertModule"
    local function object(class, children)
        return {
            IsA = function(_, expected) return class == expected end,
            FindFirstChild = function(_, name) return children and children[name] end,
            Destroy = function() error("must not destroy existing objects") end,
        }
    end
    for _, root in {
        object("Model"),
        object("Folder", { Server = object("ModuleScript"), Client = object("Script") }),
    } do
        local ensure = luau.load(fragment, { environment = {
            ReplicatedStorage = { FindFirstChild = function() return root end },
            Instance = { new = function() error("must not write before preflight") end },
        } })()
        local ok, err = pcall(ensure)
        assert(not ok and string.find(tostring(err), "Output conflict", 1, true))
    end
end)

test("Studio compiler mirror matches CLI compiler", function()
    local function check(dir, mirror)
        for _, name in fs.readDir(dir) do
            local path = dir .. "/" .. name
            if fs.isDir(path) then check(path, mirror .. "/" .. name)
            elseif string.sub(name, -5) == ".luau" then
                local function normalize(text)
                    text = string.gsub(text, "\r\n", "\n")
                    return string.gsub(text, "local (%w+) = require%([^\n]+%)", "local %1 = require(...)")
                end
                local mirrored = fs.readFile(mirror .. "/" .. name)
                luau.load(mirrored)
                assert(normalize(fs.readFile(path)) == normalize(mirrored), path)
            end
        end
    end
    check("src", "Roblox-Plugin/Compiler")
end)

print(("%d regression groups passed"):format(passed))
