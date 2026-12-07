--!strict
-- Histories and their baselines are updated in place: a failed send or receive must replace the whole history.
local SOURCE = [=[
-- The first record of a new history also clears whatever the receiver still holds.
local function __nr_newHistory()
    return { values = {}, bytes = 0, count = 0, fresh = true }
end

-- Keyed events keep one baseline per first value, stored beside the event's ID.
local function __nr_baselineId(id, source, offset, keyBytes)
    if keyBytes == 1 then return id + 65536 * (1 + buffer.readu8(source, offset)) end
    if keyBytes == 2 then return id + 65536 * (1 + buffer.readu16(source, offset)) end
    return id + 65536 * (1 + buffer.readu32(source, offset))
end

local function __nr_commitFull(state, id, source, offset, length, reset)
    if reset then state.values, state.bytes, state.count, state.fresh = {}, 0, 0, false end
    if length > MaxBatchBytes then return end
    local previous = state.values[id]
    if previous == nil or buffer.len(previous) ~= length then
        local count = state.count + (previous and 0 or 1)
        local bytes = state.bytes - (previous and buffer.len(previous) or 0) + length
        assert(bytes <= MaxBatchBytes, "Compression baseline budget exceeded")
        assert(count <= 4096, "Compression baseline entry budget exceeded")
        previous = buffer.create(length)
        state.values[id], state.bytes, state.count = previous, bytes, count
    end
    buffer.copy(previous, 0, source, offset, length)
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

-- Writes one record and returns the offset after it. The output needs room for a full record, its mode and a mask.
local function __nr_compress(state, id, source, offset, length, event, output, at, stream)
    local keyBytes = event and event.key or 0
    if keyBytes > 0 then id = __nr_baselineId(id, source, offset, keyBytes) end
    local previous = state.values[id]
    local mode = stream
    if previous and buffer.len(previous) == length then
        local maskOffset = at + 1 + keyBytes
        local finish
        if event then
            finish = event.delta(previous, source, offset, output, maskOffset)
            if finish == maskOffset + event.mask then finish = maskOffset; mode += 1 else mode += 2 end
        elseif __nr_equalBytes(previous, 0, source, offset, length) then
            finish = maskOffset
            mode += 1
        else
            buffer.copy(previous, 0, source, offset, length)
        end
        if finish and finish <= at + length then
            buffer.writeu8(output, at, mode)
            if keyBytes > 0 then buffer.copy(output, at + 1, source, offset, keyBytes) end
            return finish
        end
        mode = stream
    else
        local reset = length <= MaxBatchBytes and (state.fresh or state.bytes - (previous and buffer.len(previous) or 0) + length > MaxBatchBytes or (not previous and state.count >= 4096))
        __nr_commitFull(state, id, source, offset, length, reset)
        if reset then mode += 3 end
    end
    buffer.writeu8(output, at, mode)
    buffer.copy(output, at + 1, source, offset, length)
    return at + 1 + length
end

-- Recipients of one record usually hold the same baseline buffer, so the record keeps the last result for the next one.
-- Baselines are shared between players here and must be replaced, never changed.
local function __nr_compressTarget(state, id, record, offset, length, event, output, at)
    local body = record[1]
    local baselineId = id
    if event and event.key > 0 then baselineId = __nr_baselineId(id, body, offset, event.key) end
    local previous = state.values[baselineId]
    local known = previous and buffer.len(previous) == length
    if known then
        if record.previous == previous then
            state.values[baselineId] = record.baseline
            buffer.copy(output, at, record.encoded)
            return at + buffer.len(record.encoded)
        end
        local own = buffer.create(length)
        buffer.copy(own, 0, previous)
        state.values[baselineId] = own
    end
    local finish = __nr_compress(state, id, body, offset, length, event, output, at, 0)
    if known and buffer.readu8(output, at) == 1 then state.values[baselineId] = previous end
    if record.shared then
        if known then
            local encoded = buffer.create(finish - at)
            buffer.copy(encoded, 0, output, at, finish - at)
            record.previous, record.encoded, record.baseline = previous, encoded, state.values[baselineId]
        elseif state.values[baselineId] then
            record.full = record.full or state.values[baselineId]
            state.values[baselineId] = record.full
        end
    end
    return finish
end

-- Returns the updated baseline, or nil when it is missing, then the offset after the record.
local function __nr_decompress(state, id, payload, offset, event, mode)
    local keyBytes = event and event.key or 0
    if keyBytes > 0 then id = __nr_baselineId(id, payload, offset + 1, keyBytes) end
    local previous = state.values[id]
    offset += 1 + keyBytes
    if mode == 1 then return previous, offset end
    assert(mode == 2 and event, "Invalid compression mode")
    return previous, event.apply(previous or event.scratch, payload, offset)
end
local CompressionEvents = {}
]=]

