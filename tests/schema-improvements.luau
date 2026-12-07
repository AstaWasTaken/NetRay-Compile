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

-- Events 1 to 4 are two u32 values, then a u8 and a u16 after a key of 1, 2 or 4 bytes. Others use Repeat.
local KEYS = { [2] = 1, [3] = 2, [4] = 4 }
local helperLines = { "local MaxBatchBytes = 16" }
Compression.emit(helperLines)
Compression.emitEvent(helperLines, 1, { 4, 4 }, 0)
for id, keyBytes in KEYS do Compression.emitEvent(helperLines, id, { keyBytes, 1, 2 }, keyBytes) end
Compression.emitEvent(helperLines, 5, { 12, 3, 1, 1, 1, 1, 1, 1, 1 }, 0)
helperLines[#helperLines + 1] = "return { encode = __nr_compress, decode = __nr_decompress, commit = __nr_commitFull, new = __nr_newHistory, events = CompressionEvents, baselineId = __nr_baselineId }"
local helpers = luau.load(table.concat(helperLines, "\n"))()
local function encode(state, id, text, stream)
    local output = buffer.create(#text + 10)
    local finish = helpers.encode(state, id, buffer.fromstring("ID" .. text), 2, #text, helpers.events[id] or false, output, 3, stream or 0)
    return buffer.readstring(output, 3, finish - 3)
end
local function decode(state, id, text)
    local event = helpers.events[id] or false
    local payload = buffer.fromstring(text)
    local mode = buffer.readu8(payload, 0)
    if mode == 1 or mode == 2 then
        local body, finish = helpers.decode(state, id, payload, 0, event, mode)
        return body and buffer.tostring(body), finish
    end
    local baselineId = if KEYS[id] then helpers.baselineId(id, payload, 1, KEYS[id]) else id
    helpers.commit(state, baselineId, payload, 1, #text - 1, mode == 3)
    return text:sub(2), #text
end
local sender, receiver = helpers.new(), helpers.new()
assert(encode(sender, 1, "abcdWXYZ") == "\3abcdWXYZ", "A new history must clear the receiver's")
helpers.commit(receiver, 9, buffer.fromstring("old"), 0, 3, false)
decode(receiver, 1, "\3abcdWXYZ")
assert(receiver.values[9] == nil and receiver.bytes == 8 and receiver.count == 1)
for _, case in { { "abcdWXYZ", "\1" }, { "abcd1234", "\2\0021234" }, { "ABCD1234", "\2\1ABCD" }, { "abcdWXYZ", "\0abcdWXYZ" }, { "abcdWXYZ", "\1" } } do
    local encoded = encode(sender, 1, case[1])
    assert(encoded == case[2], "unexpected record for " .. case[1])
    local body, finish = decode(receiver, 1, encoded)
    assert(body == case[1] and finish == #encoded and buffer.tostring(sender.values[1]) == case[1])
end
assert(encode(sender, 1, "abcdWXYZ", 4) == "\5" and encode(helpers.new(), 1, "abcdWXYZ", 4) == "\7abcdWXYZ", "FireAll records must be marked")
for _, malformed in { "\2", "\2\2", "\2\2123", "\2\128", "\2\4" } do assert(not pcall(decode, receiver, 1, malformed)) end
assert(not pcall(decode, receiver, 9, "\2\0"), "Repeat events have no field records")
local missing, missingEnd = decode(helpers.new(), 1, "\2\0021234")
assert(missing == nil and missingEnd == 6, "A record without its baseline must still be skipped")

-- Values that do not fit the budget start a new history or are sent without one.
encode(sender, 10, "abcdWXYZ")
assert(encode(sender, 11, "abcdWXYZ") == "\3abcdWXYZ" and sender.bytes == 8 and sender.values[1] == nil)
assert(encode(sender, 10, string.rep("x", 17)) == "\0" .. string.rep("x", 17) and sender.bytes == 8 and sender.count == 1)
local full = helpers.new()
for id = 10, 4105 do assert(encode(full, id, "") == if id == 10 then "\3" else "\0") end
assert(full.bytes == 0 and full.count == 4096)
assert(encode(full, 4106, "") == "\3" and full.count == 1 and full.values[10] == nil)

for length = 1, 9 do
    for offset = 1, length do
        local state, original = helpers.new(), string.rep("a", length)
        local modified = original:sub(1, offset - 1) .. "b" .. original:sub(offset + 1)
        encode(state, 10, original)
        assert(encode(state, 10, original) == "\1" and encode(state, 10, modified) == "\0" .. modified and encode(state, 10, modified) == "\1")
    end
end

-- Keyed events compare with the last value that had the same key, at every key size.
for id, keyBytes in KEYS do
    local key, other = string.rep("k", keyBytes), string.rep("o", keyBytes)
    local from, to = helpers.new(), helpers.new()
    for _, case in { { key .. "abc", "\3" .. key .. "abc" }, { other .. "xyz", "\0" .. other .. "xyz" }, { key .. "abc", "\1" .. key }, { key .. "Abc", "\2" .. key .. "\1A" }, { other .. "xyz", "\1" .. other } } do
        local encoded = encode(from, id, case[1])
        assert(encoded == case[2], "key size " .. keyBytes)
        if #encoded <= 3 + keyBytes then
            for cut = 1, #encoded - 1 do assert(not pcall(decode, to, id, encoded:sub(1, cut)) or cut == 1 + keyBytes) end
        end
        local decoded, finish = decode(to, id, encoded)
        assert(decoded == case[1] and finish == #encoded)
    end
end
print("PASS schema improvements")
