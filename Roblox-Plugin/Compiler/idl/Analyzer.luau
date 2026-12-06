--!strict
-- Name: Analyzer
-- Purpose: Analyze AST and assign message IDs

local Ast = require(script.Parent.Ast)

export type AnalyzedMessage = {
    name: string,
    fullName: string,
    params: { Ast.Param },
    returns: { Ast.Param }?,
    reliability: string?,
    from: string?,
    call: string?,
    compression: string?,
    yieldMode: string?,
    id: number,
    category: string,
    rate: number?,
    burst: number?,
    max: number?,
}

export type AnalyzedScope = {
    name: string,
    fullName: string,
    messages: { AnalyzedMessage },
    scopes: { AnalyzedScope },
}

export type ValidateLevel = "Off" | "Basic" | "Full"

export type AnalyzedSchema = {
    options: { Ast.Option },
    validateLevel: ValidateLevel,
    limits: { [string]: number },
    root: AnalyzedScope,
    remoteScope: string,
    structs: { Ast.Struct },
    structByName: { [string]: Ast.Struct },
    enums: { Ast.Enum },
    enumByName: { [string]: Ast.Enum },
    taggedEnums: { Ast.Enum },
    taggedEnumByName: { [string]: Ast.Enum },
    sets: { Ast.Set },
    setByName: { [string]: Ast.Set },
    maxPassArgs: {
        reliable: number,
        unreliable: number,
        Function: number,
    },
}

local CONTAINER_KINDS: { [string]: boolean } = {
    optional = true,
    array = true,
    fixedarray = true,
    map = true,
    vector = true,
    cframe = true,
    inline_struct = true,
}

local LIMIT_DEFAULTS = {
    MaxBatchBytes = 0,
    -- Bounds the receive loop: a run of zero-byte messages costs a sender nothing per repeat.
    MaxBatchMessages = 65535,
    MaxDecodeWork = 0,
    ReceiveBytesPerSecond = 0,
    ReceiveByteBurst = 0,
    ReceiveCallsPerSecond = 0,
    ReceiveCallBurst = 0,
    ReceiveMessagesPerSecond = 0,
    ReceiveMessageBurst = 0,
    -- Roblox drops unreliable payloads above roughly 900-1000 bytes.
    MaxUnreliableBytes = 900,
    MaxPollingMessages = 0,
}

