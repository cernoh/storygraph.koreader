require("spec_helper")

describe("Sync", function()
    local Sync, Config, mock_api

    before_each(function()
        local helper = require("spec_helper")
        helper.reset()

        -- Mock api to avoid HTTP calls
        mock_api = {
            calls = {},
            login = function()
                table.insert(mock_api.calls, { type = "login" })
                return true
            end,
            updateStatus = function(book_id, status)
                table.insert(mock_api.calls, { type = "status", book_id = book_id, status = status })
                return true
            end,
            updateProgress = function(book_id, pct, pages, last_pct)
                table.insert(mock_api.calls, {
                    type = "progress",
                    book_id = book_id,
                    percentage = pct,
                    page_count = pages,
                    last_percentage = last_pct,
                })
                return true
            end,
            searchByISBN = function() return {} end,
        }
        package.preload["api"] = function() return mock_api end

        Config = require("config")
        Config.setSessionCookies({ _storygraph_session = "test_session" })
        Sync = require("sync")
    end)

    describe("queueAction", function()
        before_each(function()
            Sync.clearQueue()
        end)

        it("adds action to empty queue", function()
            Sync.queueAction("book1", "status", { status = "currently-reading" })
            local queue = require("luasettings").open():readSetting("storygraph_queue", {})
            assert.are.equal(1, #queue)
            assert.are.equal("book1", queue[1].book_id)
            assert.are.equal("status", queue[1].action_type)
        end)

        it("deduplicates same book+action_type", function()
            Sync.queueAction("book1", "status", { status = "currently-reading" })
            Sync.queueAction("book1", "status", { status = "read" })
            local queue = require("luasettings").open():readSetting("storygraph_queue", {})
            assert.are.equal(1, #queue)
            assert.are.equal("read", queue[1].data.status)
        end)

        it("allows different action_types for same book", function()
            Sync.queueAction("book1", "status", { status = "read" })
            Sync.queueAction("book1", "progress", { percentage = 50 })
            local queue = require("luasettings").open():readSetting("storygraph_queue", {})
            assert.are.equal(2, #queue)
        end)

        it("allows same action_type for different books", function()
            Sync.queueAction("book1", "status", { status = "read" })
            Sync.queueAction("book2", "status", { status = "currently-reading" })
            local queue = require("luasettings").open():readSetting("storygraph_queue", {})
            assert.are.equal(2, #queue)
        end)
    end)

    describe("shouldSkip", function()
        it("returns false when no previous sync state", function()
            local should_skip = Sync.shouldSkip("book1", "status", { status = "read" })
            assert.falsy(should_skip)
        end)

        it("returns true when status unchanged", function()
            Config.setLastSyncState("book1", "read", 100)
            local should_skip = Sync.shouldSkip("book1", "status", { status = "read" })
            assert.truthy(should_skip)
        end)

        it("returns false when status changed", function()
            Config.setLastSyncState("book1", "currently-reading", 50)
            local should_skip = Sync.shouldSkip("book1", "status", { status = "read" })
            assert.falsy(should_skip)
        end)

        it("returns true when percentage unchanged", function()
            Config.setLastSyncState("book1", "currently-reading", 50)
            local should_skip = Sync.shouldSkip("book1", "progress", { percentage = 50 })
            assert.truthy(should_skip)
        end)

        it("returns false when percentage changed", function()
            Config.setLastSyncState("book1", "currently-reading", 50)
            local should_skip = Sync.shouldSkip("book1", "progress", { percentage = 75 })
            assert.falsy(should_skip)
        end)
    end)

    describe("onBookClose threshold", function()
        before_each(function()
            Sync.clearQueue()
        end)

        it("marks as 'read' when percentage >= 95", function()
            Sync.onBookClose("book1", 95, 300)
            local state = Config.getLastSyncState("book1")
            assert.are.equal("read", state.status)
            assert.are.equal(100, state.percentage)
        end)

        it("marks as 'read' when percentage > 95", function()
            Sync.onBookClose("book1", 98, 300)
            local state = Config.getLastSyncState("book1")
            assert.are.equal("read", state.status)
            assert.are.equal(100, state.percentage)
        end)

        it("marks as 'currently-reading' when percentage < 95", function()
            Sync.onBookClose("book1", 94, 300)
            local state = Config.getLastSyncState("book1")
            assert.are.equal("currently-reading", state.status)
            assert.are.equal(94, state.percentage)
        end)

        it("normalizes percentage to 100 when threshold reached", function()
            Sync.onBookClose("book1", 96, 300)
            local state = Config.getLastSyncState("book1")
            assert.are.equal(100, state.percentage)
        end)
    end)

    describe("onBookOpen", function()
        before_each(function()
            Sync.clearQueue()
        end)

        it("sets status to 'currently-reading'", function()
            Sync.onBookOpen("book1")
            local state = Config.getLastSyncState("book1")
            assert.are.equal("currently-reading", state.status)
        end)

        it("does not overwrite 'read' status", function()
            Config.setLastSyncState("book1", "read", 100)
            Sync.onBookOpen("book1")
            local state = Config.getLastSyncState("book1")
            assert.are.equal("read", state.status)
            assert.are.equal(100, state.percentage)
        end)

        it("does not overwrite 'finished' status", function()
            Config.setLastSyncState("book1", "finished", 100)
            Sync.onBookOpen("book1")
            local state = Config.getLastSyncState("book1")
            assert.are.equal("finished", state.status)
        end)

        it("overwrites 'currently-reading' status", function()
            Config.setLastSyncState("book1", "currently-reading", 50)
            Sync.onBookOpen("book1")
            local state = Config.getLastSyncState("book1")
            assert.are.equal("currently-reading", state.status)
        end)
    end)

    describe("processQueue retry", function()
        before_each(function()
            Sync.clearQueue()
        end)

        it("removes successful actions from queue", function()
            Sync.queueAction("book1", "status", { status = "read" })
            Sync.processQueue()
            local queue = require("luasettings").open():readSetting("storygraph_queue", {})
            assert.are.equal(0, #queue)
        end)

        it("keeps failed actions in queue", function()
            -- Mock API to fail
            package.loaded["api"] = nil
            package.preload["api"] = function()
                return {
                    login = function() return true end,
                    updateStatus = function() return false, "network error" end,
                    updateProgress = function() return true end,
                }
            end
            package.loaded["sync"] = nil
            Sync = require("sync")

            Sync.queueAction("book1", "status", { status = "read" })
            Sync.processQueue()
            local queue = require("luasettings").open():readSetting("storygraph_queue", {})
            assert.are.equal(1, #queue)
        end)

        it("retries failed actions on next processQueue", function()
            local call_count = 0
            package.loaded["api"] = nil
            package.preload["api"] = function()
                return {
                    login = function() return true end,
                    updateStatus = function()
                        call_count = call_count + 1
                        if call_count == 1 then
                            return false, "network error"
                        end
                        return true
                    end,
                    updateProgress = function() return true end,
                }
            end
            package.loaded["sync"] = nil
            Sync = require("sync")

            Sync.queueAction("book1", "status", { status = "read" })
            Sync.processQueue()
            local queue = require("luasettings").open():readSetting("storygraph_queue", {})
            assert.are.equal(1, #queue)

            Sync.processQueue()
            queue = require("luasettings").open():readSetting("storygraph_queue", {})
            assert.are.equal(0, #queue)
        end)

        it("returns the first error message when actions fail", function()
            package.loaded["api"] = nil
            package.preload["api"] = function()
                return {
                    login = function() return true end,
                    updateStatus = function() return false, "Cloudflare error 1020 — HTTP 403" end,
                    updateProgress = function() return true end,
                }
            end
            package.loaded["sync"] = nil
            Sync = require("sync")

            Sync.queueAction("book1", "status", { status = "read" })
            local ok, err = Sync.processQueue()
            assert.is_false(ok)
            assert.are.equal("Cloudflare error 1020 — HTTP 403", err)
        end)
    end)

    describe("clearQueue", function()
        it("empties the queue", function()
            Sync.queueAction("book1", "status", { status = "read" })
            Sync.clearQueue()
            local queue = require("luasettings").open():readSetting("storygraph_queue", {})
            assert.are.equal(0, #queue)
        end)
    end)

    describe("stays-read invariant on close", function()
        it("does not downgrade a finished book when closed at low percentage", function()
            Config.setLastSyncState("book-done", "read", 100)
            Sync.onBookClose("book-done", 20, 300)

            local state = Config.getLastSyncState("book-done")
            assert.are.equal("read", state.status)
            assert.are.equal(100, state.percentage)
            assert.are.equal(0, #Sync.getQueue())
            assert.are.equal(0, #mock_api.calls)
        end)

        it("still retries queued actions for other books when closing finished book", function()
            Config.setLastSyncState("book-done", "read", 100)
            Sync.queueAction("other-book", "status", { status = "currently-reading" })
            mock_api.calls = {}

            Sync.onBookClose("book-done", 20, 300)

            assert.are.equal(1, #mock_api.calls)
            assert.are.equal("status", mock_api.calls[1].type)
            assert.are.equal("other-book", mock_api.calls[1].book_id)
        end)

        it("retries queued actions when opening finished book", function()
            Config.setLastSyncState("book-done", "finished", 100)
            Sync.queueAction("other-book", "status", { status = "read" })
            mock_api.calls = {}

            Sync.onBookOpen("book-done")

            assert.are.equal(1, #mock_api.calls)
            assert.are.equal("other-book", mock_api.calls[1].book_id)
        end)
    end)

    describe("mapped book IDs", function()
        it("uses persisted mapping when queueing actions", function()
            Config.setBookMapping("isbn:9780141439518", "uuid-1")
            Sync.queueAction("isbn:9780141439518", "status", { status = "read" })
            local queue = Sync.getQueue()
            assert.are.equal(1, #queue)
            assert.are.equal("uuid-1", queue[1].book_id)
        end)

        it("remaps legacy local IDs and collapses duplicate actions", function()
            Sync.queueAction("isbn:9780141439518", "status", { status = "currently-reading" })
            Config.setBookMapping("isbn:9780141439518", "uuid-1")
            Sync.queueAction("uuid-1", "status", { status = "read" })
            Sync.queueAction("isbn:9780141439518", "progress", {
                percentage = 50,
                page_count = 300,
                last_percentage = 10,
            })
            mock_api.calls = {}

            assert.is_true(Sync.processQueue())

            assert.are.equal(2, #mock_api.calls)
            assert.are.equal("status", mock_api.calls[1].type)
            assert.are.equal("uuid-1", mock_api.calls[1].book_id)
            assert.are.equal("read", mock_api.calls[1].status)
            assert.are.equal("progress", mock_api.calls[2].type)
            assert.are.equal("uuid-1", mock_api.calls[2].book_id)
            assert.are.equal(50, mock_api.calls[2].percentage)
            assert.are.equal(0, #Sync.getQueue())
        end)

        it("uses mapped state for skip checks", function()
            Config.setBookMapping("isbn:123", "uuid-1")
            Config.setLastSyncState("uuid-1", "read", 100)
            assert.is_true(Sync.shouldSkip("isbn:123", "status", { status = "read" }))
            assert.is_true(Sync.shouldSkip("isbn:123", "progress", { percentage = 100 }))
        end)
    end)

    describe("state updates after sync", function()
        it("preserves previous percentage when only status is synced", function()
            Config.setLastSyncState("book1", "currently-reading", 40)
            Sync.queueAction("book1", "status", { status = "read" })

            assert.is_true(Sync.processQueue())

            local state = Config.getLastSyncState("book1")
            assert.are.equal("read", state.status)
            assert.are.equal(40, state.percentage)
        end)

        it("retains failed action while removing succeeded action", function()
            local first = true
            mock_api.updateStatus = function(book_id, status)
                table.insert(mock_api.calls, { type = "status", book_id = book_id, status = status })
                if book_id == "book-a" and first then
                    first = false
                    return false, "network error"
                end
                return true
            end
            Sync.queueAction("book-a", "status", { status = "read" })
            Sync.queueAction("book-b", "status", { status = "currently-reading" })

            local ok, err = Sync.processQueue()

            assert.is_false(ok)
            assert.are.equal("network error", err)
            local queue = Sync.getQueue()
            assert.are.equal(1, #queue)
            assert.are.equal("book-a", queue[1].book_id)
            assert.are.equal("currently-reading", Config.getLastSyncState("book-b").status)
            assert.is_nil(Config.getLastSyncState("book-a"))
        end)

        it("does not login or call API for empty queue", function()
            mock_api.calls = {}
            assert.is_true(Sync.processQueue())
            assert.are.equal(0, #mock_api.calls)
        end)

        it("keeps queue intact when login fails", function()
            Config.clearSession()
            package.loaded["api"] = nil
            package.preload["api"] = function()
                return {
                    login = function() return false, "No credentials configured" end,
                    updateStatus = function() error("must not upload") end,
                    updateProgress = function() error("must not upload") end,
                }
            end
            package.loaded["sync"] = nil
            Sync = require("sync")

            Sync.queueAction("book1", "status", { status = "read" })
            local ok, err = Sync.processQueue()
            assert.is_false(ok)
            assert.are.equal("No credentials configured", err)
            assert.are.equal(1, #Sync.getQueue())
        end)
    end)
end)
