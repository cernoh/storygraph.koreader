-- Integration test: queue persistence across simulated restarts
-- Proves the sync queue survives process death via real KOReader LuaSettings file I/O

require("spec_helper")

describe("Queue persistence with real KOReader storage", function()
    local Sync, Config, helper

    before_each(function()
        helper = require("spec.integration.spec_helper")
        helper.full_reset()

        -- Mock API that always fails (so queue items stay)
        package.preload["api"] = function()
            return {
                login = function() return false, "no network" end,
                updateStatus = function() return false, "no network" end,
                updateProgress = function() return false, "no network" end,
                searchByISBN = function() return {} end,
            }
        end

        Config = require("config")
        Sync = require("sync")
    end)

    it("queue survives module reload (simulated restart)", function()
        -- Queue an action (API fails, so it stays in queue)
        Sync.queueAction("isbn:survive", "progress", {
            percentage = 75,
            page_count = 200,
            last_percentage = 50,
        })

        -- Simulate process restart: reload modules only (files persist)
        helper.reset()

        -- Re-setup with succeeding API
        local calls = {}
        package.preload["api"] = function()
            return {
                login = function() return true end,
                updateStatus = function() return true end,
                updateProgress = function(book_id, pct, pages, last_pct)
                    table.insert(calls, {
                        book_id = book_id,
                        pct = pct,
                        pages = pages,
                        last_pct = last_pct,
                    })
                    return true
                end,
                searchByISBN = function() return {} end,
            }
        end

        Sync = require("sync")
        local persisted = Sync.getQueue()
        assert.are.equal(1, #persisted)
        assert.are.equal("isbn:survive", persisted[1].book_id)
        assert.are.equal("progress", persisted[1].action_type)
        assert.are.equal(75, persisted[1].data.percentage)
        assert.are.equal(200, persisted[1].data.page_count)
        assert.are.equal(50, persisted[1].data.last_percentage)

        -- processQueue should find and process the persisted action
        local result = Sync.processQueue()
        assert.is_true(result, "should process the persisted queue item")
        assert.are.equal(0, #Sync.getQueue())
        assert.are.same({
            { book_id = "isbn:survive", pct = 75, pages = 200, last_pct = 50 },
        }, calls)
    end)

    it("multiple books' queue entries all persist", function()
        Sync.queueAction("isbn:book1", "status", { status = "read" })
        Sync.queueAction("isbn:book2", "progress", {
            percentage = 30,
            page_count = 100,
            last_percentage = 0,
        })
        Sync.queueAction("isbn:book3", "status", { status = "currently-reading" })

        -- Reload modules only
        helper.reset()

        -- Re-setup with succeeding API
        local calls = {}
        package.preload["api"] = function()
            return {
                login = function() return true end,
                updateStatus = function(book_id, status)
                    table.insert(calls, { type = "status", book_id = book_id, status = status })
                    return true
                end,
                updateProgress = function(book_id, pct)
                    table.insert(calls, { type = "progress", book_id = book_id, pct = pct })
                    return true
                end,
                searchByISBN = function() return {} end,
            }
        end
        Sync = require("sync")
        local persisted = Sync.getQueue()
        assert.are.equal(3, #persisted)

        -- Process should succeed and clear all 3
        local result = Sync.processQueue()
        assert.is_true(result)
        assert.are.equal(0, #Sync.getQueue())
        assert.are.same({
            { type = "status", book_id = "isbn:book1", status = "read" },
            { type = "progress", book_id = "isbn:book2", pct = 30 },
            { type = "status", book_id = "isbn:book3", status = "currently-reading" },
        }, calls)
    end)

    it("failed queue items survive repeated restarts", function()
        -- Queue with failing API
        Sync.queueAction("isbn:retry", "status", { status = "read" })

        -- Restart 1: still fails
        helper.reset()
        package.preload["api"] = function()
            return {
                login = function() return false, "no network" end,
                updateStatus = function() return false, "no network" end,
                updateProgress = function() return true end,
                searchByISBN = function() return {} end,
            }
        end
        Sync = require("sync")
        assert.is_false(Sync.processQueue())
        local queue = Sync.getQueue()
        assert.are.equal(1, #queue)
        assert.are.equal("isbn:retry", queue[1].book_id)
        assert.are.equal("read", queue[1].data.status)

        -- Restart 2: now succeeds
        helper.reset()
        local calls = {}
        package.preload["api"] = function()
            return {
                login = function() return true end,
                updateStatus = function(book_id, status)
                    table.insert(calls, { book_id = book_id, status = status })
                    return true
                end,
                updateProgress = function() return true end,
                searchByISBN = function() return {} end,
            }
        end
        Sync = require("sync")
        Config = require("config")
        assert.are.equal(1, #Sync.getQueue())
        local result = Sync.processQueue()
        assert.is_true(result, "should succeed after restart")
        assert.are.equal(0, #Sync.getQueue())
        assert.are.same({ { book_id = "isbn:retry", status = "read" } }, calls)
        assert.are.equal("read", Config.getLastSyncState("isbn:retry").status)
    end)
end)
