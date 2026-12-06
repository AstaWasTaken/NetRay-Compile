local Lexer = require("../src/idl/Lexer")
local Parser = require("../src/idl/Parser")
local Analyzer = require("../src/idl/Analyzer")
local Compiler = require("../src/Compiler")
local Compression = require("../src/generator/Compression")
local luau = require("@lune/luau")

local function analyze(source)
    return Analyzer.analyze(Parser.parse(Lexer.lex(source)), "Test")
end

local function reject(source, expected)
    local ok, err = pcall(analyze, source)
    assert(not ok, "Expected schema rejection: " .. source)
    assert(string.find(tostring(err), expected, 1, true), tostring(err))
end

local defaults = analyze("")
local DEFAULT_LIMITS = { MaxBatchMessages = 65535, MaxUnreliableBytes = 900 }
for name, value in defaults.limits do assert(value == (DEFAULT_LIMITS[name] or 0), name .. " default") end

local schema = analyze([[
option MaxBatchBytes = 4096;
option ReceiveCallsPerSecond = 2.5;
option MaxUnreliableBytes = 512;
event Ping { From: Client, Rate: 2.5, Burst: 4, Max: 32, Data: string }
event Pong { From: Both, Rate: 0.25 }
]])
assert(schema.limits.MaxBatchBytes == 4096)
assert(schema.limits.ReceiveCallsPerSecond == 2.5)
assert(schema.limits.MaxUnreliableBytes == 512)
assert(schema.root.messages[1].rate == 2.5)
assert(schema.root.messages[1].burst == 4)
assert(schema.root.messages[1].max == 32)
assert(schema.root.messages[2].burst == 1)
local bounds = analyze("event reliable Bounds(f32(-1.5..2.5) value, u8[2..4] items);")
assert(bounds.root.messages[1].params[1].type.min == -1.5)
assert(bounds.root.messages[1].params[1].type.max == 2.5)
assert(bounds.root.messages[1].params[2].type.min == 2)
assert(bounds.root.messages[1].params[2].type.max == 4)

for _, value in { "-1", "1.5", '"nan"', '"inf"', '"1e999"', "2147483648" } do
    reject("option MaxBatchBytes = " .. value .. ";", "MaxBatchBytes")
end
assert(analyze("option ReceiveCallsPerSecond = 0;").limits.ReceiveCallsPerSecond == 0)
reject("option MaxUnreliableBytes = 1001;", "cannot exceed 1000")
reject("option MaxBatchBytes = 128; option MaxUnreliableBytes = 900;", "cannot exceed MaxBatchBytes")
reject("option MaxBatchBytes = 4096; option maxbatchbytes = 4096;", "Duplicate option")
reject("event Ping { Rate: 0 }", "Event rate")
reject("event Ping { Rate: 2, Burst: 1.5 }", "Event burst")
reject("event Ping { Burst: 2 }", "requires rate")
reject("event Ping { From: Server, Rate: 2 }", "client-originated")
reject("event Ping { Max: 1.5 }", "serialized body bytes")
reject("event Ping { Rate: 1, rate: 2 }", "Duplicate event property")
local compressed = analyze("event Ping { From: Server, Compression: Fields, Data: (u32, f32) }")
assert(compressed.root.messages[1].compression == "Fields")
assert(analyze("event Ping { From: Server, Compression: Repeat, Data: string }").root.messages[1].compression == "Repeat")
assert(analyze("event Ping { From: Server, Compression: Keyed, Data: (u16, f32) }").root.messages[1].compression == "Keyed")
assert(analyze("event Ping { From: Client, Compression: Repeat }").root.messages[1].compression == "Repeat")
reject("event Ping { From: Server, Type: Unreliable, Compression: Repeat }", "reliable event")
reject("event Ping { From: Server, Compression: Other }", "Repeat, Fields or Keyed")
reject("event Ping { From: Server, Compression: Repeat, Data: Instance }", "references")
reject("struct Ref { value: Instance } event Ping { From: Server, Compression: Repeat, Data: Ref }", "references")
reject("event Ping { From: Server, Compression: Repeat, Data: array<Instance> }", "references")
reject("struct Cycle { child: optional Cycle } event Ping { From: Server, Compression: Repeat, Data: Cycle }", "recursive types")

local result = Compiler.compile("option remote_scope = Example; event reliable Ping();")
assert(type(result.server) == "string" and type(result.client) == "string" and type(result.types) == "string")
assert(result.metadata.compilerVersion == Compiler.version)
assert(result.metadata.remoteScope == "Example")
assert(result.metadata.validateLevel == "Off")
assert(result.metadata.options.remote_scope == "Example")
assert(result.metadata.limits.MaxBatchBytes == 0)

for _, data in { "(f32, u8)", "string", "(optional u8, u8)", "(vector, u8)", "(bool, u8)" } do
    local ok, message = pcall(Compiler.compile, "event Ping { From: Server, Compression: Keyed, Data: " .. data .. " }")
    assert(not ok and (tostring(message):find("needs an integer", 1, true) or tostring(message):find("fixed serialized fields", 1, true)), data .. tostring(message))
end