local OPTION_NAMES = { "Validate", "TypeBranding", "DecodeStruct", "remote_scope" }
for name in LIMIT_DEFAULTS do
    OPTION_NAMES[#OPTION_NAMES + 1] = name
end
table.sort(OPTION_NAMES)

local NARROWER_KINDS: { [string]: { string } } = {
    u16 = { "u8", "i8" },
    i16 = { "u8", "i8" },
    u32 = { "u8", "i8", "u16", "i16" },
    i32 = { "u8", "i8", "u16", "i16" },
}

local LENGTH_KINDS: { [string]: boolean } = { string = true, buffer = true, array = true, fixedarray = true, map = true }

-- Words Compiler.verifyForbidden rejects in generated code that can also appear inside an identifier.
local BANNED_WORDS = { "coroutine" }

local function editDistance(a: string, b: string): number
    local row = {}
    for column = 0, #b do
        row[column] = column
    end
    for line = 1, #a do
        local diagonal = row[0]
        row[0] = line
        for column = 1, #b do
            local cost = if string.byte(a, line) == string.byte(b, column) then 0 else 1
            local above = row[column]
            row[column] = math.min(above + 1, row[column - 1] + 1, diagonal + cost)
            diagonal = above
        end
    end
    return row[#b]
end

local function checkOptionName(name: string)
    local closest, closestDistance = nil, 4
    for _, known in OPTION_NAMES do
        local distance = editDistance(string.lower(name), string.lower(known))
        if distance == 0 then
            return
        end
        if distance < closestDistance then
            closest, closestDistance = known, distance
        end
    end
    error(("Unknown option '%s'.%s"):format(name, closest and (" Did you mean '%s'?"):format(closest) or ""), 0)
end

local function checkName(label: string, name: string)
    for _, word in BANNED_WORDS do
        if string.find(name, word, 1, true) then
            error(("%s name '%s' contains the banned word '%s'. Please rename it."):format(label, name, word), 0)
        end
    end
end

local function checkNames(label: string, valueLabel: string, values: { string })
    local seen: { [string]: boolean } = {}
    for _, value in values do
        checkName(valueLabel, value)
        if seen[value] then
            error(("%s has duplicate %s '%s'"):format(label, string.lower(valueLabel), value), 0)
        end
        seen[value] = true
    end
end

local function checkRange(typeDef: Ast.Type, label: string)
    local minimum, maximum = typeDef.min, typeDef.max
    if minimum ~= nil and maximum ~= nil and minimum > maximum then
        error(("%s has a reversed range (%s..%s)"):format(label, tostring(minimum), tostring(maximum)), 0)
    end
    local range = Ast.INTEGER_RANGES[typeDef.kind]
    for _, bound in { minimum, maximum } do
        if (range ~= nil or LENGTH_KINDS[typeDef.kind]) and bound % 1 ~= 0 then
            error(("%s needs whole-number limits (got %s)"):format(label, tostring(bound)), 0)
        end
        if range ~= nil and (bound < range.min or bound > range.max) then
            error(("%s limit %s does not fit in %s (%d..%d)"):format(label, tostring(bound), typeDef.kind, range.min, range.max), 0)
        end
        if LENGTH_KINDS[typeDef.kind] and bound < 0 then
            error(("%s length cannot be negative (%s)"):format(label, tostring(bound)), 0)
        end
    end
end

-- Send u32(0..100) as a u8. `name` keeps the declared type for generated Luau types.
local function narrowInteger(typeDef: Ast.Type): Ast.Type
    if typeDef.min == nil and typeDef.max == nil then
        return typeDef
    end
    for _, kind in NARROWER_KINDS[typeDef.kind] or {} do
        local declared, narrow = Ast.INTEGER_RANGES[typeDef.kind], Ast.INTEGER_RANGES[kind]
        if (typeDef.min or declared.min) >= narrow.min and (typeDef.max or declared.max) <= narrow.max then
            return { kind = kind, name = typeDef.name or typeDef.kind, min = typeDef.min, max = typeDef.max }
        end
    end
    return typeDef
end

local function validateLimit(name: string, value: number, integer: boolean)
    if not (value > 0 and value <= 2147483647) or (integer and value % 1 ~= 0) then
        error(("%s must be a positive %s no greater than 2147483647"):format(name, integer and "integer" or "number"))
    end
end

local function resolveLimits(options: { Ast.Option }): { [string]: number }
    local limits = table.clone(LIMIT_DEFAULTS)
    local seen: { [string]: boolean } = {}
    for _, option in options do
        checkOptionName(option.name)
        local key = string.lower(option.name)
        if seen[key] then
            error(("Duplicate option '%s'"):format(option.name))
        end
        seen[key] = true
        for name in LIMIT_DEFAULTS do
            if key == string.lower(name) then
                local value = tonumber(option.value)
                if value == nil then
                    error(("%s must be numeric"):format(name))
                end
                if value ~= 0 then validateLimit(name, value, not string.find(name, "PerSecond", 1, true)) end
                limits[name] = value
            end
        end
    end
    if limits.MaxBatchBytes > 0 and not seen.maxunreliablebytes then
        limits.MaxUnreliableBytes = math.min(limits.MaxUnreliableBytes, limits.MaxBatchBytes)
    end
    if limits.MaxUnreliableBytes > 1000 then
        error("MaxUnreliableBytes cannot exceed 1000")
    end
    if limits.MaxBatchBytes > 0 and limits.MaxUnreliableBytes > limits.MaxBatchBytes then
        error("MaxUnreliableBytes cannot exceed MaxBatchBytes")
    end
    return limits
end

local function countPassthrough(params: { Ast.Param }): number
    local count = 0
    for index = 1, #params do
        local param = params[index]
        if param.type.kind == "passthrough" then
            count += 1
        end
    end
    return count
end

local function normalizeValidateLevel(value: string): ValidateLevel
    local normalized = string.lower(value)
    if normalized == "off" then
        return "Off"
    end
    if normalized == "basic" then
        return "Basic"
    end
    if normalized == "full" then
        return "Full"
    end
    error(("Invalid Validate option value '%s' (expected Off, Basic, or Full)"):format(value))
end

local function resolveValidateLevel(options: { Ast.Option }): ValidateLevel
    for index = 1, #options do
        local option = options[index]
        if string.lower(option.name) == "validate" then
            return normalizeValidateLevel(option.value)
        end
    end
    return "Off"
end

local function cloneType(typeDef: Ast.Type): Ast.Type
    local copy: any = {}
    for key, value in typeDef do
        copy[key] = value
    end
    return copy :: Ast.Type
end

local function cloneParam(param: Ast.Param): Ast.Param
    return {
        name = param.name,
        type = cloneType(param.type),
    }
end

local function cloneParamList(params: { Ast.Param }): { Ast.Param }
    local out: { Ast.Param } = {}
    for index = 1, #params do
        out[index] = cloneParam(params[index])
    end
    return out
end

local function validateParamNames(params: { Ast.Param })
    local names: { [string]: boolean } = {}
    for index = 1, #params do
        local name = params[index].name
        if Ast.LUAU_KEYWORDS[name] then
            error(("Reserved Luau parameter name '%s'"):format(name))
        end
        if names[name] then
            error(("Duplicate parameter name '%s'"):format(name))
        end
        names[name] = true
    end
end

local function analyze(schema: Ast.Schema, remoteScope: string): AnalyzedSchema
    local reliableId = 0
    local unreliableId = 0
    local functionId = 0

    local maxPassArgs = {
        reliable = 0,
        unreliable = 0,
        Function = 0,
    }

    local structByName: { [string]: Ast.Struct } = {}
    local structs: { Ast.Struct } = {}
    local enumByName: { [string]: Ast.Enum } = {}
    local enums: { Ast.Enum } = {}
    local taggedEnumByName: { [string]: Ast.Enum } = {}
    local taggedEnums: { Ast.Enum } = {}
    local setByName: { [string]: Ast.Set } = {}
    local sets: { Ast.Set } = {}

    local function collectDecls(decls: { Ast.Decl })
        for index = 1, #decls do
            local decl = decls[index]
            if decl.name and (decl :: any).declarations then
                collectDecls((decl :: Ast.Scope).declarations)
            elseif (decl :: any).fields and not (decl :: any).params and not (decl :: any).values and not (decl :: any).variants then
                local structDecl = decl :: Ast.Struct
                if structByName[structDecl.name] ~= nil then
                    error("E_DUP_STRUCT")
                end
                if enumByName[structDecl.name] ~= nil or taggedEnumByName[structDecl.name] ~= nil or setByName[structDecl.name] ~= nil then
                    error("E_DUP_DECL")
                end
                structByName[structDecl.name] = structDecl
                structs[#structs + 1] = structDecl
            elseif (decl :: any).declKind == "set" then
                local setDecl = decl :: Ast.Set
                if setByName[setDecl.name] ~= nil then
                    error("E_DUP_SET")
                end
                if structByName[setDecl.name] ~= nil or enumByName[setDecl.name] ~= nil or taggedEnumByName[setDecl.name] ~= nil then
                    error("E_DUP_DECL")
                end
                setByName[setDecl.name] = setDecl
                sets[#sets + 1] = setDecl
            elseif (decl :: any).declKind == "enum" then
                local enumDecl = decl :: Ast.Enum
                local hasVariants = enumDecl.variants ~= nil and #((enumDecl.variants :: any) :: { any }) > 0
                if hasVariants then
                    if taggedEnumByName[enumDecl.name] ~= nil then
                        error("E_DUP_ENUM")
                    end
                    if structByName[enumDecl.name] ~= nil or enumByName[enumDecl.name] ~= nil or setByName[enumDecl.name] ~= nil then
                        error("E_DUP_DECL")
                    end
                    taggedEnumByName[enumDecl.name] = enumDecl
                    taggedEnums[#taggedEnums + 1] = enumDecl
                elseif enumDecl.values ~= nil then
                    if enumByName[enumDecl.name] ~= nil then
                        error("E_DUP_ENUM")
                    end
                    if structByName[enumDecl.name] ~= nil or taggedEnumByName[enumDecl.name] ~= nil or setByName[enumDecl.name] ~= nil then
                        error("E_DUP_DECL")
                    end
                    enumByName[enumDecl.name] = enumDecl
                    enums[#enums + 1] = enumDecl
                end
            end
        end
    end

    collectDecls(schema.declarations)

    -- "active" while a named type is being walked, "done" once its contents are checked.
    local typeStates: { [string]: string } = {}
    local checkType: (Ast.Type, string) -> ()

    local function checkFields(fields: { Ast.Param }, label: string)
        local names: { string } = {}
        for index, field in fields do
            names[index] = field.name
            checkType(field.type, label .. "." .. field.name)
        end
        checkNames(label, "Field", names)
    end

    local function checkNamedType(name: string)
        local struct, tagged = structByName[name], taggedEnumByName[name]
        if (struct == nil and tagged == nil) or typeStates[name] == "done" then
            return
        end
        if typeStates[name] == "active" then
            error(("Type '%s' contains itself; recursive types are not supported"):format(name), 0)
        end
        typeStates[name] = "active"
        if struct ~= nil then
            checkFields(struct.fields, name)
        else
            local tag = tagged.tag or "Type"
            local names: { string } = {}
            for index, variant in tagged.variants or {} do
                names[index] = variant.name
                checkFields(variant.fields, name .. "." .. variant.name)
                for _, field in variant.fields do
                    if field.name == tag then
                        error(("%s.%s field '%s' clashes with the enum's tag field"):format(name, variant.name, tag), 0)
                    end
                end
            end
            checkName("Tag", tag)
            checkNames(name, "Variant", names)
        end
        typeStates[name] = "done"
    end

    function checkType(typeDef: Ast.Type, label: string)
        checkRange(typeDef, label)
        local rotation = typeDef.kind == "cframe" and typeDef.key :: any
        if rotation and Ast.INTEGER_RANGES[rotation.kind] and (rotation.min or rotation.max) then
            error(("%s cannot limit an integer rotation; %s already covers exactly one turn"):format(label, rotation.kind), 0)
        end
        checkNamedType(typeDef.kind)
        for _, child in { typeDef.value or false, typeDef.key or false } do
            if type(child) == "table" then
                checkType(child, label)
            end
        end
        if typeDef.fields ~= nil then
            checkFields(typeDef.fields, label)
        end
        if typeDef.values ~= nil then
            checkNames(label, "Value", typeDef.values)
        end
    end

    local function checkParams(params: { Ast.Param }, label: string)
        for _, param in params do
            checkName("Parameter", param.name)
            checkType(param.type, label .. "." .. param.name)
        end
    end

    local function checkDecls(decls: { Ast.Decl })
        for _, item in decls do
            local decl = item :: any
            if decl.declarations then
                checkName("Scope", decl.name)
                checkDecls(decl.declarations)
            elseif decl.reliability then
                checkName("Event", decl.name)
                checkParams(decl.params, decl.name)
            elseif decl.returns then
                checkName("Function", decl.name)
                checkParams(decl.params, decl.name)
                checkParams(decl.returns, decl.name)
            else
                checkName("Type", decl.name)
                checkNamedType(decl.name)
                if decl.values then
                    checkNames(decl.name, "Value", decl.values)
                end
            end
        end
    end

    checkName("Remote scope", remoteScope)
    checkDecls(schema.declarations)

    local resolveType: (Ast.Type) -> Ast.Type

    local function resolveTaggedVariants(variants: { any }?): { any }?
        if variants == nil then
            return nil
        end
        local resolvedVariants: { any } = {}
        for index = 1, #variants do
            local variant = variants[index]
            local fields = cloneParamList((variant.fields :: any) or {})
            for fieldIndex = 1, #fields do
                fields[fieldIndex].type = resolveType(fields[fieldIndex].type)
            end
            resolvedVariants[index] = {
                name = variant.name,
                fields = fields,
            }
        end
        return resolvedVariants
    end

    function resolveType(typeDef: Ast.Type): Ast.Type
        local kind = typeDef.kind
        if kind == "enum_inline" then
            return {
                kind = "enum",
                values = typeDef.values,
            }
        end

        if CONTAINER_KINDS[kind] then
            local resolved = cloneType(typeDef)
            if kind == "map" then
                if resolved.key ~= nil then
                    resolved.key = resolveType((resolved.key :: any) :: Ast.Type)
                end
                if resolved.value ~= nil then
                    resolved.value = resolveType((resolved.value :: any) :: Ast.Type)
                end
                return resolved
            end
            if kind == "inline_struct" then
                local fields: { Ast.Param } = cloneParamList((resolved.fields :: any) or {})
                for fieldIndex = 1, #fields do
                    fields[fieldIndex].type = resolveType(fields[fieldIndex].type)
                end
                resolved.fields = fields
                return resolved
            end
            if kind == "cframe" and resolved.value ~= nil then
                -- Rotation defaults to the position's type but not its range, and integer rotation uses every bit.
                resolved.key = resolved.key or { kind = resolved.value.kind }
                resolved.value = resolveType((resolved.value :: any) :: Ast.Type)
                return resolved
            end
            if resolved.value ~= nil then
                resolved.value = resolveType((resolved.value :: any) :: Ast.Type)
            end
            return resolved
        end

        local enumDecl = enumByName[kind]
        if enumDecl ~= nil then
            return {
                kind = "enum",
                name = kind,
                values = enumDecl.values,
            }
        end

        local taggedDecl = taggedEnumByName[kind]
        if taggedDecl ~= nil then
            return {
                kind = "tagged_enum",
                name = kind,
                tag = taggedDecl.tag or "Type",
                variants = resolveTaggedVariants(taggedDecl.variants),
            }
        end

        local setDecl = setByName[kind]
        if setDecl ~= nil then
            return {
                kind = "set",
                name = kind,
                values = setDecl.values,
            }
        end

        return narrowInteger(typeDef)
    end

    local function resolveParams(params: { Ast.Param })
        for index = 1, #params do
            params[index].type = resolveType(params[index].type)
        end
    end

    local function resolveDecls(decls: { Ast.Decl })
        for index = 1, #decls do
            local decl = decls[index]
            if decl.name and (decl :: any).declarations then
                resolveDecls((decl :: Ast.Scope).declarations)
            elseif (decl :: any).fields and not (decl :: any).params and not (decl :: any).values and not (decl :: any).variants then
                local structDecl = decl :: Ast.Struct
                resolveParams(structDecl.fields)
            elseif (decl :: any).reliability then
                local eventDecl = decl :: Ast.Event
                validateParamNames(eventDecl.params)
                resolveParams(eventDecl.params)
            elseif (decl :: any).returns then
                local functionDecl = decl :: Ast.Function
                validateParamNames(functionDecl.params)
                validateParamNames(functionDecl.returns)
                resolveParams(functionDecl.params)
                resolveParams(functionDecl.returns)
            elseif (decl :: any).variants then
                local enumDecl = decl :: Ast.Enum
                local variants = resolveTaggedVariants(enumDecl.variants)
                if variants ~= nil then
                    enumDecl.variants = variants
                end
            end
        end
    end

    resolveDecls(schema.declarations)

    local function hasReference(typeDef: Ast.Type): boolean
        if typeDef.kind == "passthrough" then
            return true
        end
        local struct = structByName[typeDef.kind]
        if struct then
            for _, field in struct.fields do
                if hasReference(field.type) then
                    return true
                end
            end
        end
        for _, child in { typeDef.value, typeDef.key } do
            if type(child) == "table" and hasReference(child) then
                return true
            end
        end
        for _, field in typeDef.fields or {} do
            if hasReference(field.type) then
                return true
            end
        end
        for _, variant in typeDef.variants or {} do
            for _, field in variant.fields or {} do
                if hasReference(field.type) then
                    return true
                end
            end
        end
        return false
    end

    local function analyzeDecls(decls: { Ast.Decl }, scopeName: string, scopeFullName: string): AnalyzedScope
        local scope: AnalyzedScope = {
            name = scopeName,
            fullName = scopeFullName,
            messages = {},
            scopes = {},
        }

        local names: { [string]: boolean } = {}
        for index = 1, #decls do
            local decl = decls[index]
            if (decl :: any).declarations or (decl :: any).returns or (decl :: any).reliability then
                if names[decl.name] then
                    error(("Duplicate API name '%s.%s'"):format(scopeFullName, decl.name))
                end
                if scopeFullName == "Net" and (decl.name == "StepReplication" or decl.name == "Stats") then
                    error(("Reserved root API name '%s'"):format(decl.name))
                end
                names[decl.name] = true
            end
            if decl.name and (decl :: any).declarations then
                local child = decl :: Ast.Scope
                local nested = analyzeDecls(child.declarations, child.name, scopeFullName .. "." .. child.name)
                scope.scopes[#scope.scopes + 1] = nested
            elseif (decl :: any).returns then
                functionId += 1
                local funcDecl = decl :: Ast.Function
                local msg: AnalyzedMessage = {
                    name = funcDecl.name,
                    fullName = scopeFullName .. "." .. funcDecl.name,
                    params = funcDecl.params,
                    returns = funcDecl.returns,
                    yieldMode = funcDecl.yieldMode,
                    id = functionId,
                    category = "function",
                }
                local passCount = countPassthrough(msg.params)
                if passCount > maxPassArgs.Function then
                    maxPassArgs.Function = passCount
                end
                scope.messages[#scope.messages + 1] = msg
            elseif (decl :: any).reliability then
                local eventDecl = decl :: Ast.Event
                local reliability = eventDecl.reliability
                if eventDecl.compression ~= nil then
                    if reliability ~= "reliable" then
                        error("Event compression requires a reliable event")
                    end
                    for _, param in eventDecl.params do
                        if hasReference(param.type) then
                            error("Event compression does not support passthrough or instance references")
                        end
                    end
                end
                if eventDecl.rate ~= nil then
                    validateLimit("Event rate", eventDecl.rate, false)
                    if eventDecl.from == "server" then
                        error("Event rate is only supported for client-originated events")
                    end
                end
                if eventDecl.burst ~= nil then
                    validateLimit("Event burst", eventDecl.burst, true)
                    if eventDecl.rate == nil then
                        error("Event burst requires rate")
                    end
                end
                if eventDecl.max ~= nil then
                    validateLimit("Event max (serialized body bytes)", eventDecl.max, true)
                end
                local category = reliability == "unreliable" and "unreliable" or "reliable"
                if category == "unreliable" then
                    unreliableId += 1
                else
                    reliableId += 1
                end
                local id = category == "unreliable" and unreliableId or reliableId
                local msg: AnalyzedMessage = {
                    name = eventDecl.name,
                    fullName = scopeFullName .. "." .. eventDecl.name,
                    params = eventDecl.params,
                    reliability = reliability,
                    from = eventDecl.from or "both",
                    call = eventDecl.call,
                    compression = eventDecl.compression,
                    rate = eventDecl.rate,
                    burst = eventDecl.burst or (eventDecl.rate and math.ceil(eventDecl.rate)),
                    max = eventDecl.max,
                    id = id,
                    category = category,
                }
                local passCount = countPassthrough(msg.params)
                if category == "unreliable" then
                    if passCount > maxPassArgs.unreliable then
                        maxPassArgs.unreliable = passCount
                    end
                else
                    if passCount > maxPassArgs.reliable then
                        maxPassArgs.reliable = passCount
                    end
                end
                scope.messages[#scope.messages + 1] = msg
            end
        end

        return scope
    end

    local root = analyzeDecls(schema.declarations, "Net", "Net")

    return {
        options = schema.options,
        validateLevel = resolveValidateLevel(schema.options),
        limits = resolveLimits(schema.options),
        root = root,
        remoteScope = remoteScope,
        structs = structs,
        structByName = structByName,
        enums = enums,
        enumByName = enumByName,
        taggedEnums = taggedEnums,
        taggedEnumByName = taggedEnumByName,
        sets = sets,
        setByName = setByName,
        maxPassArgs = maxPassArgs,
    }
end

return {
    analyze = analyze,
}
