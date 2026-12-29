-- sync.lua — Sync queue and retry logic
-- Batches actions on book close, retries on next action

local DataStorage = require("datastorage")
local LuaSettings = require("luasettings")
local Api = require("api")
local Config = require("config")
local logger = require("logger")

local Sync = {}

local QUEUE_FILE = DataStorage:getSettingsDir() .. "/storygraph_queue.lua"
local queue_settings = LuaSettings:open(QUEUE_FILE)

-- Progress threshold: 95% KOReader = 100% StoryGraph
local FINISHED_THRESHOLD = 95

-- Get pending actions queue
local function getQueue()
    return queue_settings:readSetting("storygraph_queue", {})
end

-- Save queue
local function saveQueue(queue)
    queue_settings:saveSetting("storygraph_queue", queue)
    queue_settings:flush()
end

local function mappedBookId(book_id)
    return Config.getBookMapping(book_id) or book_id
end

-- Add action to queue
function Sync.queueAction(book_id, action_type, data)
    book_id = mappedBookId(book_id)
    local queue = getQueue()

    -- Deduplicate: replace existing action of same type for same book
    for i, item in ipairs(queue) do
        if item.book_id == book_id and item.action_type == action_type then
            queue[i].data = data
            saveQueue(queue)
            logger.info("StoryGraph: Updated queued " .. action_type .. " for book " .. book_id)
            return
        end
    end

    table.insert(queue, {
        book_id = book_id,
        action_type = action_type,
        data = data,
    })
    saveQueue(queue)
    logger.info("StoryGraph: Queued " .. action_type .. " for book " .. book_id)
end

-- Check if action should be skipped (state unchanged)
function Sync.shouldSkip(book_id, action_type, new_data)
    local last_sync = Config.getLastSyncState(mappedBookId(book_id))
    if not last_sync then
        return false
    end

    if action_type == "status" and last_sync.status == new_data.status then
        return true
    end

    if action_type == "progress" and last_sync.percentage == new_data.percentage then
        return true
    end

    return false
end

-- Process queue: attempt to sync all pending actions
-- Returns true on full success, or false plus an error message on failure
function Sync.processQueue()
    local queue = getQueue()
    if #queue == 0 then
        return true
    end

    -- Collapse queued actions after resolving any local ID mappings
    local normalized = {}
    local normalized_index = {}
    local queue_changed = false
    for _, item in ipairs(queue) do
        local old_id = item.book_id
        item.book_id = mappedBookId(item.book_id)
        if item.book_id ~= old_id then
            queue_changed = true
        end
        local key = item.book_id .. "\0" .. tostring(item.action_type)
        if normalized_index[key] then
            normalized[normalized_index[key]].data = item.data
            queue_changed = true
        else
            table.insert(normalized, item)
            normalized_index[key] = #normalized
        end
    end
    if queue_changed then
        saveQueue(normalized)
    end
    queue = normalized

    logger.info("StoryGraph: Processing queue with " .. #queue .. " actions")

    -- Ensure we're logged in
    local cookies = Config.getSessionCookies()
    if not cookies["_storygraph_session"] then
        local ok, err = Api.login()
        if not ok then
            logger.warn("StoryGraph: Login failed, queue will retry later: " .. err)
            return false, err
        end
    end

    local failed = {}
    local succeeded = {}
    local first_error = nil

    for _, item in ipairs(queue) do
        local ok, err

        if item.action_type == "status" then
            ok, err = Api.updateStatus(item.book_id, item.data.status)
            if ok then
                local last_sync = Config.getLastSyncState(item.book_id)
                Config.setLastSyncState(item.book_id, item.data.status,
                    last_sync and last_sync.percentage or nil)
            end
        elseif item.action_type == "progress" then
            ok, err = Api.updateProgress(
                item.book_id,
                item.data.percentage,
                item.data.page_count,
                item.data.last_percentage
            )
            if ok then
                local last_sync = Config.getLastSyncState(item.book_id)
                local current_status = last_sync and last_sync.status or "currently-reading"
                Config.setLastSyncState(item.book_id, current_status, item.data.percentage)
            end
        end

        if ok then
            table.insert(succeeded, item)
        else
            logger.warn("StoryGraph: Action failed, will retry: " .. tostring(err))
            if not first_error then
                first_error = err
            end
            table.insert(failed, item)
        end
    end

    -- Keep only failed actions in queue
    saveQueue(failed)

    if #succeeded > 0 then
        logger.info("StoryGraph: Synced " .. #succeeded .. " actions")
    end

    return #failed == 0, first_error
end

-- Queue book open event (status: currently-reading)
function Sync.onBookOpen(book_id)
    book_id = mappedBookId(book_id)
    -- Don't overwrite "read" status if book was already finished
    local last_sync = Config.getLastSyncState(book_id)
    if last_sync and (last_sync.status == "read" or last_sync.status == "finished") then
        logger.info("StoryGraph: Book already finished, skipping status update")
        Sync.processQueue()
        return
    end

    local data = { status = "currently-reading" }

    if not Sync.shouldSkip(book_id, "status", data) then
        Sync.queueAction(book_id, "status", data)
    end

    -- Retry any failed actions from previous sessions
    Sync.processQueue()
end

-- Queue book close event (status + progress)
function Sync.onBookClose(book_id, percentage, page_count)
    book_id = mappedBookId(book_id)
    -- Don't downgrade a book that was already finished
    local last_sync = Config.getLastSyncState(book_id)
    if last_sync and (last_sync.status == "read" or last_sync.status == "finished") then
        logger.info("StoryGraph: Book already finished, skipping close updates")
        Sync.processQueue()
        return
    end

    -- Determine status based on threshold
    local status = "currently-reading"
    if percentage >= FINISHED_THRESHOLD then
        status = "read"
        percentage = 100  -- Normalize to 100% for StoryGraph
    end

    -- Queue status update
    local status_data = { status = status }
    if not Sync.shouldSkip(book_id, "status", status_data) then
        Sync.queueAction(book_id, "status", status_data)
    end

    -- Queue progress update
    local last_percentage = last_sync and last_sync.percentage or 0

    local progress_data = {
        percentage = percentage,
        page_count = page_count,
        last_percentage = last_percentage,
    }

    if not Sync.shouldSkip(book_id, "progress", progress_data) then
        Sync.queueAction(book_id, "progress", progress_data)
    end

    -- Process queue immediately on book close
    Sync.processQueue()
end

-- Clear queue (for testing or manual reset)
function Sync.clearQueue()
    saveQueue({})
end

-- Get current queue (for testing)
function Sync.getQueue()
    return getQueue()
end

return Sync