local WORD = { [1] = "u8", [2] = "u16", [4] = "u32" }

-- Writes the comparison out for each value, which is faster than a loop over their widths.
local function emitEvent(lines: { string }, id: number, widths: { number }, keyBytes: number)
    local first = if keyBytes > 0 then 2 else 1
    local count = #widths - first + 1
    local maskBytes = math.ceil(count / 8)
    local delta, apply = {}, {}
    local position = keyBytes
    local function at(base: string, offset: number): string
        return if offset == 0 then base else ("%s + %d"):format(base, offset)
    end
    for index = 0, count - 1 do
        local width, bit = widths[first + index], 2 ^ (index % 8)
        local maskAt = index // 8
        if bit == 1 then
            delta[#delta + 1] = "mask = 0"
            apply[#apply + 1] = ("mask = buffer.readu8(payload, %s)"):format(at("at", maskAt))
        end
        local word = WORD[width]
        local from = at("offset", position)
        if word then
            delta[#delta + 1] = ("value = buffer.read%s(source, %s)"):format(word, from)
            delta[#delta + 1] = ("if value ~= buffer.read%s(previous, %d) then mask += %d; buffer.write%s(previous, %d, value); buffer.write%s(output, finish, value); finish += %d end"):format(word, position, bit, word, position, word, width)
            apply[#apply + 1] = ("if bit32.btest(mask, %d) then buffer.write%s(body, %d, buffer.read%s(payload, finish)); finish += %d end"):format(bit, word, position, word, width)
        else
            delta[#delta + 1] = ("if not __nr_equalBytes(previous, %d, source, %s, %d) then mask += %d; buffer.copy(previous, %d, source, %s, %d); buffer.copy(output, finish, source, %s, %d); finish += %d end"):format(position, from, width, bit, position, from, width, from, width, width)
            apply[#apply + 1] = ("if bit32.btest(mask, %d) then buffer.copy(body, %d, payload, finish, %d); finish += %d end"):format(bit, position, width, width)
        end
        position += width
        if bit == 128 or index == count - 1 then
            delta[#delta + 1] = ("buffer.writeu8(output, %s, mask)"):format(at("at", maskAt))
            if bit < 128 then apply[#apply + 1] = ('if mask >= %d then error("Invalid compression mask bits") end'):format(bit * 2) end
        end
    end
    local function add(text: string) lines[#lines + 1] = text end
    add(("CompressionEvents[%d] = { key = %d, mask = %d, scratch = buffer.create(%d),"):format(id, keyBytes, maskBytes, position))
    add("    delta = function(previous, source, offset, output, at)")
    add(("        local finish, mask, value = at + %d, nil, nil"):format(maskBytes))
    for _, line in delta do add("        " .. line) end
    add("        return finish")
    add("    end,")
    add("    apply = function(body, payload, at)")
    add(("        local finish, mask = at + %d, nil"):format(maskBytes))
    for _, line in apply do add("        " .. line) end
    add("        return finish")
    add("    end,")
    add("}")
    return maskBytes
end

return {
    source = SOURCE,
    emit = function(lines: { string })
        for _, line in string.split(SOURCE, "\n") do
            lines[#lines + 1] = line
        end
    end,
    emitEvent = emitEvent,
}
