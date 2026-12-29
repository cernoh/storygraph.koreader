-- main.lua — StoryGraph KOReader plugin entry point
-- Syncs reading progress and status to StoryGraph

local InfoMessage = require("ui/widget/infomessage")
local MultiInputDialog = require("ui/widget/multiinputdialog")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local Sync = require("sync")
local Api = require("api")
local Config = require("config")
local logger = require("logger")

local StoryGraphPlugin = WidgetContainer:extend{
    name = "storygraph",
}

local status_labels = {
    ["currently-reading"] = "Currently Reading",
    ["read"] = "Finished",
    ["own"] = "Owned",
    ["want-to-read"] = "Want to Read",
    ["did-not-finish"] = "Did Not Finish",
}

function StoryGraphPlugin:init()
    self.ui.menu:registerToMainMenu(self)

    -- Register event handlers
end


function StoryGraphPlugin:onReaderReady()
    logger.info("StoryGraph: Book opened")
    local book_id = self:getBookId()
    if book_id then
        -- Resolve ISBN to StoryGraph edition UUID
        local storygraph_id = self:resolveStoryGraphId(book_id)
        local sg_id = storygraph_id or book_id
        self:showStoryGraphStatus(sg_id)
        Sync.onBookOpen(sg_id)
    end
end

-- Show current StoryGraph status and progress
function StoryGraphPlugin:showStoryGraphStatus(book_id)
    local message
    local state, err = Api.getBookState(book_id)
    if state then
        if state.registered then
            local status_text = status_labels[state.status] or "Registered"
            local progress_text = state.percentage and string.format("%d%%", state.percentage) or "Unknown"
            message = string.format(
                "StoryGraph Status:\n\nRegistered: Yes\nStatus: %s\nProgress: %s",
                status_text,
                progress_text
            )
        else
            message = "StoryGraph Status:\n\nRegistered: No\nProgress: Not tracked"
        end
    else
        local sync_state = Config.getLastSyncState(book_id)
        if sync_state then
            local status_text = status_labels[sync_state.status] or sync_state.status
            local progress_text = string.format("%d%%", sync_state.percentage or 0)
            message = string.format(
                "StoryGraph Status (cached):\n\nStatus: %s\nProgress: %s",
                status_text,
                progress_text
            )
        else
            message = "StoryGraph: Could not load status" .. (err and (": " .. err) or "")
        end
    end

    UIManager:show(InfoMessage:new{
        text = message,
        timeout = 3,
    })
end


function StoryGraphPlugin:onCloseDocument()
    -- Book closed - queue status + progress updates
    local book_id = self:getBookId()
    if book_id then
        local percentage = self:getReadingPercentage()
        local page_count = self:getPageCount()
        -- Resolve ISBN to StoryGraph edition UUID
        local storygraph_id = self:resolveStoryGraphId(book_id)
        Sync.onBookClose(storygraph_id or book_id, percentage, page_count)
    end
end

local function validIsbn13(compact)
    if #compact ~= 13 or not compact:match("^%d+$") or not compact:match("^97[89]") then
        return false
    end
    local sum = 0
    for i = 1, 12 do
        sum = sum + tonumber(compact:sub(i, i)) * (i % 2 == 1 and 1 or 3)
    end
    local check = (10 - (sum % 10)) % 10
    return check == tonumber(compact:sub(13, 13))
end

local function validIsbn10(compact)
    if #compact ~= 10 or not compact:match("^%d%d%d%d%d%d%d%d%d[%dXx]$") then
        return false
    end
    local sum = 0
    for i = 1, 9 do
        sum = sum + tonumber(compact:sub(i, i)) * (11 - i)
    end
    local last = compact:sub(10):upper()
    sum = sum + (last == "X" and 10 or tonumber(last))
    return sum % 11 == 0
end

local function normalizeIsbn(raw)
    if type(raw) ~= "string" then
        return nil
    end
    local compact = raw:gsub("[%s%-]", "")
    if validIsbn13(compact) then
        return compact
    end
    if validIsbn10(compact) then
        return compact:upper()
    end
    return nil
end

-- Extract a normalized 10/13-digit ISBN from metadata identifiers
local function extractIsbn(identifiers)
    if type(identifiers) ~= "string" then
        return nil
    end
    -- Prefer explicitly labelled ISBN values (common in EPUB metadata).
    for value in identifiers:gmatch("[Ii][Ss][Bb][Nn]:%s*([%dXx%-%s]+)") do
        local isbn = normalizeIsbn(value)
        if isbn then
            return isbn
        end
    end
    -- Fallback for unlabelled values packed into identifiers.
    for run in identifiers:gmatch("[%dXx%-]+") do
        local isbn = normalizeIsbn(run)
        if isbn then
            return isbn
        end
    end
    return nil
end

-- Get book ID (ISBN or title+author hash)
function StoryGraphPlugin:getBookId()
    local props = self.ui.document:getProps()

    -- Try ISBN first. KOReader exposes EPUB identifiers (e.g. "ISBN:978..."),
    -- not a top-level props.isbn field.
    local isbn = extractIsbn(props.isbn) or extractIsbn(props.identifiers)
    if isbn then
        return "isbn:" .. isbn
    end

    -- Fallback to title+author hash
    local key = (props.title or "") .. (props.authors or "")
    if key ~= "" then
        -- Simple hash for identification
        local hash = 0
        for i = 1, #key do
            hash = (hash * 31 + string.byte(key, i)) % 2^32
        end
        return "hash:" .. string.format("%08x", hash)
    end

    return nil
