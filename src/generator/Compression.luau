--!strict
-- Histories are updated in place: a failed send or receive must replace the whole history.
local SOURCE = [=[
local __nr_repeatMarker = buffer.create(1)
buffer.writeu8(__nr_repeatMarker, 0, 1)

-- The first record of a new history also clears whatever the receiver still holds.
local function __nr_newHistory()
    return { values = {}, bytes = 0, count = 0, fresh = true }
end

local function __nr_copyBody(source, offset, length)
    local result = buffer.create(length)
    buffer.copy(result, 0, source, offset, length)
    return result
end

-- Keyed events keep one baseline per first value, stored beside the event's ID.
local function __nr_baselineId(id, source, offset, keyBytes)
    if keyBytes == 1 then return id + 65536 * (1 + buffer.readu8(source, offset)) end
    if keyBytes == 2 then return id + 65536 * (1 + buffer.readu16(source, offset)) end
    return id + 65536 * (1 + buffer.readu32(source, offset))
end

local function __nr_commitFull(state, id, source, startOffset, endOffset, reset, owned)
    local length = endOffset - startOffset
    if not state or reset then state = { values = {}, bytes = 0, count = 0 } end
    if length > MaxBatchBytes then return state end
    local previous = state.values[id]
    local count = state.count + (previous and 0 or 1)
    local bytes = state.bytes - (previous and buffer.len(previous) or 0) + length
    assert(bytes <= MaxBatchBytes, "Compression baseline budget exceeded")
    assert(count <= 4096, "Compression baseline entry budget exceeded")
    state.values[id] = owned and source or __nr_copyBody(source, startOffset, length)
    state.bytes, state.count = bytes, count
    return state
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
    local keyBytes = widths and widths.key or 0
    if keyBytes > 0 then id = __nr_baselineId(id, body, bodyOffset, keyBytes) end
    local previous = state.values[id]
    local known = shared and shared.encoded and shared.previous == previous
    if known and shared.unchanged then return shared.encoded, state end
    if not known and previous and buffer.len(previous) == length and __nr_equalBytes(previous, 0, body, bodyOffset, length) then
        local encoded = __nr_repeatMarker
        if keyBytes > 0 then
            encoded = buffer.create(1 + keyBytes)
            buffer.writeu8(encoded, 0, 1)
            buffer.copy(encoded, 1, body, bodyOffset, keyBytes)
        end
        if shared then shared.previous, shared.encoded, shared.unchanged = previous, encoded, true end
        return encoded, state
    end
    local reset = length <= MaxBatchBytes and (state.fresh or state.bytes - (previous and buffer.len(previous) or 0) + length > MaxBatchBytes or (not previous and state.count >= 4096)) or false
    local nextState
    if shared then
        local baseline = shared.baseline
        if not baseline then
            baseline = __nr_copyBody(body, bodyOffset, length)
            shared.baseline = baseline
        end
        nextState = __nr_commitFull(state, id, baseline, 0, length, reset, true)
        if known and shared.reset == reset then return shared.encoded, nextState end
        shared.previous, shared.reset, shared.unchanged = previous, reset, false
    else
        nextState = __nr_commitFull(state, id, body, bodyOffset, bodyOffset + length, reset)
    end
    if widths and previous and buffer.len(previous) == length and not reset then
        local maskOffset = 1 + keyBytes
        local writeOffset = maskOffset + math.ceil(#widths / 8)
        -- Filled up to the size of a full record, then trimmed.
        local encoded = buffer.create(writeOffset + length)
        local offset, mask, bit = keyBytes, 0, 1
        for index = 1, #widths do
            local width = widths[index]
            local from = bodyOffset + offset
            local changed
            if width == 4 then changed = buffer.readu32(previous, offset) ~= buffer.readu32(body, from)
            elseif width == 1 then changed = buffer.readu8(previous, offset) ~= buffer.readu8(body, from)
            elseif width == 2 then changed = buffer.readu16(previous, offset) ~= buffer.readu16(body, from)
            else changed = not __nr_equalBytes(previous, offset, body, from, width) end
            if changed then
                mask += bit
                buffer.copy(encoded, writeOffset, body, from, width)
                writeOffset += width
            end
            offset += width
            bit *= 2
            if bit == 256 then
                buffer.writeu8(encoded, maskOffset, mask)
                maskOffset += 1
                mask, bit = 0, 1
            end
        end
        if bit > 1 then buffer.writeu8(encoded, maskOffset, mask) end
        assert(offset == length, "Compression field layout mismatch")
        if writeOffset < length + 1 then
            buffer.writeu8(encoded, 0, 2)
            buffer.copy(encoded, 1, body, bodyOffset, keyBytes)
            encoded = __nr_copyBody(encoded, 0, writeOffset)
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

-- Returns the body, or nil when its baseline is missing, then the offset after the record.
local function __nr_decompress(state, id, payload, payloadLength, offset, widths)
    assert(offset < payloadLength, "Missing compression mode")
    local mode = buffer.readu8(payload, offset)
    local keyBytes = widths and widths.key or 0
    local maskOffset = offset + 1 + keyBytes
    assert(maskOffset <= payloadLength, "Truncated compression key")
    if keyBytes > 0 then id = __nr_baselineId(id, payload, offset + 1, keyBytes) end
    local previous = state and state.values[id]
    if mode == 1 then return previous, maskOffset end
    assert(mode == 2 and widths, "Invalid compression mode")
    local maskBytes = math.ceil(#widths / 8)
    local readOffset = maskOffset + maskBytes
    assert(readOffset <= payloadLength, "Truncated compression mask")
    if #widths % 8 ~= 0 then
        assert(buffer.readu8(payload, readOffset - 1) < 2 ^ (#widths % 8), "Invalid compression mask bits")
    end
    local length = previous and buffer.len(previous)
    local body = previous and __nr_copyBody(previous, 0, length)
    local writeOffset = keyBytes
    for index = 1, #widths do
        local width = widths[index]
        if bit32.btest(buffer.readu8(payload, maskOffset + (index - 1) // 8), bit32.lshift(1, (index - 1) % 8)) then
            assert(readOffset + width <= payloadLength, "Truncated compressed field")
            if body then buffer.copy(body, writeOffset, payload, readOffset, width) end
            readOffset += width
        end
        writeOffset += width
    end
    if not body then return nil, readOffset end
    assert(writeOffset == length, "Compression field layout mismatch")
    __nr_commitFull(state, id, body, 0, length, false, true)
    return body, readOffset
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
