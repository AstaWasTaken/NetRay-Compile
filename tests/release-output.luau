local Compiler = require("../src/Compiler")
local Parser = require("../src/idl/Parser")
local Lexer = require("../src/idl/Lexer")
local Analyzer = require("../src/idl/Analyzer")
local Utilities = require("../src/generator/Utilities")
local luau = require("@lune/luau")
local fs = require("@lune/fs")

assert(Compiler.version == "0.2.0")
local source = "struct Pose { x: f32, y: f32 } event Value { Data: Pose }"
local schema = Analyzer.analyze(Parser.parse(Lexer.lex(source)), "NetRay")
assert(schema.validateLevel == "Off")
assert(Utilities.resolveDecodeStruct(schema.options) == "Locals")
assert(Utilities.resolveTypeBranding(schema.options) == "Off")
local DEFAULT_LIMITS = { MaxBatchMessages = 65535, MaxUnreliableBytes = 900 }
for name, value in schema.limits do assert(value == (DEFAULT_LIMITS[name] or 0), name .. " default changed") end
local event = schema.root.messages[1]
assert(event.compression == nil and event.rate == nil and event.burst == nil and event.max == nil)
assert(event.from == "both" and event.call == "ManySync" and event.reliability == "reliable")

local function inspect(schemaText)
    local result = Compiler.compile(schemaText)
    assert(result.metadata.compilerVersion == Compiler.version)
    for _, side in {"server", "client", "types"} do
        local output = result[side]
        luau.load(output)
        for _, pattern in {"development%-", "benchmark", "debug%.profile", "print%(", "_G%."} do
            assert(not output:lower():find(pattern), "Unexpected release output: " .. pattern)
        end
        if side ~= "types" then
            assert(output:find("-- Version: " .. Compiler.version, 1, true))
        end
    end
end

inspect(source)
inspect([[
option Validate = Full;
option MaxBatchBytes = 4096;
option ReceiveCallsPerSecond = 30;
event State { From: Both, Compression: Fields, Data: (u32, u32, u32) }
event Label { From: Both, Compression: Repeat, Rate: 5, Burst: 10, Max: 256, Data: string<200> }
event Samples { Data: (array<bool>, array<u8>, array<vector<f32>>) }
function Echo(string value) -> (string value);
]])

local examples = 0
for _, path in {
    "docs/getting-started.md", "docs/options.md", "docs/schema-examples.md",
    "docs/schema-reference.md", "docs/generated-api.md", "docs/index.md", "README.md",
} do
    local markdown = fs.readFile(path):gsub("\r\n", "\n")
    for block in markdown:gmatch("```rust\n(.-)\n%s*```") do
        local ok, err = pcall(inspect, block)
        assert(ok, path .. ": " .. tostring(err))
        examples += 1
    end
end

for _, name in fs.readDir("docs") do
    if name:sub(-3) == ".md" then
        local markdown = fs.readFile("docs/" .. name):gsub("\r\n", "\n")
        for block in markdown:gmatch("```luau\n(.-)\n%s*```") do
            local ok, err = pcall(luau.load, block)
            assert(ok, name .. ": " .. tostring(err))
        end
    end
end
print("PASS release version, unchanged defaults, clean output and " .. examples .. " documented schemas")