end

-- Resolve local book ID to StoryGraph edition UUID
function StoryGraphPlugin:resolveStoryGraphId(local_id)
    -- Check cache first
    local cached = Config.getBookMapping(local_id)
    if cached then
        return cached
    end

    -- If it's an ISBN, look it up
    local isbn = local_id:match("^isbn:(.+)$")
    if isbn then
        local books = Api.searchByISBN(isbn)
        if books and #books > 0 then
            local uuid = books[1].uuid
            Config.setBookMapping(local_id, uuid)
            return uuid
        end
    end

    -- Fallback to local ID
    return nil
end

-- Get current reading percentage (0-100)
function StoryGraphPlugin:getReadingPercentage()
    local current_page = self.ui.document:getCurrentPage()
    local total_pages = self.ui.document:getPageCount()

    if total_pages and total_pages > 0 then
        return math.floor((current_page / total_pages) * 100)
    end

    return 0
end

-- Get total page count
function StoryGraphPlugin:getPageCount()
    return self.ui.document:getPageCount() or 0
end

-- Add to main menu
function StoryGraphPlugin:addToMainMenu(menu_items)
    menu_items.storygraph = {
        text = "StoryGraph sync",
        sub_item_table = {
            {
                text = "Configure credentials",
                callback = function()
                    self:showCredentialsDialog()
                end,
            },
            {
                text = "Sync now",
                callback = function()
                    self:manualSync()
                end,
            },
            {
                text = "Check login status",
                callback = function()
                    self:checkLoginStatus()
                end,
            },
            {
                text = "Clear sync queue",
                callback = function()
                    Sync.clearQueue()
                    UIManager:show(InfoMessage:new{
                        text = "Sync queue cleared",
                    })
                end,
            },
        },
    }
end

-- Show credentials input dialog
function StoryGraphPlugin:showCredentialsDialog()
    local creds = Config.getCredentials()

    self.credentials_dialog = MultiInputDialog:new{
        title = "StoryGraph Credentials",
        fields = {
            {
                text = creds.email or "",
                hint = "Email",
            },
            {
                text = creds.password or "",
                hint = "Password",
                text_type = "password",
            },
        },
        buttons = {
            {
                {
                    text = "Cancel",
                    callback = function()
                        UIManager:close(self.credentials_dialog)
                    end,
                },
                {
                    text = "Save & Test",
                    is_enter_default = true,
                    callback = function()
                        local fields = self.credentials_dialog:getFields()
                        local email = fields[1]
                        local password = fields[2]

                        Config.setCredentials(email, password)

                        -- Test login
                        local success, err = Api.login()
                        UIManager:close(self.credentials_dialog)

                        if success then
                            UIManager:show(InfoMessage:new{
                                text = "Credentials saved and verified",
                            })
                        else
                            UIManager:show(InfoMessage:new{
                                text = "Login failed: " .. (err or "unknown error"),
                            })
                        end
                    end,
                },
            },
        },
    }
    UIManager:show(self.credentials_dialog)
    self.credentials_dialog:onShowKeyboard()
end

-- Manual sync trigger
function StoryGraphPlugin:manualSync()
    local success, err = Sync.processQueue()
    if success then
        UIManager:show(InfoMessage:new{
            text = "Sync successful",
        })
    else
        UIManager:show(InfoMessage:new{
            text = "Sync failed: " .. (err or "will retry later"),
        })
    end
end

-- Check whether StoryGraph session is currently logged in
function StoryGraphPlugin:checkLoginStatus()
    local status, err = Api.getLoginStatus()
    local message

    if status then
        if not status.configured then
            message = "StoryGraph Login:\n\nCredentials: Not configured\nLogged in: No"
        elseif status.logged_in then
            message = "StoryGraph Login:\n\nCredentials: Configured\nLogged in: Yes"
        else
            message = "StoryGraph Login:\n\nCredentials: Configured\nLogged in: No"
        end
    else
        message = "StoryGraph Login:\n\nCould not verify login status"
        if err then
            message = message .. ": " .. err
        end
    end

    UIManager:show(InfoMessage:new{
        text = message,
        timeout = 3,
    })
end

-- Debug/test interface for HttpInspector visual tests
-- These methods expose internal state for programmatic testing

function StoryGraphPlugin:testGetState()
    return {
        credentials = Config.getCredentials(),
        session_cookies = Config.getSessionCookies(),
        csrf_token = Config.getCsrfToken(),
        queue = Sync.getQueue(),
    }
end

function StoryGraphPlugin:testSetCredentials(email, password)
    Config.setCredentials(email, password)
    return "ok"
end

function StoryGraphPlugin:testClearSession()
    Config.clearSession()
    return "ok"
end

function StoryGraphPlugin:testSimulateBookOpen(book_id)
    Sync.onBookOpen(book_id)
    return "ok"
end

function StoryGraphPlugin:testSimulateBookClose(book_id, percentage, page_count)
    Sync.onBookClose(book_id, percentage, page_count)
    return "ok"
end

function StoryGraphPlugin:testClearQueue()
    Sync.clearQueue()
    return "ok"
end

function StoryGraphPlugin:testManualSync()
    return Sync.processQueue()
end

function StoryGraphPlugin:testGetSyncState(book_id)
    return Config.getLastSyncState(book_id)
end

function StoryGraphPlugin:testSetSyncState(book_id, status, percentage)
    Config.setLastSyncState(book_id, status, percentage)
    return "ok"
end

return StoryGraphPlugin
