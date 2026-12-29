-- Integration test: full plugin flow with real KOReader modules
-- Tests onBookOpen → queue → onBookClose → processQueue with real storage

require("spec_helper")

describe("Plugin flow with real KOReader", function()
    local Sync, Config, helper

    before_each(function()
        helper = require("spec.integration.spec_helper")
        helper.full_reset()

        -- Mock API (no real HTTP)
        local api_calls = {}
        local mock_api = {
            login = function() return true end,
            updateStatus = function(book_id, status)
                table.insert(api_calls, { type = "status", book_id = book_id, status = status })
                return true
            end,
            updateProgress = function(book_id, pct, pages, last_pct)
                table.insert(api_calls, {
                    type = "progress",
                    book_id = book_id,
                    pct = pct,
                    pages = pages,
                    last_pct = last_pct,
                })
                return true
            end,
            searchByISBN = function() return {} end,
        }
        package.preload["api"] = function() return mock_api end

        Config = require("config")
        Sync = require("sync")
        -- Expose api_calls for assertions via upvalue
        _G._api_calls = api_calls
    end)

    after_each(function()
        _G._api_calls = nil
    end)

    describe("full read session", function()
        it("queues status on open, status+progress on close", function()
            Sync.onBookOpen("isbn:123")
            Sync.onBookClose("isbn:123", 50, 300)

            local state = Config.getLastSyncState("isbn:123")
            assert.truthy(state)
            assert.are.equal("currently-reading", state.status)
            assert.are.equal(50, state.percentage)

            assert.are.same({
                { type = "status", book_id = "isbn:123", status = "currently-reading" },
                { type = "progress", book_id = "isbn:123", pct = 50, pages = 300, last_pct = 0 },
            }, _G._api_calls)
            assert.are.equal(0, #Sync.getQueue())
        end)

        it("marks book as finished at 95% threshold", function()
            Sync.onBookOpen("isbn:456")
            Sync.onBookClose("isbn:456", 96, 200)

            local state = Config.getLastSyncState("isbn:456")
            assert.truthy(state)
            assert.are.equal("read", state.status)
            assert.are.equal(100, state.percentage)

            assert.are.same({
                { type = "status", book_id = "isbn:456", status = "currently-reading" },
                { type = "status", book_id = "isbn:456", status = "read" },
                { type = "progress", book_id = "isbn:456", pct = 100, pages = 200, last_pct = 0 },
            }, _G._api_calls)
            assert.are.equal(0, #Sync.getQueue())
        end)

        it("sends status then progress with correct payload on book close", function()
            Sync.onBookClose("isbn:789", 30, 400)
            assert.are.same({
                { type = "status", book_id = "isbn:789", status = "currently-reading" },
                { type = "progress", book_id = "isbn:789", pct = 30, pages = 400, last_pct = 0 },
            }, _G._api_calls)
            assert.are.equal(0, #Sync.getQueue())
        end)
    end)

    describe("stays read invariant", function()
        it("reopening and reclosing a finished book preserves read/100", function()
            Sync.onBookClose("isbn:done", 97, 300)
            local call_count = #_G._api_calls
            local state = Config.getLastSyncState("isbn:done")
            assert.are.equal("read", state.status)
            assert.are.equal(100, state.percentage)

            -- Reopen and close are both no-ops for a finished book
            Sync.onBookOpen("isbn:done")
            Sync.onBookClose("isbn:done", 10, 300)

            -- Status should still be "read" and no new uploads sent
            state = Config.getLastSyncState("isbn:done")
            assert.are.equal("read", state.status)
            assert.are.equal(100, state.percentage)
            assert.are.equal(call_count, #_G._api_calls)
            assert.are.equal(0, #Sync.getQueue())
        end)
    end)

    describe("queue deduplication", function()
        it("multiple opens only queue one status update", function()
            Sync.onBookOpen("isbn:dedup")
            Sync.onBookOpen("isbn:dedup")
            Sync.onBookOpen("isbn:dedup")
            local state = Config.getLastSyncState("isbn:dedup")
            assert.truthy(state)
            assert.are.equal("currently-reading", state.status)
            assert.are.equal(1, #_G._api_calls)
            assert.are.equal(0, #Sync.getQueue())
        end)

        it("deduplicates pending actions of same type for same book", function()
            package.preload["api"] = function()
                return {
                    login = function() return false, "offline" end,
                    updateStatus = function() return false, "offline" end,
                    updateProgress = function() return false, "offline" end,
                    searchByISBN = function() return {} end,
                }
            end
            package.loaded["sync"] = nil
            package.loaded["api"] = nil
            Sync = require("sync")

            Sync.queueAction("isbn:dup", "status", { status = "currently-reading" })
            Sync.queueAction("isbn:dup", "status", { status = "read" })
            Sync.queueAction("isbn:dup", "progress", { percentage = 10, page_count = 100 })
            Sync.queueAction("isbn:dup", "progress", { percentage = 20, page_count = 100 })

            local queue = Sync.getQueue()
            assert.are.equal(2, #queue)
            assert.are.equal("status", queue[1].action_type)
            assert.are.equal("read", queue[1].data.status)
            assert.are.equal("progress", queue[2].action_type)
            assert.are.equal(20, queue[2].data.percentage)
        end)
    end)

    describe("retry piggyback", function()
        it("failed actions retry on next book open", function()
            -- Set session cookies so processQueue doesn't call login
            Config.setSessionCookies({ _storygraph_session = "test_session" })

            local call_count = 0
            local statuses = {}
            package.preload["api"] = function()
                return {
                    login = function() return true end,
                    updateStatus = function(book_id, status)
                        call_count = call_count + 1
                        table.insert(statuses, { book_id = book_id, status = status })
                        if call_count <= 1 then
                            return false, "network error"
                        end
                        return true
                    end,
                    updateProgress = function() return true end,
                    searchByISBN = function() return {} end,
                }
            end
            package.loaded["sync"] = nil
            package.loaded["api"] = nil
            Sync = require("sync")

            -- First open: status update fails, stays in queue
            Sync.onBookOpen("isbn:retry")
            assert.are.equal(1, call_count)
            local queue = Sync.getQueue()
            assert.are.equal(1, #queue)
            assert.are.equal("status", queue[1].action_type)
            assert.is_nil(Config.getLastSyncState("isbn:retry"))

            -- Second open: retries the failed action and clears queue
            Sync.onBookOpen("isbn:retry")
            assert.are.equal(2, call_count)
            assert.are.same({
                { book_id = "isbn:retry", status = "currently-reading" },
                { book_id = "isbn:retry", status = "currently-reading" },
            }, statuses)
            assert.are.equal(0, #Sync.getQueue())
            assert.are.equal("currently-reading", Config.getLastSyncState("isbn:retry").status)
        end)
    end)

    describe("state persists across module reloads", function()
        it("sync state survives reload", function()
            Sync.onBookClose("isbn:persist", 75, 200)
            local state_before = Config.getLastSyncState("isbn:persist")
            assert.truthy(state_before)
            assert.are.equal("currently-reading", state_before.status)
            assert.are.equal(75, state_before.percentage)

            -- Reload modules (files stay on disk)
            helper.reset()
            Config = require("config")

            local state_after = Config.getLastSyncState("isbn:persist")
            assert.truthy(state_after, "state should persist to disk")
            assert.are.equal("currently-reading", state_after.status)
            assert.are.equal(75, state_after.percentage)
            assert.truthy(state_after.timestamp)
        end)
    end)
end)
