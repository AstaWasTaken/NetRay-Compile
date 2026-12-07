--!strict
-- Name: Runtime
-- Purpose: Runtime code generation (queues, listeners, dispatch, preamble)
local Version = "0.2.1"
local Ast = require(script.Parent.Parent.idl.Ast)
local Analyzer = require(script.Parent.Parent.idl.Analyzer)
local Types = require(script.Parent.Types)
local Utilities = require(script.Parent.Utilities)
local Emitters = require(script.Parent.Emitters)
local Compression = require(script.Parent.Compression)

type MessageInfo = Types.MessageInfo
type EmitState = Types.EmitState
type WidthInfo = Types.WidthInfo

local addLine = Utilities.addLine
local appendLines = Utilities.appendLines
local concat = Utilities.concat
local join = Utilities.join
local sanitizeIdentifier = Utilities.sanitizeIdentifier
local emitError = Utilities.emitError
local paramNames = Utilities.paramNames
local toLuauType = Utilities.toLuauType
local typedParamList = Utilities.typedParamList
local returnTypeExpr = Utilities.returnTypeExpr
local callbackTypeExpr = Utilities.callbackTypeExpr
local messageClientCallbackTypeName = Utilities.messageClientCallbackTypeName
local messageServerCallbackTypeName = Utilities.messageServerCallbackTypeName
local messageClientApiTypeName = Utilities.messageClientApiTypeName
local messageServerApiTypeName = Utilities.messageServerApiTypeName
local collectMessages = Utilities.collectMessages
local buildScopeTables = Utilities.buildScopeTables
local canSendEvent = Utilities.canSendEvent
local canReceiveEvent = Utilities.canReceiveEvent
local getMessageIdWidthInfo = Utilities.getMessageIdWidthInfo
local resolveDecodeStruct = Utilities.resolveDecodeStruct
local expandDecodeParams = Utilities.expandDecodeParams
local buildDecodedParamPlans = Utilities.buildDecodedParamPlans
local collectDecodedLeafNames = Utilities.collectDecodedLeafNames
local paramsHaveVariableLength = Utilities.paramsHaveVariableLength
local fixedBytesForCanonicalParams = Utilities.fixedBytesForCanonicalParams

local emitWriteFlags = Emitters.emitWriteFlags
local emitCodecFunctions = Emitters.emitCodecFunctions
local emitSkipFunction = Emitters.emitSkipFunction
local emitPassthroughValidator = Emitters.emitPassthroughValidator
local emitCanonicalSizeForType = Emitters.emitCanonicalSizeForType
local emitFlatTopLevelSize = Emitters.emitFlatTopLevelSize
local emitSizeForType = Emitters.emitSizeForType
local emitWriteCanonicalForType = Emitters.emitWriteCanonicalForType
local emitWriteParamsWithFixedBlocks = Emitters.emitWriteParamsWithFixedBlocks
local canEmitFlatTopLevelSize = Emitters.canEmitFlatTopLevelSize


local function tokenPattern(name: string): string
    return ("%%f[%%w_]%s%%f[^%%w_]"):format(name)
end

local function countTokenUsages(lines: { string }, name: string): number
    local pattern = tokenPattern(name)
    local count = 0
    for index = 1, #lines do
        if string.find(lines[index], pattern) then
            count += 1
        end
    end
    return count
end

local function removeLocalAliasLine(lines: { string }, name: string)
    local pattern = ("^local %s = "):format(name)
    for index = #lines, 1, -1 do
        if string.match(lines[index], pattern) then
            table.remove(lines, index)
            return
        end
    end
end

local function removeFunctionBlock(lines: { string }, name: string)
    local startIndex: number? = nil
    local startPattern = ("^local function %s%%("):format(name)
    for index = 1, #lines do
        if string.match(lines[index], startPattern) then
            startIndex = index
            break
        end
    end
    if startIndex == nil then
        return
    end

    local depth = 1
    local endIndex = startIndex
    while endIndex < #lines and depth > 0 do
        endIndex += 1
        local trimmed = string.gsub(lines[endIndex], "^%s+", "")
        if string.match(trimmed, "^if .+ then$") or string.match(trimmed, "^for .+ do$") or string.match(trimmed, "^while .+ do$") or trimmed == "repeat" then
            depth += 1
        elseif trimmed == "end" or string.match(trimmed, "^until ") then
            depth -= 1
        end
    end

    for index = endIndex, startIndex, -1 do
        table.remove(lines, index)
    end

    if startIndex <= #lines and lines[startIndex] == "" and startIndex > 1 and lines[startIndex - 1] == "" then
        table.remove(lines, startIndex)
    end
end

local function pruneUnusedRuntimeSymbols(lines: { string })
    if countTokenUsages(lines, "VarUIntSize") <= 1 then
        removeFunctionBlock(lines, "VarUIntSize")
    end
    if countTokenUsages(lines, "WriteVarUInt") <= 1 then
        removeFunctionBlock(lines, "WriteVarUInt")
    end
    if countTokenUsages(lines, "ReadVarUInt") <= 1 then
        removeFunctionBlock(lines, "ReadVarUInt")
    end
    if countTokenUsages(lines, "writef16") <= 1 then
        removeFunctionBlock(lines, "writef16")
    end
    if countTokenUsages(lines, "readf16") <= 1 then
        removeFunctionBlock(lines, "readf16")
    end

    local aliases = {
        "DEFAULT_BATCH_CAPACITY",
        "ERR_PASS",
        "writeu8",
        "writei8",
        "writeu16",
        "writei16",
        "writeu32",
        "writei32",
        "writef16",
        "writef32",
        "writef64",
        "writestring",
        "readu8",
        "readi8",
        "readu16",
        "readi16",
        "readu32",
        "readi32",
        "readf16",
        "readf32",
        "readf64",
        "readstring",
        "band",
        "bor",
        "rshift",
        "lshift",
    }
    for index = 1, #aliases do
        local alias = aliases[index]
        if countTokenUsages(lines, alias) <= 1 then
            removeLocalAliasLine(lines, alias)
        end
    end
end

local function limitLiteral(value)
    return value == 0 and "math.huge" or tostring(value)
end

-- Records are compressed straight into one reused buffer, then trimmed.
local COMPRESSED_FLUSH = [[
local UPPER_OUTPUT = create(DEFAULT_ARENA_CAPACITY)
local function EncodePREFIX(history, stream)
    local required = UPPER_CURSOR + UPPER_QUEUE_SIZE + MASK_BYTES
    if required > len(UPPER_OUTPUT) then UPPER_OUTPUT = create(math.max(required, len(UPPER_OUTPUT) * 2)) end
    local output = UPPER_OUTPUT
    local offset, sourceOffset, index = 0, 0, 1
    while index <= UPPER_QUEUE_SIZE do
        local last = index
        local messageId = UPPER_IDS[index]
        while last < UPPER_QUEUE_SIZE and UPPER_IDS[last + 1] == messageId do last += 1 end
        local count = last - index + 1
        local event = CompressionEvents[messageId]
        local grouped = count * ID_BYTES > 2 * ID_BYTES + VarUIntSize(count)
        if grouped then
            WRITER(output, offset, SEGMENT_MARKER_ID)
            WRITER(output, offset + ID_BYTES, messageId)
            offset = WriteVarUInt(output, offset + 2 * ID_BYTES, count)
        end
        for bodyIndex = index, last do
            if not grouped then
                WRITER(output, offset, messageId)
                offset += ID_BYTES
            end
            local bodyStart = sourceOffset + ID_BYTES
            sourceOffset = UPPER_ENDS[bodyIndex]
            if event ~= nil then
                offset = __nr_compress(history, messageId, UPPER_ARENA, bodyStart, sourceOffset - bodyStart, event, output, offset, stream)
            else
                copy(output, offset, UPPER_ARENA, bodyStart, sourceOffset - bodyStart)
                offset += sourceOffset - bodyStart
            end
        end
        index = last + 1
    end
    local payload = create(offset)
    copy(payload, 0, output, 0, offset)
    return payload
end
BROADCAST_STATE
local function FlushPREFIX()
    if UPPER_QUEUE_SIZE == 0 then return end
]]

local BROADCAST_STATE = [[
-- FireAll keeps one history for every player in InSync, so they all get the same packet.
-- Other players get full values until the history next restarts.
local UPPER_COMPRESSED = false
local BroadcastHistory = nil
local InSync, InSyncCount = {}, 0
local Joining = setmetatable({}, { __mode = "k" })
local LastRestart = -math.huge
local function LeaveBroadcast(player)
    Joining[player] = nil
    if InSync[player] then InSync[player] = nil; InSyncCount -= 1 end
end
]]

local BROADCAST_HISTORY = [[
    local players, history, payloadToSend, fullPayload
    if UPPER_COMPRESSED then
        UPPER_COMPRESSED = false
        players = Players:GetPlayers()
        -- Cleared until the send succeeds. Restarts are spaced out so one client cannot keep forcing full values.
        history = BroadcastHistory or __nr_newHistory()
        BroadcastHistory = nil
        if next(Joining) ~= nil and os.clock() - LastRestart >= 5 then
            LastRestart = os.clock()
            history = __nr_newHistory()
            for _, player in players do
                if Joining[player] and ConnectedPlayers[player] then
                    Joining[player] = nil
                    InSync[player] = true
                    InSyncCount += 1
                end
            end
        end
        if #players ~= InSyncCount then fullPayload = EncodePREFIX(__nr_newHistory(), 4) end
    end
    if fullPayload == nil or InSyncCount > 0 then payloadToSend = EncodePREFIX(history, 4) end]]

