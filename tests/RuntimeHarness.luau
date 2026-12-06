local luau = require("@lune/luau")
local task = require("@lune/task")
local roblox = require("@lune/roblox")

local function loadRuntime(source, customTable, options)
    options = options or {}
    local remotes = {}
    local sent = {}
    local warnings = {}
    local function signal()
        local callbacks = {}
        return {
            Connect = function(self, callback)
                callbacks[#callbacks + 1] = callback
                self.callback = function(...)
                    for _, listener in callbacks do listener(...) end
                end
                return { Disconnect = function()
                    local index = table.find(callbacks, callback)
                    if index then table.remove(callbacks, index) end
                end }
            end,
        }
    end
    local storage = {
        FindFirstChild = function(_, name) return remotes[name] end,
        WaitForChild = function(_, name) return remotes[name] end,
    }
    local services = {
        RunService = { Heartbeat = signal() },
        ReplicatedStorage = storage,
        Players = {
            GetPlayers = function() return options.players or {} end,
            PlayerAdded = signal(),
            PlayerRemoving = signal(),
        },
    }
    for suffix, className in { RELIABLE = "RemoteEvent", UNRELIABLE = "UnreliableRemoteEvent", FUNCTION = "RemoteFunction" } do
        local remote = { ClassName = className, OnServerEvent = signal(), OnClientEvent = signal() }
        local function send(target, ...)
            local message = table.pack(...)
            for index = 1, message.n do
                local value = message[index]
                -- Roblox remotes only carry a list up to its # length, which can stop at a gap.
                if type(value) == "table" then message[index] = table.move(value, 1, #value, 1, {}) end
            end
            message.target = target
            message.channel = suffix
            sent[#sent + 1] = message
        end
        remote.FireAllClients = function(_, ...) send(nil, ...) end
        remote.FireServer = function(_, ...) send(nil, ...) end
        remote.FireClient = function(_, player, ...) send(player, ...) end
        remotes[(options.remoteScope or "NetRay") .. "_" .. suffix] = remote
    end
    local environment = {
        game = { GetService = function(_, name) return services[name] end },
        script = { Parent = { Types = {} } },
        require = function() return {} end,
        task = task,
        warn = function(...) warnings[#warnings + 1] = table.pack(...) end,
        Vector3 = roblox.Vector3,
        CFrame = roblox.CFrame,
        Color3 = roblox.Color3,
        BrickColor = roblox.BrickColor,
    }
    if options.clock then
        environment.os = table.clone(os)
        environment.os.clock = options.clock
    end
    if options.typeof then environment.typeof = options.typeof end
    if options.buffer then environment.buffer = options.buffer end
    if customTable then environment.table = customTable end
    local net = luau.load(source, { environment = environment })()
    return net, remotes, sent, services, warnings
end

return loadRuntime