local helpers = luau.load("local MaxBatchBytes = 16\n" .. Compression.source .. [[
return { encode = __nr_compress, decode = __nr_decompress, commit = __nr_commitFull, new = __nr_newHistory }
]])()
local FIELDS = { 4, 4 }
local function history(text)
    return (helpers.commit(nil, 1, buffer.fromstring(text), 0, #text, false))
end
local body = buffer.fromstring("abcdWXYZ")
local first, sentState = helpers.encode(helpers.new(), 1, body, FIELDS)
assert(buffer.tostring(first) == "\3abcdWXYZ", "A new history must clear the receiver's")
local receiveState = helpers.commit(history("old"), 1, first, 1, 9, true)
local repeated, repeatState = helpers.encode(sentState, 1, body, nil)
assert(buffer.tostring(repeated) == "\1" and repeatState == sentState)
local repeatedBody, repeatedEnd = helpers.decode(receiveState, 1, repeated, 1, 0, nil)
assert(buffer.tostring(repeatedBody) == "abcdWXYZ" and repeatedEnd == 1)
local changed, changedState = helpers.encode(sentState, 1, buffer.fromstring("abcd1234"), FIELDS)
assert(buffer.tostring(changed) == "\2\0021234" and buffer.tostring(changedState.values[1]) == "abcd1234")
assert(not pcall(helpers.decode, receiveState, 1, changed, 5, 0, FIELDS))
assert(buffer.tostring(receiveState.values[1]) == "abcdWXYZ", "A cut short record must not change the baseline")
local changedBody, changedEnd = helpers.decode(receiveState, 1, changed, buffer.len(changed), 0, FIELDS)
assert(buffer.tostring(changedBody) == "abcd1234" and changedEnd == 6)
assert(receiveState.values[1] == changedBody, "Owned decoded body should become the baseline directly")
assert(not pcall(helpers.decode, receiveState, 1, buffer.fromstring("\2\128"), 2, 0, FIELDS))
local missing, missingEnd = helpers.decode(nil, 1, changed, 6, 0, FIELDS)
assert(missing == nil and missingEnd == 6, "A record without its baseline must still be skipped")

-- Values that do not fit the budget start a new history or are sent without one.
local _, fullState = helpers.encode(sentState, 2, body, nil)
local reset, resetState = helpers.encode(fullState, 3, body, nil)
assert(buffer.readu8(reset, 0) == 3 and resetState.bytes == 8 and resetState.values[1] == nil)
local oversized, unchangedState = helpers.encode(resetState, 2, buffer.fromstring(string.rep("x", 17)), nil)
assert(buffer.readu8(oversized, 0) == 0 and unchangedState == resetState)
local emptyState = helpers.new()
for id = 1, 4096 do
    local encoded
    encoded, emptyState = helpers.encode(emptyState, id, buffer.create(0), nil)
    assert(buffer.readu8(encoded, 0) == if id == 1 then 3 else 0)
end
assert(emptyState.bytes == 0 and emptyState.count == 4096)
local emptyReset, emptyResetState = helpers.encode(emptyState, 4097, buffer.create(0), nil)
assert(buffer.readu8(emptyReset, 0) == 3 and emptyResetState.count == 1 and emptyResetState.values[1] == nil)

local sliced, slicedState = helpers.encode(helpers.new(), 1, buffer.fromstring("IDabcdWXYZ"), FIELDS, 2)
assert(buffer.tostring(sliced) == buffer.tostring(first) and buffer.tostring(slicedState.values[1]) == "abcdWXYZ")
assert(buffer.tostring(helpers.encode(slicedState, 1, buffer.fromstring("IDabcdWXYZ"), nil, 2)) == "\1")
assert(buffer.tostring(helpers.encode(slicedState, 1, buffer.fromstring("IDabcd1234"), FIELDS, 2)) == buffer.tostring(changed))
for length = 1, 9 do
    for offset = 0, length - 1 do
        local original = string.rep("a", length)
        assert(buffer.readu8(helpers.encode(history(original), 1, buffer.fromstring(original), nil), 0) == 1)
        local modified = buffer.fromstring(original)
        buffer.writeu8(modified, offset, 98)
        assert(buffer.readu8(helpers.encode(history(original), 1, modified, nil), 0) == 0)
    end
end

-- Keyed events compare with the last value that had the same key, at every key size.
for keyBytes, key in { [1] = "k", [2] = "kk", [4] = "kkkk" } do
    local widths = { key = keyBytes, 1, 2 }
    local other = string.rep("o", keyBytes)
    local state, received = helpers.new(), nil
    local function send(text)
        local encoded
        encoded, state = helpers.encode(state, 1, buffer.fromstring(text), widths)
        return buffer.tostring(encoded)
    end
    for _, text in { key .. "abc", other .. "xyz" } do
        local encoded = buffer.fromstring(send(text))
        -- The runtime stores full records under the same ID that the decoder looks up.
        for id, value in state.values do
            if buffer.tostring(value) == text then received = helpers.commit(received, id, encoded, 1, buffer.len(encoded), buffer.readu8(encoded, 0) == 3) end
        end
    end
    for _, case in { { key .. "abc", "\1" .. key }, { key .. "Abc", "\2" .. key .. "\1A" }, { other .. "xyz", "\1" .. other } } do
        local encoded = send(case[1])
        assert(encoded == case[2], "key size " .. keyBytes)
        for cut = 0, #encoded - 1 do assert(not pcall(helpers.decode, received, 1, buffer.fromstring(encoded), cut, 0, widths)) end
        local decoded, finish = helpers.decode(received, 1, buffer.fromstring(encoded), #encoded, 0, widths)
        assert(buffer.tostring(decoded) == case[1] and finish == #encoded)
    end
end
print("PASS schema improvements")
