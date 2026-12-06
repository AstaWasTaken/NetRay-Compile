local Compiler = require("../src/Compiler")
local loadRuntime = require("./RuntimeHarness")
local luau = require("@lune/luau")

local function equal(left, right)
    if type(left) ~= type(right) then return false end
    if type(left) ~= "table" then return left == right end
    for key, value in left do
        if not equal(value, right[key]) then return false end
    end
    for key in right do
        if left[key] == nil then return false end
    end
    return true
end

local fixtures = {
    { "string(3..7)", function(i) return string.rep("x", 3 + i % 5) end },
    { "fixedarray<u16,3>", function(i) return {i, i * 2, 65535 - i} end },
    { "array<bool,20>", function(i)
        local values = {}
        for j = 1, i % 21 do values[j] = (j + i) % 3 == 0 end
        return values
    end },
    { "array<array<u8,8>,4>", function(i)
        local values = {}
        for j = 1, i % 5 do values[j] = table.create((i + j) % 9, i) end
        return values
    end },
    { "map<string<8>,array<u16,4>,3>", function(i)
        local values = {}
        for j = 1, i % 4 do values["key" .. j] = {i, j} end
        return values
    end },
    { "optional string<8>", function(i) return if i % 2 == 0 then nil else "value" end },
}

for _, validation in { "Off", "Basic", "Full" } do
    for _, fixture in fixtures do
        local output = Compiler.compile("option Validate = " .. validation
            .. "; event reliable Value(" .. fixture[1] .. " data, u16 sequence);")
        for _, key in { "server", "client", "types" } do luau.load(output[key]) end
        local client, _, sent = loadRuntime(output.client)
        local server, remotes = loadRuntime(output.server)
        local received = {}
        server.Value.On(function(_, data, sequence)
            received[#received + 1] = {data = data, sequence = sequence}
        end)
        for i = 1, 32 do client.Value.Fire(fixture[2](i), i) end
        client.StepReplication()
        for _, message in sent do
            remotes.NetRay_RELIABLE.OnServerEvent.callback({}, table.unpack(message, 1, message.n))
        end
        assert(#received == 32, fixture[1] .. ": lost messages")
        for i, value in received do
            assert(value.sequence == i and equal(value.data, fixture[2](i)), fixture[1] .. ": incorrect round trip")
        end
    end
end

local output = Compiler.compile("event reliable Value(string<16> name, array<u16,8> values);")
local client, _, sent = loadRuntime(output.client)
client.Value.Fire("example", {2, 4, 8})
client.StepReplication()
local payload = sent[1][1]
for size = 1, buffer.len(payload) - 1 do
    local truncated = buffer.create(size)
    buffer.copy(truncated, 0, payload, 0, size)
    local server, remotes = loadRuntime(output.server)
    local delivered = false
    server.Value.On(function() delivered = true end)
    pcall(remotes.NetRay_RELIABLE.OnServerEvent.callback, {}, truncated)
    assert(not delivered, "truncated packet reached application callback")
end

print("PASS mixed protocol round trips and truncation boundaries")