local function emitQueue(
    lines: { string },
    prefix: string,
    remoteVar: string,
    fireMethod: string,
    maxPassArgs: number,
    messageIdWidth: WidthInfo,
    _validateLevel: Analyzer.ValidateLevel,
    maskBytes: number? -- Set when this side sends compressed events: the most mask bytes one record needs.
)
    local upper = string.upper(prefix)
    local broadcasts = maskBytes ~= nil and fireMethod == "FireAllClients"
    addLine(lines, 0, ("local %s_ARENA_CAPACITY = 0"):format(upper))
    addLine(lines, 0, ("local %s_ARENA = create(%s_ARENA_CAPACITY)"):format(upper, upper))
    addLine(lines, 0, ("local %s_CURSOR = 0"):format(upper))
    addLine(lines, 0, ("local %s_QUEUE_SIZE = 0"):format(upper))
    addLine(lines, 0, ("local %s_DROPPED = 0"):format(upper))
    if prefix == "Unreliable" and maxPassArgs > 0 then
        addLine(lines, 0, "local UNRELIABLE_PASS_BYTES = 0")
        -- shortcut: a table's size is unknown, so it travels in its own packet; measure it if that costs too many calls.
        local passBytesSource = [[
-- Passthrough values travel beside the buffer but count toward Roblox's unreliable size limit.
local function PassBytes(value)
    if value == nil then return 1 end
    local kind = typeof(value)
    if kind == "Instance" then return 8 end
    if kind == "number" then return 9 end
    if kind == "boolean" then return 2 end
    if kind == "string" then return #value + 5 end
    if kind == "buffer" then return len(value) + 6 end
    if kind == "table" then return 1000 end
    return 24
end]]
        for _, line in string.split(passBytesSource, "\n") do lines[#lines + 1] = line end
    end
    if maxPassArgs > 0 then
        for passIndex = 1, maxPassArgs do
            addLine(lines, 0, ("local %s_QUEUE_PASS_%d = table.create(DEFAULT_BATCH_CAPACITY)"):format(upper, passIndex))
        end
    end
    addLine(lines, 0, ("local %s_ENDS = {}"):format(upper))
    addLine(lines, 0, ("local %s_IDS = {}"):format(upper))
    local flushSource = if maskBytes ~= nil then COMPRESSED_FLUSH .. (if broadcasts then BROADCAST_HISTORY else "    local payloadToSend = EncodePREFIX(__nr_newHistory(), 0)") else [[
local function FlushPREFIX()
    if UPPER_QUEUE_SIZE == 0 then return end
    local outputSize = UPPER_CURSOR
    local index = 1
    while index <= UPPER_QUEUE_SIZE do
        local last = index
        local messageId = UPPER_IDS[index]
        while last < UPPER_QUEUE_SIZE and UPPER_IDS[last + 1] == messageId do last += 1 end
        local count = last - index + 1
        local savings = count * ID_BYTES - (2 * ID_BYTES + VarUIntSize(count))
        if savings > 0 then outputSize -= savings end
        index = last + 1
    end
    local payloadToSend = create(outputSize)
    local outputOffset = 0
    local sourceOffset = 0
    index = 1
    while index <= UPPER_QUEUE_SIZE do
        local last = index
        local messageId = UPPER_IDS[index]
        while last < UPPER_QUEUE_SIZE and UPPER_IDS[last + 1] == messageId do last += 1 end
        local count = last - index + 1
        if count * ID_BYTES > 2 * ID_BYTES + VarUIntSize(count) then
            WRITER(payloadToSend, outputOffset, SEGMENT_MARKER_ID)
            WRITER(payloadToSend, outputOffset + ID_BYTES, messageId)
            outputOffset = WriteVarUInt(payloadToSend, outputOffset + 2 * ID_BYTES, count)
            for bodyIndex = index, last do
                local bodyStart = sourceOffset + ID_BYTES
                local bodyEnd = UPPER_ENDS[bodyIndex]
                local bodySize = bodyEnd - bodyStart
                copy(payloadToSend, outputOffset, UPPER_ARENA, bodyStart, bodySize)
                outputOffset += bodySize
                sourceOffset = bodyEnd
            end
        else
            local runEnd = UPPER_ENDS[last]
            local runSize = runEnd - sourceOffset
            copy(payloadToSend, outputOffset, UPPER_ARENA, sourceOffset, runSize)
            outputOffset += runSize
            sourceOffset = runEnd
        end
        index = last + 1
    end]]
    flushSource = string.gsub(flushSource, "BROADCAST_STATE", if broadcasts then BROADCAST_STATE else "")
    flushSource = string.gsub(flushSource, "MASK_BYTES", tostring(maskBytes))
    flushSource = string.gsub(flushSource, "UPPER", upper)
    flushSource = string.gsub(flushSource, "PREFIX", prefix)
    flushSource = string.gsub(flushSource, "WRITER", messageIdWidth.writer)
    flushSource = string.gsub(flushSource, "ID_BYTES", tostring(messageIdWidth.bytes))
    for _, line in string.split(flushSource, "\n") do
        lines[#lines + 1] = line
    end
    -- Reset before sending: if the remote call throws, the batch must not be resent without its passthrough values.
    if maxPassArgs > 0 or broadcasts then
        addLine(lines, 1, ("local messageCount = %s_QUEUE_SIZE"):format(upper))
    end
    addLine(lines, 1, ("%s_CURSOR = 0"):format(upper))
    addLine(lines, 1, ("%s_QUEUE_SIZE = 0"):format(upper))
    if prefix == "Unreliable" and maxPassArgs > 0 then
        addLine(lines, 1, "UNRELIABLE_PASS_BYTES = 0")
    end
    addLine(lines, 1, ("table.clear(%s_ENDS)"):format(upper))
    addLine(lines, 1, ("table.clear(%s_IDS)"):format(upper))
    local passValueLists: { string } = {}
    if maxPassArgs > 0 then
        for passIndex = 1, maxPassArgs do
            local passListName = ("passList_%d"):format(passIndex)
            passValueLists[#passValueLists + 1] = passListName
            -- Remotes cut lists at their # length, which is only reliable when the last slot holds a value.
            addLine(lines, 1, ("local %s_size = messageCount"):format(passListName))
            addLine(lines, 1, ("while %s_size > 0 and %s_QUEUE_PASS_%d[%s_size] == nil do %s_size -= 1 end"):format(passListName, upper, passIndex, passListName, passListName))
            addLine(lines, 1, ("local %s = table.create(%s_size)"):format(passListName, passListName))
            addLine(lines, 1, ("for index = 1, %s_size do"):format(passListName))
            addLine(lines, 2, ("%s[index] = %s_QUEUE_PASS_%d[index]"):format(passListName, upper, passIndex))
            addLine(lines, 2, ("%s_QUEUE_PASS_%d[index] = nil"):format(upper, passIndex))
            addLine(lines, 1, "end")
        end

    end
    local passSuffix = if #passValueLists > 0 then ", " .. join(passValueLists) else ""
    if broadcasts then
        addLine(lines, 1, "if fullPayload ~= nil then")
        addLine(lines, 2, "for _, player in players do")
        addLine(lines, 3, ("local ok, failure = pcall(%s.FireClient, %s, player, InSync[player] and payloadToSend or fullPayload%s)"):format(remoteVar, remoteVar, passSuffix))
        addLine(lines, 3, "if not ok then")
        addLine(lines, 4, "if InSync[player] then LeaveBroadcast(player); Joining[player] = true end")
        addLine(lines, 4, ("%s_DROPPED += messageCount"):format(upper))
        addLine(lines, 4, "ReportError(failure)")
        addLine(lines, 3, "end")
        addLine(lines, 2, "end")
        addLine(lines, 1, "else")
        addLine(lines, 2, ("%s:%s(payloadToSend%s)"):format(remoteVar, fireMethod, passSuffix))
        addLine(lines, 1, "end")
        addLine(lines, 1, "if history ~= nil then BroadcastHistory = history end")
    else
        addLine(lines, 1, ("%s:%s(payloadToSend%s)"):format(remoteVar, fireMethod, passSuffix))
    end

    addLine(lines, 0, "end")
    addLine(lines, 0, "")
end

local function emitTargetQueue(lines: { string }, name: string, byteLimit: string, maxPassArgs: number, messageIdWidth: WidthInfo, maskBytes: number?)
    local compressed = maskBytes ~= nil
    -- A record is { payload, id, pass1, ... }; FireList and FireExcept share one between recipients.
    local source = [=[
local UPPER_TARGETS = {}
local UPPER_TARGET_IDS = {}
local UPPER_TARGET_COUNT = 0
local UPPER_TARGET_ARENA = create(DEFAULT_ARENA_CAPACITY)
COMPRESSION_DECL
local function FlushNAMETargets()
    if next(UPPER_TARGET_IDS) == nil then return end
    local pending = UPPER_TARGETS
    UPPER_TARGETS, UPPER_TARGET_COUNT = {}, 0
    table.clear(UPPER_TARGET_IDS)
    for player, queue in pending do
        local total = #queue
        local first = 1
        while first <= total do
            local last = first
            local bytes = RECORD_BYTES(first)
            while last < total and last - first + 1 < MAX_BATCH_MESSAGES do
                local nextBytes = bytes + RECORD_BYTES(last + 1)
                if nextBytes > BYTE_LIMIT then break end
                bytes = nextBytes
                last += 1
            end
            if bytesSLACK > len(UPPER_TARGET_ARENA) then
                UPPER_TARGET_ARENA = create(math.max(bytesSLACK, len(UPPER_TARGET_ARENA) * 2))
            end
            local arena = UPPER_TARGET_ARENA
            local offset = 0
            local index = first
            COMPRESSION_STATE
            while index <= last do
                local id = queue[index][2]
                local runEnd = index
                while runEnd < last and queue[runEnd + 1][2] == id do runEnd += 1 end
                local count = runEnd - index + 1
                local grouped = count * ID_BYTES > 2 * ID_BYTES + VarUIntSize(count)
                if grouped then
                    WRITER(arena, offset, SEGMENT_MARKER_ID)
                    WRITER(arena, offset + ID_BYTES, id)
                    offset = WriteVarUInt(arena, offset + 2 * ID_BYTES, count)
                end
                for recordIndex = index, runEnd do
                    if not grouped then
                        WRITER(arena, offset, id)
                        offset += ID_BYTES
                    end
                    local body = queue[recordIndex][1]
                    local bodyBytes = len(body) - ID_BYTES
                    COMPRESSION_BODY
                end
                index = runEnd + 1
            end
            local payload = create(offset)
            copy(payload, 0, arena, 0, offset)
            PASS_LISTS
            local ok, failure = pcall(NAME.FireClient, NAME, player, payloadPASS_ARGS)
            if not ok then
                COMPRESSION_ABORT
                UPPER_DROPPED += last - first + 1
                ReportError(failure)
            end
            first = last + 1
        end
    end
end
local function QueueNAMETarget(player, record)
    local queue = UPPER_TARGETS[player]
    if queue == nil then queue = {}; UPPER_TARGETS[player] = queue end
    queue[#queue + 1] = record
    UPPER_TARGET_IDS[record[2]] = true
    UPPER_TARGET_COUNT += 1
end
Players.PlayerRemoving:Connect(function(player)
    local queue = UPPER_TARGETS[player]
    if queue then UPPER_TARGET_COUNT -= #queue; UPPER_TARGETS[player] = nil end
    COMPRESSION_REMOVE
end)
]=]
    local passLists, passArgs = "", ""
    for field = 3, maxPassArgs + 2 do
        passLists ..= string.gsub([[local listEndFIELD = last
            while listEndFIELD >= first and queue[listEndFIELD][FIELD] == nil do listEndFIELD -= 1 end
            local listFIELD = table.create(listEndFIELD - first + 1)
            for slot = first, listEndFIELD do listFIELD[slot - first + 1] = queue[slot][FIELD] end
            ]], "FIELD", tostring(field))
        passArgs ..= (", list%d"):format(field)
    end
    local recordBytes = "len(queue[%1][1])"
    if compressed then recordBytes ..= " + (CompressionEvents[queue[%1][2]] ~= nil and 1 or 0)" end
    if name == "Unreliable" and maxPassArgs > 0 then
        for field = 3, maxPassArgs + 2 do recordBytes ..= (" + PassBytes(queue[%%1][%d])"):format(field) end
    end
    source = string.gsub(source, "RECORD_BYTES%((.-)%)", recordBytes)
    source = string.gsub(source, "PASS_LISTS", passLists)
    source = string.gsub(source, "PASS_ARGS", passArgs)
    source = string.gsub(source, "COMPRESSION_DECL", compressed and 'local TargetCompression = setmetatable({}, { __mode = "k" })' or "")
    source = string.gsub(source, "COMPRESSION_STATE", compressed and [[-- Until the client says it is listening, packets can be lost, so every batch starts a new history.
            local history = TargetCompression[player] or __nr_newHistory()]] or "")
    local copyBody = [[copy(arena, offset, body, ID_BYTES, bodyBytes)
                    offset += bodyBytes]]
    source = string.gsub(source, "COMPRESSION_BODY", compressed and [[local event = CompressionEvents[id]
                    if event ~= nil then
                        offset = __nr_compressTarget(history, id, queue[recordIndex], ID_BYTES, bodyBytes, event, arena, offset)
                    else
                        ]] .. copyBody .. "\n                    end" or copyBody)
    source = string.gsub(source, "SLACK", compressed and (" + %d"):format(maskBytes) or "")
    source = string.gsub(source, "COMPRESSION_ABORT", compressed and "if TargetCompression[player] then TargetCompression[player] = __nr_newHistory() end" or "")
    source = string.gsub(source, "COMPRESSION_REMOVE", compressed and "TargetCompression[player] = nil; LeaveBroadcast(player)" or "")
    source = string.gsub(source, "BYTE_LIMIT", byteLimit)
    source = string.gsub(source, "ID_BYTES", tostring(messageIdWidth.bytes))
    source = string.gsub(source, "WRITER", messageIdWidth.writer)
    source = string.gsub(source, "UPPER", string.upper(name))
    source = string.gsub(source, "NAME", name)
    for _, line in string.split(source, "\n") do
        if string.find(line, "%S") then lines[#lines + 1] = line end
    end
    addLine(lines, 0, "")
end

local function emitEventListener(
    lines: { string },
    isServer: boolean,
    prefix: string,
    remoteVar: string,
    maxPassArgs: number,
    messageIdWidth: WidthInfo,
    validateLevel: Analyzer.ValidateLevel,
    clientHistory: boolean -- Clients keep compression history between these batches.
)
    local upper = string.upper(prefix)
    if isServer then
        if maxPassArgs > 0 then
            addLine(lines, 0, ("local function Receive%s(player, payload, ...)"):format(prefix))
        else
            addLine(lines, 0, ("local function Receive%s(player, payload)"):format(prefix))
        end
    else
        if maxPassArgs > 0 then
            addLine(lines, 0, ("local function Receive%s(payload, ...)"):format(prefix))
        else
            addLine(lines, 0, ("local function Receive%s(payload)"):format(prefix))
        end
    end
    if isServer and clientHistory then
        addLine(lines, 1, "if payload == nil then TargetCompression[player] = __nr_newHistory(); LeaveBroadcast(player); Joining[player] = true; return end")
    end
    if isServer then
        addLine(lines, 1, "if not Admit(player, typeof(payload) == \"buffer\" and len(payload) or 0, 0) then return end")
    end
    addLine(lines, 1, "if typeof(payload) ~= \"buffer\" then")
    addLine(lines, 2, "return")
    addLine(lines, 1, "end")
    addLine(lines, 1, "local payloadLength = len(payload)")
    addLine(lines, 1, ("if payloadLength > %s then return end"):format(prefix == "Unreliable" and "MaxUnreliableBytes" or "MaxBatchBytes"))
    addLine(lines, 1, ("if payloadLength < %d then"):format(messageIdWidth.bytes))
    addLine(lines, 2, "return")
    addLine(lines, 1, "end")
    if maxPassArgs > 0 then
        local passTables: { string } = {}
        for passIndex = 1, maxPassArgs do
            passTables[#passTables + 1] = ("passTable%d"):format(passIndex)
        end
        addLine(lines, 1, ("local %s = ..."):format(join(passTables)))
    end
    addLine(lines, 1, "local offset = 0")
    addLine(lines, 1, "local remainingMessages = MAX_BATCH_MESSAGES")
    if isServer then
        addLine(lines, 1, "local decodeBudget = { remaining = MaxDecodeWork }")
    end
    if maxPassArgs > 0 then
        addLine(lines, 1, "local messageIndex = 0")
    end
    addLine(lines, 1, "while offset < payloadLength do")
    if messageIdWidth.bytes > 1 then
        addLine(lines, 2, ("if offset + %d > payloadLength then"):format(messageIdWidth.bytes))
        addLine(lines, 3, "return")
        addLine(lines, 2, "end")
    end
    addLine(lines, 2, ("local messageId = %s(payload, offset)"):format(messageIdWidth.reader))
    addLine(lines, 2, ("offset += %d"):format(messageIdWidth.bytes))
    addLine(lines, 2, "local segmentCount = 1")
    addLine(lines, 2, "local dispatch")
    addLine(lines, 2, "if messageId == SEGMENT_MARKER_ID then")
    if messageIdWidth.bytes > 1 then
        addLine(lines, 3, ("if offset + %d > payloadLength then"):format(messageIdWidth.bytes))
    else
        addLine(lines, 3, "if offset >= payloadLength then")
    end
    addLine(lines, 4, "return")
    addLine(lines, 3, "end")
    addLine(lines, 3, ("messageId = %s(payload, offset)"):format(messageIdWidth.reader))
    addLine(lines, 3, ("offset += %d"):format(messageIdWidth.bytes))
    addLine(lines, 3, ("dispatch = %s_DISPATCH[messageId]"):format(upper))
    addLine(lines, 3, "if dispatch == nil then")
    addLine(lines, 4, "return")
    addLine(lines, 3, "end")
    addLine(lines, 3, "segmentCount, offset = ReadVarUInt(payload, payloadLength, offset)")
    addLine(lines, 3, "if segmentCount < 1 then")
    addLine(lines, 4, "return")
    addLine(lines, 3, "end")
    addLine(lines, 2, "else")
    addLine(lines, 3, ("dispatch = %s_DISPATCH[messageId]"):format(upper))
    addLine(lines, 3, "if dispatch == nil then")
    addLine(lines, 4, "return")
    addLine(lines, 3, "end")
    addLine(lines, 2, "end")
    addLine(lines, 2, "if segmentCount > remainingMessages then return end")
    if isServer then
        addLine(lines, 2, "if not Admit(player, nil, segmentCount) then return end")
    end
    addLine(lines, 2, "remainingMessages -= segmentCount")
    addLine(lines, 2, "for _segmentIndex = 1, segmentCount do")
    if maxPassArgs > 0 then
        addLine(lines, 3, "messageIndex += 1")
        for passIndex = 1, maxPassArgs do
            addLine(lines, 3, ("local messagePass%d = nil"):format(passIndex))
            addLine(lines, 3, ("if type(passTable%d) == \"table\" then"):format(passIndex))
            addLine(lines, 4, ("messagePass%d = passTable%d[messageIndex]"):format(passIndex, passIndex))
            addLine(lines, 3, "end")
        end
    end

    local callArgs: { string } = {}
    if isServer then
        callArgs[#callArgs + 1] = "player"
    end
    callArgs[#callArgs + 1] = "payload"
    callArgs[#callArgs + 1] = "payloadLength"
    callArgs[#callArgs + 1] = "offset"
    if isServer then
        callArgs[#callArgs + 1] = "decodeBudget"
    end
    for passIndex = 1, maxPassArgs do
        callArgs[#callArgs + 1] = ("messagePass%d"):format(passIndex)
    end
    addLine(lines, 3, ("local nextOffset = dispatch(%s)"):format(join(callArgs)))
    do
        addLine(lines, 3, "if type(nextOffset) ~= \"number\" then")
        addLine(lines, 4, "return")
        addLine(lines, 3, "end")
        addLine(lines, 3, "if nextOffset < offset or nextOffset > payloadLength then")
        addLine(lines, 4, "return")
        addLine(lines, 3, "end")
    end
    addLine(lines, 3, "offset = nextOffset")
    addLine(lines, 2, "end")
    addLine(lines, 1, "end")
    local recovers = clientHistory and not isServer
    if recovers then addLine(lines, 1, "return true") end
    addLine(lines, 0, "end")
    addLine(lines, 0, ("%s.%s:Connect(function(...)"):format(remoteVar, isServer and "OnServerEvent" or "OnClientEvent"))
    addLine(lines, 1, ("local ok, failure = pcall(Receive%s, ...)"):format(prefix))
    addLine(lines, 1, "if not ok then ReportError(failure) end")
    if recovers then
        -- The rest of the batch was lost, so any remembered value may be out of date.
        addLine(lines, 1, "if failure ~= true then ReceiveCompression, ReceiveBroadcast = __nr_newHistory(), __nr_newHistory(); RequestHistory() end")
    end
    addLine(lines, 0, "end)")
    if recovers then addLine(lines, 0, "RequestHistory()") end
    addLine(lines, 0, "")
end

local function emitFunctionInvoke(
    lines: { string },
    isServer: boolean,
    maxPassArgs: number,
    messageIdWidth: WidthInfo,
    validateLevel: Analyzer.ValidateLevel
)
    if isServer then
        addLine(lines, 0, "FunctionRemote.OnServerInvoke = function(player, payload, ...)")
    else
        addLine(lines, 0, "FunctionRemote.OnClientInvoke = function(payload, ...)")
    end
    if isServer then
        addLine(lines, 1, "if not Admit(player, typeof(payload) == \"buffer\" and len(payload) or 0, 1) then error(ERR_BOUNDS) end")
    end
    addLine(lines, 1, "if typeof(payload) ~= \"buffer\" then")
    emitError(lines, 2, validateLevel, "Function payload must be a buffer", "ERR_TYPE")
    addLine(lines, 1, "end")
    addLine(lines, 1, "local payloadLength = len(payload)")
    addLine(lines, 1, "if payloadLength > MaxBatchBytes then error(ERR_BOUNDS) end")
    addLine(lines, 1, ("if payloadLength < %d then"):format(messageIdWidth.bytes))
    emitError(lines, 2, validateLevel, "Function payload too short", "ERR_BOUNDS")
    addLine(lines, 1, "end")
    addLine(lines, 1, ("local messageId = %s(payload, 0)"):format(messageIdWidth.reader))
    addLine(lines, 1, "local dispatch = FUNCTION_DISPATCH[messageId]")
    addLine(lines, 1, "if dispatch == nil then")
    emitError(lines, 2, validateLevel, "No function dispatch for message ID", "ERR_SCHEMA")
    addLine(lines, 1, "end")
    if maxPassArgs > 0 then
        addLine(lines, 1, "local passCount = select(\"#\", ...)")
    end
    local passArgs: { string } = {}
    for passIndex = 1, maxPassArgs do
        passArgs[#passArgs + 1] = ("pass%d"):format(passIndex)
    end
    if #passArgs > 0 then
        addLine(lines, 1, ("local %s = ..."):format(join(passArgs)))
    end
    local callArgs: { string } = {}
    if isServer then
        callArgs[#callArgs + 1] = "player"
    end
    callArgs[#callArgs + 1] = "payload"
    callArgs[#callArgs + 1] = "payloadLength"
    if maxPassArgs > 0 then
        callArgs[#callArgs + 1] = "passCount"
    end
    for passIndex = 1, maxPassArgs do
        callArgs[#callArgs + 1] = ("pass%d"):format(passIndex)
    end
    addLine(lines, 1, ("return dispatch(%s)"):format(join(callArgs)))
    addLine(lines, 0, "end")
    addLine(lines, 0, "")
end

local function emitCommonRuntimePreamble(lines: { string }, schema: Analyzer.AnalyzedSchema, isServer: boolean)
    addLine(lines, 0, "local RunService = game:GetService(\"RunService\")")
    addLine(lines, 0, "local ReplicatedStorage = game:GetService(\"ReplicatedStorage\")")
    if isServer then
        addLine(lines, 0, "local Players = game:GetService(\"Players\")")
        addLine(lines, 0, "-- Roblox can collect the last reference to a connected Player, which would empty the weak tables below.")
        addLine(lines, 0, "local ConnectedPlayers = {}")
        addLine(lines, 0, "Players.PlayerAdded:Connect(function(player) ConnectedPlayers[player] = true end)")
        addLine(lines, 0, "Players.PlayerRemoving:Connect(function(player) ConnectedPlayers[player] = nil end)")
        addLine(lines, 0, "for _, player in Players:GetPlayers() do ConnectedPlayers[player] = true end")
    end
    addLine(lines, 0, "")

    if isServer then
        addLine(lines, 0, "local function FindOrCreateRemote(className, remoteName)")
        addLine(lines, 1, "local existing = ReplicatedStorage:FindFirstChild(remoteName)")
        addLine(lines, 1, "if existing ~= nil then")
        addLine(lines, 2, "if existing.ClassName ~= className then")
        addLine(lines, 3, "error((\"Remote '%s' exists as '%s', expected '%s'\"):format(remoteName, existing.ClassName, className))")
        addLine(lines, 2, "end")
        addLine(lines, 2, "return existing")
        addLine(lines, 1, "end")
        addLine(lines, 1, "local remote = Instance.new(className)")
        addLine(lines, 1, "remote.Name = remoteName")
        addLine(lines, 1, "remote.Parent = ReplicatedStorage")
        addLine(lines, 1, "return remote")
        addLine(lines, 0, "end")
        addLine(lines, 0, "")
        addLine(lines, 0, ("local Reliable = FindOrCreateRemote(\"RemoteEvent\", %q) :: RemoteEvent"):format(schema.remoteScope .. "_RELIABLE"))
        addLine(lines, 0, ("local Unreliable = FindOrCreateRemote(\"UnreliableRemoteEvent\", %q) :: UnreliableRemoteEvent"):format(schema.remoteScope .. "_UNRELIABLE"))
        addLine(lines, 0, ("local FunctionRemote = FindOrCreateRemote(\"RemoteFunction\", %q) :: RemoteFunction"):format(schema.remoteScope .. "_FUNCTION"))
    else
        addLine(lines, 0, ("local Reliable = ReplicatedStorage:WaitForChild(%q) :: RemoteEvent"):format(schema.remoteScope .. "_RELIABLE"))
        addLine(lines, 0, ("local Unreliable = ReplicatedStorage:WaitForChild(%q) :: UnreliableRemoteEvent"):format(schema.remoteScope .. "_UNRELIABLE"))
        addLine(lines, 0, ("local FunctionRemote = ReplicatedStorage:WaitForChild(%q) :: RemoteFunction"):format(schema.remoteScope .. "_FUNCTION"))
    end

    addLine(lines, 0, "")
    addLine(lines, 0, "local function WithCount(...)")
    addLine(lines, 1, "return select(\"#\", ...), ...")
    addLine(lines, 0, "end")
    addLine(lines, 0, "")
    addLine(lines, 0, "local DEFAULT_BATCH_CAPACITY = 2048")
    addLine(lines, 0, ("local MAX_BATCH_MESSAGES = %s"):format(limitLiteral(schema.limits.MaxBatchMessages)))
    addLine(lines, 0, "local DEFAULT_ARENA_CAPACITY = 256")
    for _, name in { "MaxBatchBytes", "MaxUnreliableBytes", "MaxPollingMessages", "MaxDecodeWork" } do
        addLine(lines, 0, ("local %s = %s"):format(name, limitLiteral(schema.limits[name])))
    end
    addLine(lines, 0, "local LastErrorTime = -math.huge")
    addLine(lines, 0, "local function ReportError(message)")
    addLine(lines, 1, "local now = os.clock()")
    addLine(lines, 1, "if now - LastErrorTime >= 1 then LastErrorTime = now; warn(message) end")
    addLine(lines, 0, "end")
    if isServer then
        local metrics = { { "calls", "ReceiveCallBurst", "ReceiveCallsPerSecond" }, { "bytes", "ReceiveByteBurst", "ReceiveBytesPerSecond" }, { "messages", "ReceiveMessageBurst", "ReceiveMessagesPerSecond" } }
        local enabled = false
        for _, metric in metrics do
            if schema.limits[metric[2]] > 0 or schema.limits[metric[3]] > 0 then enabled = true end
        end
        addLine(lines, 0, "local ReceiveBudgets = setmetatable({}, { __mode = \"k\" })")
        addLine(lines, 0, "local function Admit(player, byteCost, messageCost)")
        if enabled then
            addLine(lines, 1, "local now = os.clock()")
            addLine(lines, 1, "local state = ReceiveBudgets[player]")
            addLine(lines, 1, "if state == nil then state = { time = now }; ReceiveBudgets[player] = state end")
            addLine(lines, 1, "local elapsed = math.max(0, now - state.time)")
            addLine(lines, 1, "state.time = now")
            for _, metric in metrics do
                local burst, rate = schema.limits[metric[2]], schema.limits[metric[3]]
                if burst > 0 or rate > 0 then
                    if burst == 0 then burst = rate end
                    if rate == 0 then rate = burst end
                    addLine(lines, 1, ("state.%s = math.min(%s, (state.%s or %s) + elapsed * %s)"):format(metric[1], burst, metric[1], burst, rate))
                    local cost = metric[1] == "calls" and "(byteCost ~= nil and 1 or 0)" or (metric[1] == "bytes" and "(byteCost or 0)" or "messageCost")
                    addLine(lines, 1, ("if state.%s < %s then return false end"):format(metric[1], cost))
                    addLine(lines, 1, ("state.%s -= %s"):format(metric[1], cost))
                end
            end
        end
        addLine(lines, 1, "return true")
        addLine(lines, 0, "end")
    end
    addLine(lines, 0, "local create = buffer.create")
    addLine(lines, 0, "local copy = buffer.copy")
    addLine(lines, 0, "local len = buffer.len")
    addLine(lines, 0, "local writeu8 = buffer.writeu8")
    addLine(lines, 0, "local writei8 = buffer.writei8")
    addLine(lines, 0, "local writeu16 = buffer.writeu16")
    addLine(lines, 0, "local writei16 = buffer.writei16")
    addLine(lines, 0, "local writeu32 = buffer.writeu32")
    addLine(lines, 0, "local writei32 = buffer.writei32")
    addLine(lines, 0, "local function writef16(payload, offset, value)")
    addLine(lines, 1, "local sign = 0")
    addLine(lines, 1, "if value < 0 or (value == 0 and 1 / value < 0) then")
    addLine(lines, 2, "sign = 32768")
    addLine(lines, 2, "value = -value")
    addLine(lines, 1, "end")
    addLine(lines, 1, "if value ~= value then")
    addLine(lines, 2, "writeu16(payload, offset, sign + 32256)")
    addLine(lines, 2, "return")
    addLine(lines, 1, "end")
    addLine(lines, 1, "if value == math.huge then")
    addLine(lines, 2, "writeu16(payload, offset, sign + 31744)")
    addLine(lines, 2, "return")
    addLine(lines, 1, "end")
    addLine(lines, 1, "if value == 0 then")
    addLine(lines, 2, "writeu16(payload, offset, sign)")
    addLine(lines, 2, "return")
    addLine(lines, 1, "end")
    addLine(lines, 1, "local fraction, exponent = math.frexp(value)")
    addLine(lines, 1, "local exp = exponent - 1")
    addLine(lines, 1, "local mant = fraction * 2 - 1")
    addLine(lines, 1, "local halfExp = exp + 15")
    addLine(lines, 1, "local halfMant")
    addLine(lines, 1, "if halfExp <= 0 then")
    addLine(lines, 2, "local scaled = value / (2 ^ -24)")
    addLine(lines, 2, "halfMant = math.floor(scaled)")
    addLine(lines, 2, "local remainder = scaled - halfMant")
    addLine(lines, 2, "if remainder > 0.5 or (remainder == 0.5 and halfMant % 2 ~= 0) then halfMant += 1 end")
    addLine(lines, 2, "writeu16(payload, offset, sign + halfMant)")
    addLine(lines, 2, "return")
    addLine(lines, 1, "end")
    addLine(lines, 1, "if halfExp >= 31 then")
    addLine(lines, 2, "writeu16(payload, offset, sign + 31744)")
    addLine(lines, 2, "return")
    addLine(lines, 1, "end")
    addLine(lines, 1, "local scaled = mant * 1024")
    addLine(lines, 1, "halfMant = math.floor(scaled)")
    addLine(lines, 1, "local remainder = scaled - halfMant")
    addLine(lines, 1, "if remainder > 0.5 or (remainder == 0.5 and halfMant % 2 ~= 0) then halfMant += 1 end")
    addLine(lines, 1, "if halfMant >= 1024 then")
    addLine(lines, 2, "halfMant = 0")
    addLine(lines, 2, "halfExp += 1")
    addLine(lines, 2, "if halfExp >= 31 then")
    addLine(lines, 3, "writeu16(payload, offset, sign + 31744)")
    addLine(lines, 3, "return")
    addLine(lines, 2, "end")
    addLine(lines, 1, "end")
    addLine(lines, 1, "writeu16(payload, offset, sign + halfExp * 1024 + halfMant)")
    addLine(lines, 0, "end")
    addLine(lines, 0, "")
    addLine(lines, 0, "local writef32 = buffer.writef32")
    addLine(lines, 0, "local writef64 = buffer.writef64")
    addLine(lines, 0, "local writestring = buffer.writestring")
    addLine(lines, 0, "local readu8 = buffer.readu8")
    addLine(lines, 0, "local readi8 = buffer.readi8")
    addLine(lines, 0, "local readu16 = buffer.readu16")
    addLine(lines, 0, "local readi16 = buffer.readi16")
    addLine(lines, 0, "local readu32 = buffer.readu32")
    addLine(lines, 0, "local readi32 = buffer.readi32")
    addLine(lines, 0, "local function readf16(payload, offset)")
    addLine(lines, 1, "local bits = readu16(payload, offset)")
    addLine(lines, 1, "local sign = if bit32.band(bits, 32768) ~= 0 then -1 else 1")
    addLine(lines, 1, "local exp = bit32.band(bit32.rshift(bits, 10), 31)")
    addLine(lines, 1, "local mant = bit32.band(bits, 1023)")
    addLine(lines, 1, "if exp == 0 then")
    addLine(lines, 2, "if mant == 0 then")
    addLine(lines, 3, "return sign * 0")
    addLine(lines, 2, "end")
    addLine(lines, 2, "return sign * (mant / 1024) * (2 ^ -14)")
    addLine(lines, 1, "end")
    addLine(lines, 1, "if exp == 31 then")
    addLine(lines, 2, "if mant == 0 then")
    addLine(lines, 3, "return sign * math.huge")
    addLine(lines, 2, "end")
    addLine(lines, 2, "return 0 / 0")
    addLine(lines, 1, "end")
    addLine(lines, 1, "return sign * (1 + mant / 1024) * (2 ^ (exp - 15))")
    addLine(lines, 0, "end")
    addLine(lines, 0, "")
    addLine(lines, 0, "local readf32 = buffer.readf32")
    addLine(lines, 0, "local readf64 = buffer.readf64")
    addLine(lines, 0, "local readstring = buffer.readstring")
    addLine(lines, 0, "local band = bit32.band")
    addLine(lines, 0, "local bor = bit32.bor")
    addLine(lines, 0, "local rshift = bit32.rshift")
    addLine(lines, 0, "local lshift = bit32.lshift")
    addLine(lines, 0, "")
end

local function generateRuntime(schema: Analyzer.AnalyzedSchema, isServer: boolean): string
    local validateLevel = schema.validateLevel
    local decodeStructMode = resolveDecodeStruct(schema.options)
    local messages: { MessageInfo } = {}
    local symbolByMessage: { [Analyzer.AnalyzedMessage]: string } = {}
    collectMessages(schema.root, schema.root.name, messages, symbolByMessage)
    local lines: { string } = {
        "--!strict",
        "--!native",
        "--!optimize 2",
        "--!nolint LocalShadow",
        "--#selene: allow(shadowing)",
        isServer and "-- Name: Server" or "-- Name: Client",
        isServer and "-- Purpose: Generated runtime for server networking" or "-- Purpose: Generated runtime for client networking",
        "-- Generated-by: NetRay-Compiler",
        "-- Version: "..Version,
        "",
    }

    addLine(lines, 0, "local Types = require(script.Parent.Types)")
    addLine(lines, 0, "type u8 = typeof(Types.u8)")
    addLine(lines, 0, "type i8 = typeof(Types.i8)")
    addLine(lines, 0, "type u16 = typeof(Types.u16)")
    addLine(lines, 0, "type i16 = typeof(Types.i16)")
    addLine(lines, 0, "type u32 = typeof(Types.u32)")
    addLine(lines, 0, "type i32 = typeof(Types.i32)")
    addLine(lines, 0, "type f16 = typeof(Types.f16)")
    addLine(lines, 0, "type f32 = typeof(Types.f32)")
    addLine(lines, 0, "type f64 = typeof(Types.f64)")
    addLine(lines, 0, ("type NetRoot = typeof(Types.%s)"):format(isServer and "NetServer" or "NetClient"))
    addLine(lines, 0, "type NetStats = typeof(Types.NetStats)")
    addLine(lines, 0, "type Connection = typeof(Types.Connection)")
    for structIndex = 1, #schema.structs do
        local structName = schema.structs[structIndex].name
        addLine(lines, 0, ("type %s = typeof(Types.%s)"):format(structName, structName))
    end
    for messageIndex = 1, #messages do
        local messageInfo = messages[messageIndex]
        local message = messageInfo.message
        local apiTypeName = isServer and messageServerApiTypeName(messageInfo.apiBase) or messageClientApiTypeName(messageInfo.apiBase)
        local callbackTypeName = isServer and messageServerCallbackTypeName(messageInfo.apiBase, message.category)
            or messageClientCallbackTypeName(messageInfo.apiBase, message.category)
        addLine(lines, 0, ("type %s = typeof(Types.%s)"):format(apiTypeName, apiTypeName))
        addLine(lines, 0, ("type %s = typeof(Types.%s)"):format(callbackTypeName, callbackTypeName))
    end
    addLine(lines, 0, "")

    emitCommonRuntimePreamble(lines, schema, isServer)

    addLine(lines, 0, "local ERR_BOUNDS = \"E_BOUNDS\"")
    addLine(lines, 0, "local ERR_SCHEMA = \"E_SCHEMA\"")
    addLine(lines, 0, "local ERR_TAG = \"E_TAG\"")
    addLine(lines, 0, "local ERR_TYPE = \"E_TYPE\"")
    addLine(lines, 0, "local ERR_PASS = \"E_PASS\"")
    addLine(lines, 0, "local SEGMENT_MARKER_ID = 0")
    addLine(lines, 0, "")

    addLine(lines, 0, "local function VarUIntSize(value)")
    addLine(lines, 1, "if value < 128 then return 1 end")
    addLine(lines, 1, "if value < 16384 then return 2 end")
    addLine(lines, 1, "if value < 2097152 then return 3 end")
    addLine(lines, 1, "if value < 268435456 then return 4 end")
    addLine(lines, 1, "return 5")
    addLine(lines, 0, "end")
    addLine(lines, 0, "")
    addLine(lines, 0, "local function WriteVarUInt(payload, offset, value)")
    addLine(lines, 1, "if value < 128 then")
    addLine(lines, 2, "writeu8(payload, offset, value)")
    addLine(lines, 2, "return offset + 1")
    addLine(lines, 1, "end")
    addLine(lines, 1, "if value < 16384 then")
    addLine(lines, 2, "writeu8(payload, offset, bor(band(value, 127), 128))")
    addLine(lines, 2, "writeu8(payload, offset + 1, band(rshift(value, 7), 127))")
    addLine(lines, 2, "return offset + 2")
    addLine(lines, 1, "end")
    addLine(lines, 1, "if value < 2097152 then")
    addLine(lines, 2, "writeu8(payload, offset, bor(band(value, 127), 128))")
    addLine(lines, 2, "writeu8(payload, offset + 1, bor(band(rshift(value, 7), 127), 128))")
    addLine(lines, 2, "writeu8(payload, offset + 2, band(rshift(value, 14), 127))")
    addLine(lines, 2, "return offset + 3")
    addLine(lines, 1, "end")
    addLine(lines, 1, "if value < 268435456 then")
    addLine(lines, 2, "writeu8(payload, offset, bor(band(value, 127), 128))")
    addLine(lines, 2, "writeu8(payload, offset + 1, bor(band(rshift(value, 7), 127), 128))")
    addLine(lines, 2, "writeu8(payload, offset + 2, bor(band(rshift(value, 14), 127), 128))")
    addLine(lines, 2, "writeu8(payload, offset + 3, band(rshift(value, 21), 127))")
    addLine(lines, 2, "return offset + 4")
    addLine(lines, 1, "end")
    addLine(lines, 1, "writeu8(payload, offset, bor(band(value, 127), 128))")
    addLine(lines, 1, "writeu8(payload, offset + 1, bor(band(rshift(value, 7), 127), 128))")
    addLine(lines, 1, "writeu8(payload, offset + 2, bor(band(rshift(value, 14), 127), 128))")
    addLine(lines, 1, "writeu8(payload, offset + 3, bor(band(rshift(value, 21), 127), 128))")
    addLine(lines, 1, "writeu8(payload, offset + 4, band(rshift(value, 28), 15))")
    addLine(lines, 1, "return offset + 5")
    addLine(lines, 0, "end")
    addLine(lines, 0, "")
    addLine(lines, 0, "local function ReadVarUInt(payload, payloadLength, offset)")
    addLine(lines, 1, "local next1 = offset + 1")
    addLine(lines, 1, "if next1 > payloadLength then error(ERR_BOUNDS) end")
    addLine(lines, 1, "local b1 = readu8(payload, offset)")
    addLine(lines, 1, "if b1 < 128 then return b1, next1 end")
    addLine(lines, 1, "local next2 = next1 + 1")
    addLine(lines, 1, "if next2 > payloadLength then error(ERR_BOUNDS) end")
    addLine(lines, 1, "local b2 = readu8(payload, next1)")
    addLine(lines, 1, "local value = band(b1, 127) + lshift(band(b2, 127), 7)")
    addLine(lines, 1, "if b2 < 128 then return value, next2 end")
    addLine(lines, 1, "local next3 = next2 + 1")
    addLine(lines, 1, "if next3 > payloadLength then error(ERR_BOUNDS) end")
    addLine(lines, 1, "local b3 = readu8(payload, next2)")
    addLine(lines, 1, "value += lshift(band(b3, 127), 14)")
    addLine(lines, 1, "if b3 < 128 then return value, next3 end")
    addLine(lines, 1, "local next4 = next3 + 1")
    addLine(lines, 1, "if next4 > payloadLength then error(ERR_BOUNDS) end")
    addLine(lines, 1, "local b4 = readu8(payload, next3)")
    addLine(lines, 1, "value += lshift(band(b4, 127), 21)")
    addLine(lines, 1, "if b4 < 128 then return value, next4 end")
    addLine(lines, 1, "local next5 = next4 + 1")
    addLine(lines, 1, "if next5 > payloadLength then error(ERR_BOUNDS) end")
    addLine(lines, 1, "local b5 = readu8(payload, next4)")
    addLine(lines, 1, "if b5 >= 16 then error(ERR_SCHEMA) end")
    addLine(lines, 1, "value += lshift(b5, 28)")
    addLine(lines, 1, "return value, next5")
    addLine(lines, 0, "end")
    addLine(lines, 0, "")

    addLine(lines, 0, "local function CreateConnection(disconnectFn: () -> ()): Connection")
    addLine(lines, 1, "local active = true")
    addLine(lines, 1, "local connection = {} :: any")
    addLine(lines, 1, "connection.Connected = true")
    addLine(lines, 1, "function connection:Disconnect()")
    addLine(lines, 2, "if not active then")
    addLine(lines, 3, "return")
    addLine(lines, 2, "end")
    addLine(lines, 2, "active = false")
    addLine(lines, 2, "connection.Connected = false")
    addLine(lines, 2, "disconnectFn()")
    addLine(lines, 1, "end")
    addLine(lines, 1, "return connection :: Connection")
    addLine(lines, 0, "end")
    addLine(lines, 0, "")

    local maxReliableId = 0
    local maxUnreliableId = 0
    local maxFunctionId = 0
    addLine(lines, 0, "local APIs = {}")
    for index = 1, #messages do
        local info = messages[index]
        local category = info.message.category
        if category == "reliable" then
            if info.message.id > maxReliableId then
                maxReliableId = info.message.id
            end
        elseif category == "unreliable" then
            if info.message.id > maxUnreliableId then
                maxUnreliableId = info.message.id
            end
        elseif category == "function" then
            if info.message.id > maxFunctionId then
                maxFunctionId = info.message.id
            end
        end
    end

    local reliableMessageIdWidth = getMessageIdWidthInfo(maxReliableId)
    local unreliableMessageIdWidth = getMessageIdWidthInfo(maxUnreliableId)
    local functionMessageIdWidth = getMessageIdWidthInfo(maxFunctionId)

    addLine(lines, 0, ("local MAX_RELIABLE_ID = %d"):format(maxReliableId))
    addLine(lines, 0, ("local MAX_UNRELIABLE_ID = %d"):format(maxUnreliableId))
    addLine(lines, 0, ("local MAX_FUNCTION_ID = %d"):format(maxFunctionId))
    addLine(lines, 0, "local RELIABLE_DISPATCH = table.create(MAX_RELIABLE_ID)")
    addLine(lines, 0, "local UNRELIABLE_DISPATCH = table.create(MAX_UNRELIABLE_ID)")
    addLine(lines, 0, "local FUNCTION_DISPATCH = table.create(MAX_FUNCTION_ID)")
    addLine(lines, 0, "")

    local hasCompression, clientHistory = false, false
    local outgoingMaskBytes: number? = nil
    for _, info in messages do
        if info.message.compression ~= nil then
            hasCompression = true
            clientHistory = clientHistory or canReceiveEvent(info.message.from, false)
            if canSendEvent(info.message.from, isServer) then outgoingMaskBytes = outgoingMaskBytes or 1 end
        end
    end
    if hasCompression then
        Compression.emit(lines)
        if clientHistory and not isServer then addLine(lines, 0, "local ReceiveCompression, ReceiveBroadcast = __nr_newHistory(), __nr_newHistory()") end
        if clientHistory and not isServer then
            addLine(lines, 0, "local LastHistoryRequest = -math.huge")
            addLine(lines, 0, "-- An empty call asks the server to start this client's compression history again with full values.")
            addLine(lines, 0, "local function RequestHistory()")
            addLine(lines, 1, "local now = os.clock()")
            addLine(lines, 1, "if now - LastHistoryRequest >= 1 then LastHistoryRequest = now; Reliable:FireServer() end")
            addLine(lines, 0, "end")
        end
        for _, info in messages do
            if info.message.compression ~= nil then
                local widths: { number } = {}
                if info.message.compression ~= "Repeat" then
                    for _, param in info.serializedParams do
                        Utilities.collectSectionWidths(param.type, schema.structByName, widths)
                    end
                end
                if info.message.compression == "Keyed" then
                    local first = info.serializedParams[1]
                    while first ~= nil and schema.structByName[first.type.kind] do
                        first = schema.structByName[first.type.kind].fields[1]
                    end
                    if first == nil or Types.INTEGER_RANGES[Utilities.normalizeTypeKind(first.type.kind)] == nil then
                        error(("%s: Keyed compression needs an integer as the first value"):format(info.fullName))
                    end
                end
                if info.message.compression == "Repeat" then
                    addLine(lines, 0, ("CompressionEvents[%d] = false"):format(info.message.id))
                else
                    local maskBytes = Compression.emitEvent(lines, info.message.id, widths, if info.message.compression == "Keyed" then widths[1] else 0)
                    if outgoingMaskBytes ~= nil then outgoingMaskBytes = math.max(outgoingMaskBytes, maskBytes) end
                end
            end
        end
    end

    emitQueue(
        lines,
        "Reliable",
        "Reliable",
        isServer and "FireAllClients" or "FireServer",
        schema.maxPassArgs.reliable,
        reliableMessageIdWidth,
        validateLevel,
        outgoingMaskBytes
    )
    emitQueue(
        lines,
        "Unreliable",
        "Unreliable",
        isServer and "FireAllClients" or "FireServer",
        schema.maxPassArgs.unreliable,
        unreliableMessageIdWidth,
        validateLevel
    )


    if isServer then
        emitTargetQueue(lines, "Reliable", "MaxBatchBytes", schema.maxPassArgs.reliable, reliableMessageIdWidth, outgoingMaskBytes)
        emitTargetQueue(lines, "Unreliable", "MaxUnreliableBytes", schema.maxPassArgs.unreliable, unreliableMessageIdWidth)
    end

    for index = 1, #messages do
        local info = messages[index]
        local symbol = info.symbol
        local message = info.message
        local messageIdWidth: WidthInfo
        if message.category == "reliable" then
            messageIdWidth = reliableMessageIdWidth
        elseif message.category == "unreliable" then
            messageIdWidth = unreliableMessageIdWidth
        else
            messageIdWidth = functionMessageIdWidth
        end
        local requestNeedsPassValidation = validateLevel ~= "Off" and #info.passthroughParams > 0
        local returnNeedsPassValidation = validateLevel ~= "Off" and #info.passthroughReturns > 0
        local includeRequestEncode = message.category == "function" or canSendEvent(message.from, isServer)
        local includeRequestDecode = message.category == "function" or canReceiveEvent(message.from, isServer)
        local messageIdConst = "MESSAGE_ID_" .. symbol
        local encodeRequestName = "Encode_" .. symbol
        local decodeRequestName = "Decode_" .. symbol
        local requestPassValidator = "ValidatePass_" .. symbol
        local handlerName = "Handler_" .. symbol
        local handlerTokenName = "HandlerToken_" .. symbol
        local responsePassValidator = "ValidateReturnPass_" .. symbol
        local encodeResponseName = "EncodeReturn_" .. symbol
        local decodeResponseName = "DecodeReturn_" .. symbol
        local apiTypeName = isServer and messageServerApiTypeName(info.apiBase) or messageClientApiTypeName(info.apiBase)
        local callbackTypeName = isServer and messageServerCallbackTypeName(info.apiBase, message.category)
            or messageClientCallbackTypeName(info.apiBase, message.category)
        local requestDecodePlans = buildDecodedParamPlans(info.serializedParams, schema.structByName, decodeStructMode)
        local requestDecodedVars = collectDecodedLeafNames(requestDecodePlans)
        local wireParams, wireStructs, wireFlags = info.serializedParams, schema.structByName, {}
        if message.compression == nil or message.compression == "Repeat" then -- The others compare each value's own bytes.
            wireParams, wireStructs, wireFlags = Utilities.packFlags(info.serializedParams, schema.structByName)
        end

        addLine(lines, 0, "do")
        addLine(lines, 0, ("local %s: %s = {} :: %s"):format(symbol, apiTypeName, apiTypeName))
        addLine(lines, 0, ("local %s = %d"):format(messageIdConst, message.id))
        addLine(lines, 0, "")

        if requestNeedsPassValidation then
            emitPassthroughValidator(lines, requestPassValidator, info.passthroughParams, validateLevel)
        end
        emitCodecFunctions(
            lines,
            encodeRequestName,
            decodeRequestName,
            messageIdConst,
            messageIdWidth,
            wireParams,
            info.fullName,
            validateLevel,
            wireStructs,
            includeRequestEncode and (isServer or message.category == "function"), -- Client events encode inline in Fire.
            includeRequestDecode,
            decodeStructMode,
            wireFlags
        )

        if message.category == "function" then
            if returnNeedsPassValidation then
                emitPassthroughValidator(lines, responsePassValidator, info.passthroughReturns, validateLevel)
            end
            local returnParams, returnStructs, returnFlags = Utilities.packFlags(info.serializedReturns, schema.structByName)
            emitCodecFunctions(
                lines,
                encodeResponseName,
                decodeResponseName,
                messageIdConst,
                messageIdWidth,
                returnParams,
                info.fullName .. " return",
                validateLevel,
                returnStructs,
                true,
                true,
                "Table",
                returnFlags
            )
        end

        local handlerReturnParams: { Ast.Param } = {}
        if message.category == "function" then
            handlerReturnParams = message.returns or {}
        end
        local handlerParams = expandDecodeParams(message.params, schema.structByName, decodeStructMode)
        local handlerType = callbackTypeExpr(handlerParams, isServer, handlerReturnParams)
        addLine(lines, 0, ("local %s: (%s)? = nil"):format(handlerName, handlerType))
        addLine(lines, 0, ("local %s = 0"):format(handlerTokenName))
        addLine(lines, 0, "")

        if message.category == "reliable" or message.category == "unreliable" then
            local methodName = isServer and "FireAll" or "Fire"
            local allParamSignature = typedParamList(message.params)
            local serializedNames = paramNames(info.serializedParams)
            local passthroughNames = paramNames(info.passthroughParams)
            local queueUpper = message.category == "unreliable" and "UNRELIABLE" or "RELIABLE"
            local queueName = message.category == "unreliable" and "Unreliable" or "Reliable"
            local categoryMaxPass = schema.maxPassArgs[message.category]
            local eventCallbackType = callbackTypeName
            local usesCanonicalLayout = paramsHaveVariableLength(wireParams, wireStructs)
            local canonicalFixedSize = usesCanonicalLayout and fixedBytesForCanonicalParams(wireParams, wireStructs) or 0
            local canUseFlatSize = (not usesCanonicalLayout) and canEmitFlatTopLevelSize(wireParams, wireStructs)
            local headerBytes = messageIdWidth.bytes + #wireFlags
            local canEmitFire = includeRequestEncode
            local canEmitOn = includeRequestDecode
            local skipName = "Skip_" .. symbol
            local eventCall = message.call or "ManySync"
            local eventIsSingle = eventCall == "SingleSync" or eventCall == "SingleAsync"
            local eventIsMany = eventCall == "ManySync" or eventCall == "ManyAsync"
            local eventIsAsync = eventCall == "SingleAsync" or eventCall == "ManyAsync"
            local eventIsPolling = eventCall == "Polling"
            local handlerListName = "Handlers_" .. symbol
            local handlerFreeSlotsName = "HandlerFreeSlots_" .. symbol
            local handlerCountName = "HandlerCount_" .. symbol

            local callbackArgs: { string } = {}
            if isServer then
                callbackArgs[#callbackArgs + 1] = "player"
            end
            local serializedIndex = 0
            local passthroughIndex = 0
            for paramIndex = 1, #message.params do
                local param = message.params[paramIndex]
                if param.type.kind == "passthrough" then
                    passthroughIndex += 1
                    callbackArgs[#callbackArgs + 1] = ("pass%d"):format(passthroughIndex)
                else
                    serializedIndex += 1
                    local leafNames = requestDecodePlans[serializedIndex].leafNames
                    for leafIndex = 1, #leafNames do
                        callbackArgs[#callbackArgs + 1] = leafNames[leafIndex]
                    end
                end
            end
            local callbackArgList = join(callbackArgs)

            local pollingHeadName = "PollHead_" .. symbol
            local pollingTailName = "PollTail_" .. symbol
            local pollingArgNames: { string } = {}
            if canEmitOn and isServer and message.rate ~= nil then
                addLine(lines, 0, 'local EventBudgets = setmetatable({}, { __mode = "k" })')
            end
            if canEmitOn and eventIsPolling then
                addLine(lines, 0, ("local %s = 1"):format(pollingHeadName))
                addLine(lines, 0, ("local %s = 0"):format(pollingTailName))
                for argIndex = 1, #callbackArgs do
                    local pollArgName = ("PollArg_%d_%s"):format(argIndex, symbol)
                    pollingArgNames[#pollingArgNames + 1] = pollArgName
                    addLine(lines, 0, ("local %s = table.create(DEFAULT_BATCH_CAPACITY)"):format(pollArgName))
                end
                addLine(lines, 0, "")
            end

            if canEmitOn and eventIsMany then
                addLine(lines, 0, ("local %s = {}"):format(handlerListName))
                addLine(lines, 0, ("local %s = {}"):format(handlerFreeSlotsName))
                addLine(lines, 0, ("local %s = 0"):format(handlerCountName))
                addLine(lines, 0, "")
            end

            if canEmitOn and (message.max ~= nil or requestNeedsPassValidation or (isServer and message.rate ~= nil and message.compression == nil)) then
                emitSkipFunction(lines, skipName, wireParams, info.fullName, validateLevel, wireStructs, wireFlags)
            end

            if canEmitFire then
                addLine(lines, 0, ("function %s.%s(%s): boolean"):format(symbol, methodName, allParamSignature))
                if requestNeedsPassValidation then
                    addLine(
                        lines,
                        1,
                        ("if not %s(%d%s%s) then"):format(
                            requestPassValidator,
                            #info.passthroughParams,
                            #passthroughNames > 0 and ", " or "",
                            join(passthroughNames)
                        )
                    )
                    emitError(lines, 2, validateLevel, info.fullName .. " passthrough arguments are invalid", "ERR_PASS")
                    addLine(lines, 1, "end")
                end
                local fireSizeState: EmitState = { tempIndex = 0 }
                local fireStringLenHints: { [string]: string } = {}
                if usesCanonicalLayout then
                    addLine(lines, 1, "local __nr_prefixSize = 0")
                    addLine(lines, 1, "local __nr_varSize = 0")
                    for serializedIndex = 1, #wireParams do
                        local serializedParam = wireParams[serializedIndex]
                        emitCanonicalSizeForType(
                            lines,
                            fireSizeState,
                            serializedParam.type,
                            serializedNames[serializedIndex],
                            info.fullName .. "." .. serializedParam.name,
                            "__nr_prefixSize",
                            "__nr_varSize",
                            1,
                            validateLevel,
                            wireStructs,
                            fireStringLenHints
                        )
                    end
                    if canonicalFixedSize == 0 then
                        addLine(lines, 1, ("local __nr_totalSize = %d + __nr_prefixSize + __nr_varSize"):format(headerBytes))
                    else
                        addLine(
                            lines,
                            1,
                            ("local __nr_totalSize = %d + __nr_prefixSize + %d + __nr_varSize"):format(
                                headerBytes,
                                canonicalFixedSize
                            )
                        )
                    end
                elseif canUseFlatSize then
                    emitFlatTopLevelSize(
                        lines,
                        fireSizeState,
                        wireParams,
                        serializedNames,
                        info.fullName,
                        "__nr_totalSize",
                        headerBytes,
                        validateLevel,
                        fireStringLenHints,
                        wireStructs
                    )
                else
                    addLine(lines, 1, ("local __nr_totalSize = %d"):format(headerBytes))
                    for serializedIndex = 1, #wireParams do
                        local serializedParam = wireParams[serializedIndex]
                        emitSizeForType(
                            lines,
                            fireSizeState,
                            serializedParam.type,
                            serializedNames[serializedIndex],
                            info.fullName .. "." .. serializedParam.name,
                            "__nr_totalSize",
                            1,
                            validateLevel,
                            wireStructs,
                            fireStringLenHints
                        )
                    end
                end

                local byteLimit = message.category == "unreliable" and "MaxUnreliableBytes" or "MaxBatchBytes"
                local compressionReserve = message.compression ~= nil and 1 or 0
                addLine(lines, 1, ("if __nr_totalSize > %s then %s_DROPPED += 1; ReportError(\"NetRay outgoing message exceeds byte limit\"); return false end"):format(compressionReserve == 1 and "(MaxBatchBytes - 1)" or byteLimit, queueUpper))
                if message.max ~= nil then
                    addLine(lines, 1, ("if __nr_totalSize - %d > %d then %s_DROPPED += 1; ReportError(%q); return false end"):format(messageIdWidth.bytes, message.max, queueUpper, info.fullName .. " exceeds max body bytes"))
                end
                if isServer then
                    -- Targeted messages flush after broadcasts, so an earlier Fire of this event has to leave now.
                    addLine(lines, 1, ("if %s_TARGET_IDS[%s] then Flush%s(); Flush%sTargets() end"):format(queueUpper, messageIdConst, queueName, queueName))
                end
                local batchReserve = outgoingMaskBytes ~= nil and message.category == "reliable" and " + RELIABLE_QUEUE_SIZE + 1" or ""
                local countsPassBytes = message.category == "unreliable" and categoryMaxPass > 0
                if countsPassBytes then
                    -- Each empty slot costs a byte.
                    local passBytes = { tostring(categoryMaxPass - #passthroughNames) }
                    for _, passName in passthroughNames do passBytes[#passBytes + 1] = ("PassBytes(%s)"):format(passName) end
                    addLine(lines, 1, ("local __nr_passBytes = %s"):format(table.concat(passBytes, " + ")))
                    batchReserve = " + UNRELIABLE_PASS_BYTES + __nr_passBytes"
                end
                addLine(lines, 1, ("if %s_QUEUE_SIZE >= MAX_BATCH_MESSAGES or %s_CURSOR + __nr_totalSize%s > %s then Flush%s() end"):format(queueUpper, queueUpper, batchReserve, byteLimit, queueName))
                addLine(lines, 1, ("local __nr_base = %s_CURSOR"):format(queueUpper))
                addLine(lines, 1, "local __nr_required = __nr_base + __nr_totalSize")
                addLine(lines, 1, ("if __nr_required > %s_ARENA_CAPACITY then"):format(queueUpper))
                addLine(lines, 2, ("local nextCapacity = math.max(DEFAULT_ARENA_CAPACITY, %s_ARENA_CAPACITY)"):format(queueUpper))
                addLine(lines, 2, "while nextCapacity < __nr_required do")
                addLine(lines, 3, "nextCapacity *= 2")
                addLine(lines, 2, "end")
                addLine(lines, 2, ("nextCapacity = math.min(nextCapacity, %s)"):format(byteLimit))
                addLine(lines, 2, "local nextArena = create(nextCapacity)")
                addLine(lines, 2, ("if %s_CURSOR > 0 then"):format(queueUpper))
                addLine(lines, 3, ("copy(nextArena, 0, %s_ARENA, 0, %s_CURSOR)"):format(queueUpper, queueUpper))
                addLine(lines, 2, "end")
                addLine(lines, 2, ("%s_ARENA = nextArena"):format(queueUpper))
                addLine(lines, 2, ("%s_ARENA_CAPACITY = nextCapacity"):format(queueUpper))
                addLine(lines, 1, "end")

                addLine(lines, 1, ("local __nr_payload = %s_ARENA"):format(queueUpper))
                addLine(lines, 1, ("%s(__nr_payload, __nr_base, %s)"):format(messageIdWidth.writer, messageIdConst))
                emitWriteFlags(lines, wireFlags, "__nr_payload", "__nr_base + ", messageIdWidth.bytes)
                local fireWriteState: EmitState = { tempIndex = fireSizeState.tempIndex }
                if usesCanonicalLayout then
                    addLine(lines, 1, ("local __nr_prefix = __nr_base + %d"):format(headerBytes))
                    addLine(lines, 1, "local __nr_fixed = __nr_prefix + __nr_prefixSize")
                    if canonicalFixedSize == 0 then
                        addLine(lines, 1, "local __nr_var = __nr_fixed")
                    else
                        addLine(lines, 1, ("local __nr_var = __nr_fixed + %d"):format(canonicalFixedSize))
                    end
                    for serializedIndex = 1, #wireParams do
                        local serializedParam = wireParams[serializedIndex]
                        emitWriteCanonicalForType(
                            lines,
                            fireWriteState,
                            serializedParam.type,
                            serializedNames[serializedIndex],
                            "__nr_payload",
                            "__nr_prefix",
                            "__nr_fixed",
                            "__nr_var",
                            1,
                            wireStructs,
                            fireStringLenHints
                        )
                    end
                else
                    addLine(lines, 1, ("local __nr_p = __nr_base + %d"):format(headerBytes))
                    emitWriteParamsWithFixedBlocks(
                        lines,
                        fireWriteState,
                        wireParams,
                        serializedNames,
                        "__nr_payload",
                        "__nr_p",
                        1,
                        wireStructs,
                        fireStringLenHints
                    )
                end
                addLine(lines, 1, ("%s_CURSOR = __nr_required"):format(queueUpper))
                addLine(lines, 1, ("%s_QUEUE_SIZE += 1"):format(queueUpper))
                if countsPassBytes then addLine(lines, 1, "UNRELIABLE_PASS_BYTES += __nr_passBytes") end
                addLine(lines, 1, ("%s_ENDS[%s_QUEUE_SIZE] = __nr_required"):format(queueUpper, queueUpper))
                addLine(lines, 1, ("%s_IDS[%s_QUEUE_SIZE] = %s"):format(queueUpper, queueUpper, messageIdConst))
                if categoryMaxPass > 0 then
                    addLine(lines, 1, ("local __nr_slot = %s_QUEUE_SIZE"):format(queueUpper))
                    for passIndex = 1, categoryMaxPass do
                        local passValueExpr = passIndex <= #passthroughNames and passthroughNames[passIndex] or "nil"
                        addLine(lines, 1, ("%s_QUEUE_PASS_%d[__nr_slot] = %s"):format(queueUpper, passIndex, passValueExpr))
                    end
                end
                if isServer and message.compression ~= nil then addLine(lines, 1, "RELIABLE_COMPRESSED = true") end
                addLine(lines, 1, "return true")
                addLine(lines, 0, "end")
                addLine(lines, 0, "")
            end

            if canEmitFire and isServer then
                local fireSignatureParts: { string } = { "player: Player" }
                local fireListSignatureParts: { string } = { "players: { Player }" }
                local fireExceptSignatureParts: { string } = { "excludedPlayer: Player" }
                for paramIndex = 1, #message.params do
                    local param = message.params[paramIndex]
                    local typedParam = ("%s: %s"):format(Utilities.localParamName(param), toLuauType(param.type))
                    fireSignatureParts[#fireSignatureParts + 1] = typedParam
                    fireListSignatureParts[#fireListSignatureParts + 1] = typedParam
                    fireExceptSignatureParts[#fireExceptSignatureParts + 1] = typedParam
                end

                local function emitRecord()
                    if requestNeedsPassValidation then
                        addLine(
                            lines,
                            1,
                            ("if not %s(%d%s%s) then"):format(
                                requestPassValidator,
                                #info.passthroughParams,
                                #passthroughNames > 0 and ", " or "",
                                join(passthroughNames)
                            )
                        )
                        emitError(lines, 2, validateLevel, info.fullName .. " passthrough arguments are invalid", "ERR_PASS")
                        addLine(lines, 1, "end")
                    end
                    addLine(lines, 1, ("local __nr_payload = %s(%s)"):format(encodeRequestName, join(serializedNames)))
                    local targetLimit = message.category == "unreliable" and "MaxUnreliableBytes" or (message.compression ~= nil and "(MaxBatchBytes - 1)" or "MaxBatchBytes")
                    addLine(lines, 1, ("if len(__nr_payload) > %s then %s_DROPPED += 1; ReportError(\"NetRay outgoing message exceeds byte limit\"); return false end"):format(targetLimit, queueUpper))
                    if message.max ~= nil then
                        addLine(lines, 1, ("if len(__nr_payload) - %d > %d then %s_DROPPED += 1; return false end"):format(messageIdWidth.bytes, message.max, queueUpper))
                    end
                    local record = { "__nr_payload", messageIdConst }
                    if categoryMaxPass > 0 then
                        table.move(passthroughNames, 1, #passthroughNames, #record + 1, record)
                    end
                    addLine(lines, 1, ("local __nr_record = { %s }"):format(join(record)))
                end

                addLine(lines, 0, ("function %s.Fire(%s): boolean"):format(symbol, join(fireSignatureParts)))
                addLine(lines, 1, "if typeof(player) ~= \"Instance\" or not player:IsA(\"Player\") then")
                emitError(lines, 2, validateLevel, info.fullName .. " Fire requires Player", "ERR_TYPE")
                addLine(lines, 1, "end")
                emitRecord()
                addLine(lines, 1, ("Queue%sTarget(player, __nr_record)"):format(queueName))
                addLine(lines, 1, "return true")
                addLine(lines, 0, "end")
                addLine(lines, 0, "")

                addLine(lines, 0, ("function %s.FireList(%s): boolean"):format(symbol, join(fireListSignatureParts)))
                addLine(lines, 1, "if type(players) ~= \"table\" then")
                emitError(lines, 2, validateLevel, info.fullName .. " FireList requires {Player}", "ERR_TYPE")
                addLine(lines, 1, "end")
                emitRecord()
                if message.compression ~= nil then addLine(lines, 1, "__nr_record.shared = true") end
                addLine(lines, 1, "for __nr_index = 1, #players do")
                addLine(lines, 2, "local __nr_target = players[__nr_index]")
                addLine(lines, 2, "if typeof(__nr_target) ~= \"Instance\" or not __nr_target:IsA(\"Player\") then")
                emitError(lines, 3, validateLevel, info.fullName .. " FireList requires Player values", "ERR_TYPE")
                addLine(lines, 2, "end")
                addLine(lines, 2, ("Queue%sTarget(__nr_target, __nr_record)"):format(queueName))
                addLine(lines, 1, "end")
                addLine(lines, 1, "return true")
                addLine(lines, 0, "end")
                addLine(lines, 0, "")

                addLine(lines, 0, ("function %s.FireExcept(%s): boolean"):format(symbol, join(fireExceptSignatureParts)))
                addLine(lines, 1, "if typeof(excludedPlayer) ~= \"Instance\" or not excludedPlayer:IsA(\"Player\") then")
                emitError(lines, 2, validateLevel, info.fullName .. " FireExcept requires Player", "ERR_TYPE")
                addLine(lines, 1, "end")
                emitRecord()
                if message.compression ~= nil then addLine(lines, 1, "__nr_record.shared = true") end
                addLine(lines, 1, "for _, __nr_target in Players:GetPlayers() do")
                addLine(lines, 2, "if __nr_target ~= excludedPlayer then")
                addLine(lines, 3, ("Queue%sTarget(__nr_target, __nr_record)"):format(queueName))
                addLine(lines, 2, "end")
                addLine(lines, 1, "end")
                addLine(lines, 1, "return true")
                addLine(lines, 0, "end")
                addLine(lines, 0, "")
            end

            if canEmitOn then
                if eventIsPolling then
                    addLine(lines, 0, ("function %s.Iter()"):format(symbol))
                    addLine(lines, 1, "return function()")
                    addLine(lines, 2, ("local __nr_head = %s"):format(pollingHeadName))
                    addLine(lines, 2, ("if __nr_head > %s then"):format(pollingTailName))
                    addLine(lines, 3, "return nil")
                    addLine(lines, 2, "end")
                    addLine(lines, 2, schema.limits.MaxPollingMessages == 0 and "local __nr_slot = __nr_head" or "local __nr_slot = (__nr_head - 1) % MaxPollingMessages + 1")
                    local pollReturnVars: { string } = {}
                    for argIndex = 1, #pollingArgNames do
                        local pollVarName = ("__nr_arg%d"):format(argIndex)
                        pollReturnVars[#pollReturnVars + 1] = pollVarName
                        addLine(lines, 2, ("local %s = %s[__nr_slot]"):format(pollVarName, pollingArgNames[argIndex]))
                        addLine(lines, 2, ("%s[__nr_slot] = nil"):format(pollingArgNames[argIndex]))
                    end
                    addLine(lines, 2, ("%s = __nr_head + 1"):format(pollingHeadName))
                    addLine(lines, 2, ("if %s > %s then"):format(pollingHeadName, pollingTailName))
                    addLine(lines, 3, ("%s = 1"):format(pollingHeadName))
                    addLine(lines, 3, ("%s = 0"):format(pollingTailName))
                    addLine(lines, 2, "end")
                    if #pollReturnVars > 0 then
                        addLine(lines, 2, ("return __nr_head, %s"):format(join(pollReturnVars)))
                    else
                        addLine(lines, 2, "return __nr_head")
                    end
                    addLine(lines, 1, "end")
                    addLine(lines, 0, "end")
                    addLine(lines, 0, "")
                elseif eventIsSingle then
                    addLine(lines, 0, ("function %s.On(callback: %s): Connection"):format(symbol, eventCallbackType))
                    addLine(lines, 1, "if type(callback) ~= \"function\" then error(ERR_TYPE) end")
                    addLine(lines, 1, ("%s += 1"):format(handlerTokenName))
                    addLine(lines, 1, ("local token = %s"):format(handlerTokenName))
                    addLine(lines, 1, ("%s = callback"):format(handlerName))
                    addLine(lines, 1, "return CreateConnection(function()")
                    addLine(lines, 2, ("if %s == token then"):format(handlerTokenName))
                    addLine(lines, 3, ("%s += 1"):format(handlerTokenName))
                    addLine(lines, 3, ("%s = nil"):format(handlerName))
                    addLine(lines, 2, "end")
                    addLine(lines, 1, "end)")
                    addLine(lines, 0, "end")
                    addLine(lines, 0, "")
                elseif eventIsMany then
                    addLine(lines, 0, ("function %s.On(callback: %s): Connection"):format(symbol, eventCallbackType))
                    addLine(lines, 1, "if type(callback) ~= \"function\" then error(ERR_TYPE) end")
                    addLine(lines, 1, ("local slot = %s[#%s]"):format(handlerFreeSlotsName, handlerFreeSlotsName))
                    addLine(lines, 1, ("while slot ~= nil and slot > %s do"):format(handlerCountName))
                    addLine(lines, 2, ("%s[#%s] = nil"):format(handlerFreeSlotsName, handlerFreeSlotsName))
                    addLine(lines, 2, ("slot = %s[#%s]"):format(handlerFreeSlotsName, handlerFreeSlotsName))
                    addLine(lines, 1, "end")
                    addLine(lines, 1, "if slot == nil then")
                    addLine(lines, 2, ("%s += 1"):format(handlerCountName))
                    addLine(lines, 2, ("slot = %s"):format(handlerCountName))
                    addLine(lines, 1, "else")
                    addLine(lines, 2, ("%s[#%s] = nil"):format(handlerFreeSlotsName, handlerFreeSlotsName))
                    addLine(lines, 1, "end")
                    addLine(lines, 1, ("%s[slot] = callback"):format(handlerListName))
                    addLine(lines, 1, "return CreateConnection(function()")
                    addLine(lines, 2, "-- Stable slots keep disconnection safe during dispatch; On reuses holes.")
                    addLine(lines, 2, ("%s[slot] = nil"):format(handlerListName))
                    addLine(lines, 2, ("if slot == %s then"):format(handlerCountName))
                    addLine(lines, 3, ("while %s > 0 and %s[%s] == nil do"):format(handlerCountName, handlerListName, handlerCountName))
                    addLine(lines, 4, ("%s -= 1"):format(handlerCountName))
                    addLine(lines, 3, "end")
                    addLine(lines, 2, "else")
                    addLine(lines, 3, ("%s[#%s + 1] = slot"):format(handlerFreeSlotsName, handlerFreeSlotsName))
                    addLine(lines, 2, "end")
                    addLine(lines, 1, "end)")
                    addLine(lines, 0, "end")
                    addLine(lines, 0, "")
                end
            end

            if canEmitOn then
                local dispatchVar = message.category == "unreliable" and "UNRELIABLE_DISPATCH" or "RELIABLE_DISPATCH"
                local signatureArgs: { string } = {}
                if isServer then
                    signatureArgs[#signatureArgs + 1] = "player"
                end
                signatureArgs[#signatureArgs + 1] = "payload"
                signatureArgs[#signatureArgs + 1] = "payloadLength"
                signatureArgs[#signatureArgs + 1] = "offset"
                if isServer then
                    signatureArgs[#signatureArgs + 1] = "decodeBudget"
                end
                for passIndex = 1, categoryMaxPass do
                    signatureArgs[#signatureArgs + 1] = ("pass%d"):format(passIndex)
                end

                addLine(lines, 0, ("%s[%d] = function(%s)"):format(dispatchVar, message.id, join(signatureArgs)))
                local decodeBudgetArg = if isServer then ", decodeBudget" else ""
                if message.max ~= nil and message.compression == nil then
                    addLine(lines, 1, ("local bodyEnd = %s(payload, payloadLength, offset%s)"):format(skipName, decodeBudgetArg))
                    addLine(lines, 1, ("if bodyEnd - offset > %d then return bodyEnd end"):format(message.max))
                end
                if isServer and message.rate ~= nil and message.compression == nil then
                    addLine(lines, 1, "local now = os.clock()")
                    addLine(lines, 1, "local budget = EventBudgets[player]")
                    addLine(lines, 1, ("if budget == nil then budget = { time = now, tokens = %s }; EventBudgets[player] = budget end"):format(tostring(message.burst)))
                    addLine(lines, 1, ("budget.tokens = math.min(%s, budget.tokens + math.max(0, now - budget.time) * %s)"):format(tostring(message.burst), tostring(message.rate)))
                    addLine(lines, 1, "budget.time = now")
                    addLine(lines, 1, ("if budget.tokens < 1 then return %s(payload, payloadLength, offset%s) end"):format(skipName, decodeBudgetArg))
                    addLine(lines, 1, "budget.tokens -= 1")
                end
                if requestNeedsPassValidation then
                    local passVarsForValidation: { string } = { tostring(#info.passthroughParams) }
                    for passIndex = 1, #info.passthroughParams do
                        passVarsForValidation[#passVarsForValidation + 1] = ("pass%d"):format(passIndex)
                    end
                    addLine(lines, 1, ("if not %s(%s) then"):format(requestPassValidator, join(passVarsForValidation)))
                    addLine(lines, 2, ("return %s(payload, payloadLength, offset%s)"):format(skipName, decodeBudgetArg))
                    addLine(lines, 1, "end")
                end

                local decodeResultVars: { string } = {}
                for idxVar = 1, #requestDecodedVars do
                    decodeResultVars[#decodeResultVars + 1] = requestDecodedVars[idxVar]
                end
                decodeResultVars[#decodeResultVars + 1] = "nextOffset"
                if message.compression ~= nil then
                    addLine(lines, 1, "if offset >= payloadLength then error(ERR_BOUNDS) end")
                    addLine(lines, 1, "local mode = readu8(payload, offset)")
                    if isServer then
                        addLine(lines, 1, "local history = decodeBudget.compression")
                        addLine(lines, 1, "if history == nil then history = __nr_newHistory(); decodeBudget.compression = history end")
                    else
                        addLine(lines, 1, "local history = ReceiveCompression")
                        addLine(lines, 1, "if mode >= 4 then mode -= 4; history = ReceiveBroadcast end")
                    end
                    addLine(lines, 1, ("local %s"):format(join(decodeResultVars)))
                    addLine(lines, 1, "if mode == 0 or mode == 3 then")
                    if message.max ~= nil then
                        addLine(lines, 2, ("local bodyEnd = %s(payload, payloadLength, offset + 1%s)"):format(skipName, decodeBudgetArg))
                        addLine(lines, 2, ("if bodyEnd - offset - 1 > %d then error(ERR_BOUNDS) end"):format(message.max))
                    end
                    addLine(lines, 2, ("%s = %s(payload, payloadLength, offset + 1%s)"):format(join(decodeResultVars), decodeRequestName, decodeBudgetArg))
                    addLine(lines, 2, ("__nr_commitFull(history, %s, payload, offset + 1, nextOffset - offset - 1, mode == 3)"):format(
                        if message.compression == "Keyed" then ("__nr_baselineId(%d, payload, offset + 1, CompressionEvents[%d].key)"):format(message.id, message.id) else tostring(message.id)
                    ))
                    addLine(lines, 1, "else")
                    addLine(lines, 2, ("local body, incomingNext = __nr_decompress(history, %d, payload, offset, CompressionEvents[%d], mode)"):format(message.id, message.id))
                    addLine(lines, 2, if isServer then 'if body == nil then error("Missing compression baseline") end' else "if body == nil then RequestHistory(); return incomingNext end")
                    if message.max ~= nil then
                        addLine(lines, 2, ("if len(body) > %d then error(ERR_BOUNDS) end"):format(message.max))
                    end
                    addLine(lines, 2, ("%s = %s(body, len(body), 0%s)"):format(join(decodeResultVars), decodeRequestName, decodeBudgetArg))
                    addLine(lines, 2, "if nextOffset ~= len(body) then error(ERR_BOUNDS) end")
                    addLine(lines, 2, "nextOffset = incomingNext")
                    addLine(lines, 1, "end")
                else
                    addLine(lines, 1, ("local %s = %s(payload, payloadLength, offset%s)"):format(join(decodeResultVars), decodeRequestName, decodeBudgetArg))
                end

                if isServer and message.rate ~= nil and message.compression ~= nil then
                    addLine(lines, 1, "local now = os.clock()")
                    addLine(lines, 1, "local budget = EventBudgets[player]")
                    addLine(lines, 1, ("if budget == nil then budget = { time = now, tokens = %s }; EventBudgets[player] = budget end"):format(tostring(message.burst)))
                    addLine(lines, 1, ("budget.tokens = math.min(%s, budget.tokens + math.max(0, now - budget.time) * %s)"):format(tostring(message.burst), tostring(message.rate)))
                    addLine(lines, 1, "budget.time = now")
                    addLine(lines, 1, "if budget.tokens < 1 then return nextOffset end")
                    addLine(lines, 1, "budget.tokens -= 1")
                end
                if message.max ~= nil and message.compression == nil then
                    addLine(lines, 1, ("if nextOffset - offset > %d then return nextOffset end"):format(message.max))
                end
                if eventIsPolling then
                    addLine(lines, 1, ("if %s - %s + 1 >= MaxPollingMessages then return nextOffset end"):format(pollingTailName, pollingHeadName))
                    addLine(lines, 1, ("local __nr_tail = %s + 1"):format(pollingTailName))
                    addLine(lines, 1, ("%s = __nr_tail"):format(pollingTailName))
                    addLine(lines, 1, schema.limits.MaxPollingMessages == 0 and "local __nr_slot = __nr_tail" or "local __nr_slot = (__nr_tail - 1) % MaxPollingMessages + 1")
                    for argIndex = 1, #pollingArgNames do
                        addLine(lines, 1, ("%s[__nr_slot] = %s"):format(pollingArgNames[argIndex], callbackArgs[argIndex]))
                    end
                    addLine(lines, 1, "return nextOffset")
                elseif eventIsSingle then
                    addLine(lines, 1, ("local callback = %s"):format(handlerName))
                    addLine(lines, 1, "if callback == nil then")
                    addLine(lines, 2, "return nextOffset")
                    addLine(lines, 1, "end")
                    if eventIsAsync then
                        if #callbackArgs > 0 then
                            addLine(lines, 1, ("task.spawn(callback, %s)"):format(callbackArgList))
                        else
                            addLine(lines, 1, "task.spawn(callback)")
                        end
                    else
                        if #callbackArgs > 0 then
                            addLine(lines, 1, (hasCompression and not isServer and message.category == "reliable" and "task.spawn(xpcall, callback, ReportError, %s)" or "xpcall(callback, ReportError, %s)"):format(callbackArgList))
                        else
                            addLine(lines, 1, hasCompression and not isServer and message.category == "reliable" and "task.spawn(xpcall, callback, ReportError)" or "xpcall(callback, ReportError)")
                        end
                    end
                    addLine(lines, 1, "return nextOffset")
                elseif eventIsMany then
                    addLine(lines, 1, ("for __nr_index = 1, %s do"):format(handlerCountName))
                    addLine(lines, 2, ("local callback = %s[__nr_index]"):format(handlerListName))
                    addLine(lines, 2, "if callback ~= nil then")
                    if eventIsAsync then
                        if #callbackArgs > 0 then
                            addLine(lines, 3, ("task.spawn(callback, %s)"):format(callbackArgList))
                        else
                            addLine(lines, 3, "task.spawn(callback)")
                        end
                    else
                        if #callbackArgs > 0 then
                            addLine(lines, 3, (hasCompression and not isServer and message.category == "reliable" and "task.spawn(xpcall, callback, ReportError, %s)" or "xpcall(callback, ReportError, %s)"):format(callbackArgList))
                        else
                            addLine(lines, 3, hasCompression and not isServer and message.category == "reliable" and "task.spawn(xpcall, callback, ReportError)" or "xpcall(callback, ReportError)")
                        end
                    end
                    addLine(lines, 2, "end")
                    addLine(lines, 1, "end")
                    addLine(lines, 1, "return nextOffset")
                else
                    addLine(lines, 1, "return nextOffset")
                end
                addLine(lines, 0, "end")
                addLine(lines, 0, "")
            end
        elseif message.category == "function" then
            local serializedNames = paramNames(info.serializedParams)
            local passthroughNames = paramNames(info.passthroughParams)
            local allReturnNames = paramNames(message.returns or {})
            local passthroughReturnNames = paramNames(info.passthroughReturns)
            local functionCallbackType = callbackTypeName
            local functionReturnType = returnTypeExpr(message.returns or {})

            addLine(lines, 0, ("function %s.On(callback: %s): Connection"):format(symbol, functionCallbackType))
            addLine(lines, 1, "if type(callback) ~= \"function\" then error(ERR_TYPE) end")
            addLine(lines, 1, ("%s += 1"):format(handlerTokenName))
            addLine(lines, 1, ("local token = %s"):format(handlerTokenName))
            addLine(lines, 1, ("%s = callback"):format(handlerName))
            addLine(lines, 1, "return CreateConnection(function()")
            addLine(lines, 2, ("if %s == token then"):format(handlerTokenName))
            addLine(lines, 3, ("%s += 1"):format(handlerTokenName))
            addLine(lines, 3, ("%s = nil"):format(handlerName))
            addLine(lines, 2, "end")
            addLine(lines, 1, "end)")
            addLine(lines, 0, "end")
            addLine(lines, 0, "")

            local callSignature: { string } = {}
            if isServer then
                callSignature[#callSignature + 1] = "player: Player"
            end
            for indexParam = 1, #message.params do
                local param = message.params[indexParam]
                callSignature[#callSignature + 1] = ("%s: %s"):format(Utilities.localParamName(param), toLuauType(param.type))
            end
            addLine(lines, 0, ("function %s.Call(%s): %s"):format(symbol, join(callSignature), functionReturnType))
            if isServer then
                addLine(lines, 1, "if typeof(player) ~= \"Instance\" or not player:IsA(\"Player\") then")
                emitError(lines, 2, validateLevel, info.fullName .. " server call requires Player", "ERR_TYPE")
                addLine(lines, 1, "end")
            end
            if requestNeedsPassValidation then
                addLine(
                    lines,
                    1,
                    ("if not %s(%d%s%s) then"):format(
                        requestPassValidator,
                        #info.passthroughParams,
                        #passthroughNames > 0 and ", " or "",
                        join(passthroughNames)
                    )
                )
                emitError(lines, 2, validateLevel, info.fullName .. " passthrough arguments are invalid", "ERR_PASS")
                addLine(lines, 1, "end")
            end
            addLine(lines, 1, ("local requestPayload = %s(%s)"):format(encodeRequestName, join(serializedNames)))

            local responseCaptureVars: { string } = { "responseCount", "responsePayload" }
            for passIndex = 1, #passthroughReturnNames do
                responseCaptureVars[#responseCaptureVars + 1] = ("responsePass%d"):format(passIndex)
            end

            local invokeArgs: { string } = {}
            if isServer then
                invokeArgs[#invokeArgs + 1] = "player"
            end
            invokeArgs[#invokeArgs + 1] = "requestPayload"
            for passIndex = 1, #passthroughNames do
                invokeArgs[#invokeArgs + 1] = passthroughNames[passIndex]
            end

            if isServer then
                addLine(lines, 1, ("local %s = WithCount(FunctionRemote:InvokeClient(%s))"):format(join(responseCaptureVars), join(invokeArgs)))
            else
                addLine(lines, 1, ("local %s = WithCount(FunctionRemote:InvokeServer(%s))"):format(join(responseCaptureVars), join(invokeArgs)))
            end
            addLine(lines, 1, "if responseCount < 1 then")
            emitError(lines, 2, validateLevel, info.fullName .. " function response missing payload", "ERR_SCHEMA")
            addLine(lines, 1, "end")
            if #passthroughReturnNames > 0 then
                addLine(lines, 1, "local responsePassCount = responseCount - 1")
            end

            if returnNeedsPassValidation then
                local passValidationArgs: { string } = { "responsePassCount" }
                for passIndex = 1, #passthroughReturnNames do
                    passValidationArgs[#passValidationArgs + 1] = ("responsePass%d"):format(passIndex)
                end
                addLine(lines, 1, ("if not %s(%s) then"):format(responsePassValidator, join(passValidationArgs)))
                emitError(lines, 2, validateLevel, info.fullName .. " return passthrough is invalid", "ERR_PASS")
                addLine(lines, 1, "end")
            end
            addLine(lines, 1, "if typeof(responsePayload) ~= \"buffer\" then")
            emitError(lines, 2, validateLevel, info.fullName .. " function response payload must be buffer", "ERR_TYPE")
            addLine(lines, 1, "end")
            addLine(lines, 1, "local responseLength = len(responsePayload)")
            addLine(lines, 1, "if responseLength > MaxBatchBytes then error(ERR_BOUNDS) end")
            addLine(lines, 1, ("if responseLength < %d then"):format(messageIdWidth.bytes))
            emitError(lines, 2, validateLevel, info.fullName .. " function response payload too short", "ERR_BOUNDS")
            addLine(lines, 1, "end")
            addLine(lines, 1, ("local responseId = %s(responsePayload, 0)"):format(messageIdWidth.reader))
            addLine(lines, 1, ("if responseId ~= %s then"):format(messageIdConst))
            emitError(lines, 2, validateLevel, info.fullName .. " function response message ID mismatch", "ERR_SCHEMA")
            addLine(lines, 1, "end")

            local decodedReturnVars: { string } = {}
            for indexReturn = 1, #info.serializedReturns do
                decodedReturnVars[#decodedReturnVars + 1] = ("decoded_%s"):format(sanitizeIdentifier(info.serializedReturns[indexReturn].name))
            end
            local decodeReturnCapture: { string } = {}
            for indexVar = 1, #decodedReturnVars do
                decodeReturnCapture[#decodeReturnCapture + 1] = decodedReturnVars[indexVar]
            end
            decodeReturnCapture[#decodeReturnCapture + 1] = "responseOffset"
            addLine(
                lines,
                1,
                ("local %s = %s(responsePayload, responseLength, %d)"):format(
                    join(decodeReturnCapture),
                    decodeResponseName,
                    messageIdWidth.bytes
                )
            )
            addLine(lines, 1, "if responseOffset ~= responseLength then")
            emitError(lines, 2, validateLevel, info.fullName .. " function response has trailing bytes", "ERR_SCHEMA")
            addLine(lines, 1, "end")

            if #allReturnNames > 0 then
                local returnArgs: { string } = {}
                local serialIndex = 0
                local passIndex = 0
                local returnParamList = message.returns or {}
                for returnIndex = 1, #returnParamList do
                    local returnParam = returnParamList[returnIndex]
                    if returnParam.type.kind == "passthrough" then
                        passIndex += 1
                        returnArgs[#returnArgs + 1] = ("responsePass%d"):format(passIndex)
                    else
                        serialIndex += 1
                        returnArgs[#returnArgs + 1] = decodedReturnVars[serialIndex]
                    end
                end
                addLine(lines, 1, ("return %s"):format(join(returnArgs)))
            end
            addLine(lines, 0, "end")
            addLine(lines, 0, "")

            local signatureArgs: { string } = {}
            if isServer then
                signatureArgs[#signatureArgs + 1] = "player"
            end
            signatureArgs[#signatureArgs + 1] = "payload"
            signatureArgs[#signatureArgs + 1] = "payloadLength"
            if schema.maxPassArgs.Function > 0 then
                signatureArgs[#signatureArgs + 1] = "passCount"
            end
            for passIndex = 1, schema.maxPassArgs.Function do
                signatureArgs[#signatureArgs + 1] = ("pass%d"):format(passIndex)
            end
            addLine(lines, 0, ("FUNCTION_DISPATCH[%d] = function(%s)"):format(message.id, join(signatureArgs)))
            if requestNeedsPassValidation then
                local inboundPassValidationArgs: { string } = { "passCount" }
                for passIndex = 1, #passthroughNames do
                    inboundPassValidationArgs[#inboundPassValidationArgs + 1] = ("pass%d"):format(passIndex)
                end
                addLine(lines, 1, ("if not %s(%s) then"):format(requestPassValidator, join(inboundPassValidationArgs)))
                emitError(lines, 2, validateLevel, info.fullName .. " inbound passthrough is invalid", "ERR_PASS")
                addLine(lines, 1, "end")
            end

            local inboundDecodeCapture: { string } = {}
            for indexVar = 1, #requestDecodedVars do
                inboundDecodeCapture[#inboundDecodeCapture + 1] = requestDecodedVars[indexVar]
            end
            inboundDecodeCapture[#inboundDecodeCapture + 1] = "offset"
            addLine(
                lines,
                1,
                ("local %s = %s(payload, payloadLength, %d)"):format(join(inboundDecodeCapture), decodeRequestName, messageIdWidth.bytes)
            )
            addLine(lines, 1, "if offset ~= payloadLength then")
            emitError(lines, 2, validateLevel, info.fullName .. " inbound function payload has trailing bytes", "ERR_SCHEMA")
            addLine(lines, 1, "end")
            addLine(lines, 1, ("local callback = %s"):format(handlerName))
            addLine(lines, 1, "if callback == nil then")
            emitError(lines, 2, validateLevel, info.fullName .. " inbound function has no handler", "ERR_SCHEMA")
            addLine(lines, 1, "end")

            local callbackArgs: { string } = {}
            if isServer then
                callbackArgs[#callbackArgs + 1] = "player"
            end
            local callbackSerialIndex = 0
            local callbackPassIndex = 0
            for paramIndex = 1, #message.params do
                local param = message.params[paramIndex]
                if param.type.kind == "passthrough" then
                    callbackPassIndex += 1
                    callbackArgs[#callbackArgs + 1] = ("pass%d"):format(callbackPassIndex)
                else
                    callbackSerialIndex += 1
                    local leafNames = requestDecodePlans[callbackSerialIndex].leafNames
                    for leafIndex = 1, #leafNames do
                        callbackArgs[#callbackArgs + 1] = leafNames[leafIndex]
                    end
                end
            end

            if #allReturnNames > 0 then
                local callbackResultVars: { string } = {}
                for returnIndex = 1, #allReturnNames do
                    callbackResultVars[#callbackResultVars + 1] = ("callbackRet_%d"):format(returnIndex)
                end
                addLine(lines, 1, ("local %s = callback(%s)"):format(join(callbackResultVars), join(callbackArgs)))

                local responseSerializedArgs: { string } = {}
                local responsePassthroughArgs: { string } = {}
                local returnParamList = message.returns or {}
                for returnIndex = 1, #returnParamList do
                    local returnParam = returnParamList[returnIndex]
                    if returnParam.type.kind == "passthrough" then
                        responsePassthroughArgs[#responsePassthroughArgs + 1] = callbackResultVars[returnIndex]
                    else
                        responseSerializedArgs[#responseSerializedArgs + 1] = callbackResultVars[returnIndex]
                    end
                end

                if returnNeedsPassValidation then
                    addLine(
                        lines,
                        1,
                        ("if not %s(%d%s%s) then"):format(
                            responsePassValidator,
                            #responsePassthroughArgs,
                            #responsePassthroughArgs > 0 and ", " or "",
                            join(responsePassthroughArgs)
                        )
                    )
                    emitError(lines, 2, validateLevel, info.fullName .. " handler returned invalid passthrough", "ERR_PASS")
                    addLine(lines, 1, "end")
                end
                addLine(lines, 1, ("local responsePayload = %s(%s)"):format(encodeResponseName, join(responseSerializedArgs)))
                if #responsePassthroughArgs > 0 then
                    local returnPayload: { string } = { "responsePayload" }
                    for passIndex = 1, #responsePassthroughArgs do
                        returnPayload[#returnPayload + 1] = responsePassthroughArgs[passIndex]
                    end
                    addLine(lines, 1, ("return %s"):format(join(returnPayload)))
                else
                    addLine(lines, 1, "return responsePayload")
                end
            else
                addLine(lines, 1, ("callback(%s)"):format(join(callbackArgs)))
                addLine(lines, 1, ("local responsePayload = %s()"):format(encodeResponseName))
                addLine(lines, 1, "return responsePayload")
            end
            addLine(lines, 0, "end")
            addLine(lines, 0, "")
        else
            error(("Unsupported message category '%s' for message '%s'"):format(message.category, info.fullName))
        end
        addLine(lines, 0, ("APIs[%d] = %s"):format(index, symbol))
        addLine(lines, 0, "end")
        symbolByMessage[message] = ("APIs[%d]"):format(index)
    end

    addLine(lines, 0, "local function StepReplication()")
    addLine(lines, 1, "FlushReliable()")
    if isServer then addLine(lines, 1, "FlushReliableTargets()") end
    addLine(lines, 1, "FlushUnreliable()")
    if isServer then addLine(lines, 1, "FlushUnreliableTargets()") end
    addLine(lines, 0, "end")
    addLine(lines, 0, "")
    addLine(lines, 0, "RunService.Heartbeat:Connect(StepReplication)")
    addLine(lines, 0, "")

    emitEventListener(
        lines,
        isServer,
        "Reliable",
        "Reliable",
        schema.maxPassArgs.reliable,
        reliableMessageIdWidth,
        validateLevel,
        clientHistory
    )
    emitEventListener(
        lines,
        isServer,
        "Unreliable",
        "Unreliable",
        schema.maxPassArgs.unreliable,
        unreliableMessageIdWidth,
        validateLevel,
        false
    )
    emitFunctionInvoke(lines, isServer, schema.maxPassArgs.Function, functionMessageIdWidth, validateLevel)

    addLine(lines, 0, "local Stats: NetStats = {")
    addLine(lines, 1, "GetReliableDropped = function() return RELIABLE_DROPPED end,")
    addLine(lines, 1, "GetUnreliableDropped = function() return UNRELIABLE_DROPPED end,")
    addLine(lines, 1, "GetReliableQueueSize = function() return RELIABLE_QUEUE_SIZE" .. (isServer and " + RELIABLE_TARGET_COUNT" or "") .. " end,")
    addLine(lines, 1, "GetUnreliableQueueSize = function() return UNRELIABLE_QUEUE_SIZE" .. (isServer and " + UNRELIABLE_TARGET_COUNT" or "") .. " end,")
    addLine(lines, 0, "}")
    addLine(lines, 0, "")

    local scopeLines = buildScopeTables(schema.root, 0, true, symbolByMessage)
    appendLines(lines, scopeLines)
    addLine(lines, 0, "")
    addLine(lines, 0, "Net.StepReplication = StepReplication")
    addLine(lines, 0, "Net.Stats = Stats")
    addLine(lines, 0, "local NetTyped: NetRoot = Net")
    addLine(lines, 0, "")
    addLine(lines, 0, "return table.freeze(NetTyped)")

    pruneUnusedRuntimeSymbols(lines)

    return concat(lines)
end

local function generateServer(schema: Analyzer.AnalyzedSchema): string
    return generateRuntime(schema, true)
end

local function generateClient(schema: Analyzer.AnalyzedSchema): string
    return generateRuntime(schema, false)
end
return {
    generateServer = generateServer,
    generateClient = generateClient,
}
