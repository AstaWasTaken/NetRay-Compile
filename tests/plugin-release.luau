local fs = require("@lune/fs")
local roblox = require("@lune/roblox")
local luau = require("@lune/luau")
local Compiler = require("../src/Compiler")

local model = roblox.deserializeModel(fs.readFile("dist/NetRayCompilerPlugin-v0.2.1.rbxm"))
assert(#model == 1)
local plugin = model[1]
assert(plugin.RunContext == roblox.Enum.RunContext.Plugin)
luau.load(plugin.Source)
local cache = {}
local function requirePlugin(module)
    local name = module:GetFullName()
    if cache[name] then return cache[name] end
    assert(module:IsA("ModuleScript"), module:GetFullName())
    local result = luau.load(module.Source, {environment = {script = module, require = requirePlugin}})()
    cache[name] = result
    return result
end

local mirrored = requirePlugin(plugin.Compiler.Compiler)
assert(mirrored.version == Compiler.version)
for _, schema in {
    "struct Pose { x: f32, y: f32 } event Value { Data: Pose }",
    [[option MaxBatchBytes = 4096; option ReceiveCallsPerSecond = 30;
    event State { From: Both, Compression: Fields, Data: (u32, u32, u32) }
    event Label { From: Both, Compression: Repeat, Rate: 5, Max: 256, Data: string<200> }
    function Echo(string value) -> (string value);]],
    "event Health { From: Server, Compression: Keyed, Data: (u16, u8, u8) }",
} do
    local actual, expected = mirrored.compile(schema), Compiler.compile(schema)
    for _, side in {"server", "client", "types"} do
        assert(actual[side] == expected[side], "Built plugin output differs: " .. side)
    end
end
assert(cache[plugin.Compiler.generator.Compression:GetFullName()], "Compression module missing from plugin")
print("PASS packaged plugin imports, version and byte-identical CLI output")
