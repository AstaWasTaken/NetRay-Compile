--!strict
-- Senders stage one cache copy per flush; receivers commit after codec validation.
local SOURCE = [=[
local __nr_repeatMarker = buffer.create(1)
buffer.writeu8(__nr_repeatMarker, 0, 1)

local function __nr_cloneCompressionState(state)
    if not state then return { values = {}, bytes = 0, count = 0, staged = true, fresh = true } end
    return { values = table.clone(state.values), bytes = state.bytes, count = state.count, staged = true, fresh = state.fresh }
end

local function __nr_copyBody(source, offset, length)
    local result = buffer.create(length)
    buffer.copy(result, 0, source, offset, length)
    return result
end

local function __nr_commitFull(state, id, source, startOffset, endOffset, reset, owned)
    local length = endOffset - startOffset
    local staged = state and state.staged
    if reset then state = nil end
    if length > MaxBatchBytes then return state end
    local values = state and (staged and state.values or table.clone(state.values)) or {}
    local previous = values[id]
    local count = (state and state.count or 0) + (previous and 0 or 1)
    local bytes = (state and state.bytes or 0) - (previous and buffer.len(previous) or 0) + length
    assert(bytes <= MaxBatchBytes, "Compression baseline budget exceeded")
    assert(count <= 256, "Compression baseline entry budget exceeded")
    values[id] = owned and source or __nr_copyBody(source, startOffset, length)
    if state and staged then
        state.bytes, state.count = bytes, count
        return state
    end
    return { values = values, bytes = bytes, count = count, staged = staged }
end

local function __nr_equalBytes(a, aOffset, b, bOffset, length)
    local index = 0
    while index + 4 <= length do
        if buffer.readu32(a, aOffset + index) ~= buffer.readu32(b, bOffset + index) then return false end
        index += 4
    end
    while index < length do
        if buffer.readu8(a, aOffset + index) ~= buffer.readu8(b, bOffset + index) then return false end
        index += 1
    end
    return true
end

-- Recipients of one record usually hold the same baseline buffer, so `shared` keeps the last result for the next one.
local function __nr_compress(state, id, body, widths, bodyOffset, bodyLength, shared)
    bodyOffset = bodyOffset or 0
    local length = bodyLength or (buffer.len(body) - bodyOffset)
    local previous = state and state.values[id]
    local known = shared and shared.encoded and shared.previous == previous
    if known and shared.encoded == __nr_repeatMarker then return __nr_repeatMarker, state end
    if not known and previous and buffer.len(previous) == length and __nr_equalBytes(previous, 0, body, bodyOffset, length) then
        if shared then shared.previous, shared.encoded = previous, __nr_repeatMarker end
        return __nr_repeatMarker, state
    end
    -- The first record of a new history also clears whatever the receiver still holds.
    local reset = length <= MaxBatchBytes and (state and state.fresh or (state and state.bytes or 0) - (previous and buffer.len(previous) or 0) + length > MaxBatchBytes or (not previous and state and state.count >= 256))
    local nextState
    if shared then
        local baseline = shared.baseline
        if not baseline then
            baseline = __nr_copyBody(body, bodyOffset, length)
            shared.baseline = baseline
        end
        nextState = __nr_commitFull(state, id, baseline, 0, length, reset, true)
        if known and shared.reset == reset then return shared.encoded, nextState end
        shared.previous, shared.reset = previous, reset
    else
        nextState = __nr_commitFull(state, id, body, bodyOffset, bodyOffset + length, reset)
    end
    if widths and previous and buffer.len(previous) == length and not reset then
        local maskBytes = math.ceil(#widths / 8)
        local changed = {}
        local offset = 0
        local encodedLength = 1 + maskBytes
        for index, width in widths do
            if not __nr_equalBytes(previous, offset, body, bodyOffset + offset, width) then
                changed[index] = true
                encodedLength += width
            end
            offset += width
        end
        assert(offset == length, "Compression field layout mismatch")
        if encodedLength < length + 1 then
            local encoded = buffer.create(encodedLength)
            buffer.writeu8(encoded, 0, 2)
            local readOffset, writeOffset = 0, 1 + maskBytes
            for index, width in widths do
                if changed[index] then
                    local maskOffset = 1 + (index - 1) // 8
                    buffer.writeu8(encoded, maskOffset, bit32.bor(buffer.readu8(encoded, maskOffset), bit32.lshift(1, (index - 1) % 8)))
                    buffer.copy(encoded, writeOffset, body, bodyOffset + readOffset, width)
                    writeOffset += width
                end
                readOffset += width
            end
            if shared then shared.encoded = encoded end
            return encoded, nextState
        end
    end
    local encoded = buffer.create(length + 1)
    buffer.writeu8(encoded, 0, reset and 3 or 0)
    buffer.copy(encoded, 1, body, bodyOffset, length)
    if shared then shared.encoded = encoded end
    return encoded, nextState
end

local function __nr_skipDelta(payload, payloadLength, offset, widths)
    local mode = buffer.readu8(payload, offset)
    if mode == 1 then return offset + 1 end
    assert(mode == 2 and widths, "Invalid compression mode")
    local nextOffset = offset + 1 + math.ceil(#widths / 8)
    assert(nextOffset <= payloadLength, "Truncated compression mask")
    for index, width in widths do
        if bit32.btest(buffer.readu8(payload, offset + 1 + (index - 1) // 8), bit32.lshift(1, (index - 1) % 8)) then nextOffset += width end
    end
    assert(nextOffset <= payloadLength, "Truncated compressed field")
    return nextOffset
end

local function __nr_decompress(state, id, payload, payloadLength, offset, widths)
    assert(offset < payloadLength, "Missing compression mode")
    local mode = buffer.readu8(payload, offset)
    local previous = state and state.values[id]
    assert(previous, "Missing compression baseline")
    if mode == 1 then return previous, offset + 1, state end
    assert(mode == 2 and widths, "Invalid compression mode")
    local maskBytes = math.ceil(#widths / 8)
    local readOffset = offset + 1 + maskBytes
    assert(readOffset <= payloadLength, "Truncated compression mask")
    if #widths % 8 ~= 0 then
        assert(buffer.readu8(payload, offset + maskBytes) < 2 ^ (#widths % 8), "Invalid compression mask bits")
    end
    local length = buffer.len(previous)
    local body = __nr_copyBody(previous, 0, length)
    local writeOffset = 0
    for index, width in widths do
        assert(writeOffset + width <= length, "Compression field layout mismatch")
        local mask = buffer.readu8(payload, offset + 1 + (index - 1) // 8)
        if bit32.band(mask, bit32.lshift(1, (index - 1) % 8)) ~= 0 then
            assert(readOffset + width <= payloadLength, "Truncated compressed field")
            buffer.copy(body, writeOffset, payload, readOffset, width)
            readOffset += width
        end
        writeOffset += width
    end
    assert(writeOffset == length, "Compression field layout mismatch")
    return body, readOffset, __nr_commitFull(state, id, body, 0, length, false, true)
end
]=]

return {
    source = SOURCE,
    emit = function(lines: { string })
        for _, line in string.split(SOURCE, "\n") do
            lines[#lines + 1] = line
        end
    end,
}
