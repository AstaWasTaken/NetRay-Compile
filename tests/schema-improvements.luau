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
assert(analyze("event Ping { From: Client, Compression: Repeat }").root.messages[1].compression == "Repeat")
reject("event Ping { From: Server, Type: Unreliable, Compression: Repeat }", "reliable event")
reject("event Ping { From: Server, Compression: Other }", "Repeat or Fields")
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

local helpers = luau.load("local MaxBatchBytes = 16\n" .. Compression.source .. [[
return { encode = __nr_compress, decode = __nr_decompress, commit = __nr_commitFull, clone = __nr_cloneCompressionState }
]])()
local body = buffer.fromstring("abcdWXYZ")
local full, sentState = helpers.encode(nil, 1, body, { 4, 4 })
assert(buffer.readu8(full, 0) == 0 and buffer.len(full) == 9)
local receiveState = helpers.commit(nil, 1, full, 1, 9, false)
local repeated, repeatState = helpers.encode(sentState, 1, body, nil)
assert(buffer.len(repeated) == 1 and buffer.readu8(repeated, 0) == 1)
assert(repeatState == sentState)
local repeatedBody, repeatedEnd = helpers.decode(receiveState, 1, repeated, 1, 0, nil)
assert(buffer.tostring(repeatedBody) == "abcdWXYZ" and repeatedEnd == 1)
local changed, changedState = helpers.encode(sentState, 1, buffer.fromstring("abcd1234"), { 4, 4 })
assert(buffer.readu8(changed, 0) == 2 and buffer.len(changed) == 6)
assert(buffer.tostring(sentState.values[1]) == "abcdWXYZ", "Prepare must preserve the committed baseline")
assert(buffer.tostring(changedState.values[1]) == "abcd1234")
local changedBody, changedEnd, decodedState = helpers.decode(receiveState, 1, changed, buffer.len(changed), 0, { 4, 4 })
assert(buffer.tostring(changedBody) == "abcd1234" and changedEnd == 6)
assert(buffer.tostring(decodedState.values[1]) == "abcd1234")
local _, fullState = helpers.encode(sentState, 2, body, nil)
local reset, resetState = helpers.encode(fullState, 3, body, nil)
assert(buffer.readu8(reset, 0) == 3 and resetState.bytes == 8)
assert(resetState.values[1] == nil and fullState.values[1] ~= nil)
local receivedReset = helpers.commit(receiveState, 3, reset, 1, buffer.len(reset), true)
assert(receivedReset.values[1] == nil and receivedReset.values[3] ~= nil)
local oversized, unchangedState = helpers.encode(sentState, 2, buffer.fromstring(string.rep("x", 17)), nil)
assert(buffer.readu8(oversized, 0) == 0 and unchangedState == sentState)
assert(not pcall(helpers.decode, nil, 1, repeated, 1, 0, nil))
assert(not pcall(helpers.decode, receiveState, 1, changed, 5, 0, { 4, 4 }))
local invalidMask = buffer.fromstring(string.char(2, 128))
assert(not pcall(helpers.decode, receiveState, 1, invalidMask, 2, 0, { 4, 4 }))
local emptyState = nil
for id = 1, 256 do
    local encoded
    encoded, emptyState = helpers.encode(emptyState, id, buffer.create(0), nil)
    assert(buffer.readu8(encoded, 0) == 0)
end
assert(emptyState.bytes == 0 and emptyState.count == 256)
local emptyReset, emptyResetState = helpers.encode(emptyState, 257, buffer.create(0), nil)
assert(buffer.readu8(emptyReset, 0) == 3 and emptyResetState.count == 1)
assert(emptyResetState.values[1] == nil)
local staged = helpers.clone(sentState)
local _, stagedNext = helpers.encode(staged, 1, buffer.fromstring("12345678"), nil)
assert(stagedNext == staged)
assert(buffer.tostring(sentState.values[1]) == "abcdWXYZ")
assert(buffer.tostring(staged.values[1]) == "12345678")
assert(decodedState.values[1] == changedBody, "Owned decoded body should become the baseline directly")
local slicedFull, slicedState = helpers.encode(nil, 1, buffer.fromstring("IDabcdWXYZ"), { 4, 4 }, 2)
assert(buffer.tostring(slicedFull) == buffer.tostring(full))
assert(buffer.tostring(slicedState.values[1]) == "abcdWXYZ")
local slicedRepeat = helpers.encode(slicedState, 1, buffer.fromstring("IDabcdWXYZ"), nil, 2)
assert(buffer.readu8(slicedRepeat, 0) == 1 and buffer.len(slicedRepeat) == 1)
local slicedFields = helpers.encode(slicedState, 1, buffer.fromstring("IDabcd1234"), { 4, 4 }, 2)
assert(buffer.tostring(slicedFields) == buffer.tostring(changed))
for length = 1, 9 do
    local original = buffer.fromstring(string.rep("a", length))
    local _, baseline = helpers.encode(nil, 1, original, nil)
    local same = helpers.encode(baseline, 1, original, nil)
    assert(buffer.readu8(same, 0) == 1)
    for offset = 0, length - 1 do
        local modified = buffer.fromstring(string.rep("a", length))
        buffer.writeu8(modified, offset, 98)
        local different = helpers.encode(baseline, 1, modified, nil)
        assert(buffer.readu8(different, 0) == 0)
    end
end
print("PASS schema improvements")
