-- spec/spec_helper.lua
-- Sets up package.path to find project modules and mocks KOReader dependencies
-- Combines unit test mocks with integration test enhancements

local spec_dir = debug.getinfo(1, "S").source:match("@(.+)/spec_helper") or "."
local project_dir = spec_dir .. "/.."

-- Add project root to package.path so require("api") finds ./api.lua
package.path = project_dir .. "/?.lua;" .. project_dir .. "/?/init.lua;" .. package.path

-- In-memory settings backend for config.lua / sync.lua tests
local function make_memory_settings()
    local store = {}
    return {
        open = function(self, path)
            return setmetatable({}, {
                __index = {
                    readSetting = function(_, key, default)
                        if store[key] ~= nil then
                            return store[key]
                        end
                        return default
                    end,
                    saveSetting = function(_, key, value)
                        store[key] = value
                    end,
                    delSetting = function(_, key)
                        store[key] = nil
                    end,
                    flush = function() end,
                    _store = store,
                },
            })
        end,
        readSetting = function(_, key, default)
            if store[key] ~= nil then return store[key] end
            return default
        end,
        saveSetting = function(_, key, value)
            store[key] = value
        end,
        delSetting = function(_, key)
            store[key] = nil
        end,
        flush = function() end,
        _store = store,
    }
end

-- Mock datastorage: use real tmpdir for integration tests
local mock_settings_dir = os.tmpname()
os.remove(mock_settings_dir)
os.execute("mkdir -p " .. mock_settings_dir)

package.preload["datastorage"] = function()
    return {
        getSettingsDir = function() return mock_settings_dir end,
        getDataDir = function() return mock_settings_dir end,
    }
end

-- Mock luasettings: returns in-memory settings
package.preload["luasettings"] = function()
    local settings = make_memory_settings()
    return {
        open = function(path)
            return settings:open(path)
        end,
        _new = make_memory_settings,
    }
end

-- Mock logger: silent by default
package.preload["logger"] = function()
    return {
        info = function() end,
        warn = function() end,
        err = function() end,
        dbg = function() end,
    }
end

-- Mock KOReader UI modules
local function mock_widget()
    local Widget = {}
    Widget.__index = Widget
    function Widget:extend(subclass)
        subclass = subclass or {}
        setmetatable(subclass, self)
        self.__index = self
        return subclass
    end
    function Widget:new(o)
        o = self:extend(o or {})
        if o.init then
            o:init()
        end
        return o
    end
    return Widget
end

local InfoMessage = mock_widget()
package.preload["ui/widget/infomessage"] = function()
    return InfoMessage
end

local MultiInputDialog = mock_widget()
function MultiInputDialog:getFields()
    local fields = {}
    for i, field in ipairs(self.fields or {}) do
        fields[i] = field.text or ""
    end
    return fields
end
function MultiInputDialog:onShowKeyboard()
    self.keyboard_shown = true
end
package.preload["ui/widget/multiinputdialog"] = function()
    return MultiInputDialog
end

local InputDialog = mock_widget()
package.preload["ui/widget/inputdialog"] = function()
    return InputDialog
end

local UIManager = mock_widget()
UIManager.shown = {}
function UIManager:show(widget)
    table.insert(self.shown, widget)
end
function UIManager:close(widget)
    for i = #self.shown, 1, -1 do
        if self.shown[i] == widget then
            table.remove(self.shown, i)
            return
        end
    end
end
function UIManager:scheduleIn() end
function UIManager:nextTick(fn)
    if fn then
        fn()
    end
end
package.preload["ui/uimanager"] = function()
    return UIManager
end

package.preload["ui/widget/container/widgetcontainer"] = function()
    return mock_widget()
end

-- Mock socket modules, mutable so tests can inject request/response fixtures
local function default_request()
    return nil, nil, nil
end

local http_stub = { request = default_request }
local https_stub = { request = default_request }

package.preload["socket.http"] = function()
    return http_stub
end

package.preload["ltn12"] = function()
    return {
        sink = {
            table = function(t)
                return function(chunk)
                    if chunk then table.insert(t, chunk) end
                    return 1
                end
            end,
        },
        source = {
            string = function(s)
                local done = false
                return function()
                    if not done then
                        done = true
                        return s
                    end
                    return nil
                end
            end,
        },
    }
end

package.preload["ssl.https"] = function()
    return https_stub
end

-- Reset helper: clears module cache and settings between tests
local function reset_modules()
    package.loaded["config"] = nil
    package.loaded["sync"] = nil
    package.loaded["api"] = nil
    package.loaded["main"] = nil
    package.preload["api"] = nil
    package.preload["sync"] = nil
    local luasettings = require("luasettings")
    local settings = luasettings.open()
    if settings._store then
        for k in pairs(settings._store) do
            settings._store[k] = nil
        end
    end
    for i = #UIManager.shown, 1, -1 do
        UIManager.shown[i] = nil
    end
    http_stub.request = default_request
    https_stub.request = default_request
end

return {
    reset = reset_modules,
    reset_config = reset_modules,
    settings_dir = mock_settings_dir,
    http = http_stub,
    https = https_stub,
}
