require("spec_helper")

describe("StoryGraphPlugin (real main.lua)", function()
    local helper, Config, UIManager
    local Api, Sync, StoryGraphPlugin, plugin
    local doc_props, current_page, total_pages
    local registered_menus

    local function make_plugin()
        local doc = {
            getProps = function() return doc_props or {} end,
            getCurrentPage = function() return current_page end,
            getPageCount = function() return total_pages end,
        }
        local menu = {
            registerToMainMenu = function(_, p)
                table.insert(registered_menus, p)
            end,
        }
        local ui = { menu = menu, document = doc }
        return StoryGraphPlugin:new{ ui = ui, dialog = ui, document = doc }
    end

    before_each(function()
        helper = require("spec_helper")
        helper.reset()
        Config = require("config")
        UIManager = require("ui/uimanager")
        registered_menus = {}
        doc_props = {}
        current_page = 1
        total_pages = 100

        Api = {
            calls = { getBookState = {}, searchByISBN = {}, login = 0, getLoginStatus = 0 },
            book_state = nil,
            book_state_error = nil,
            search_results = nil,
            search_error = nil,
            login_result = true,
            login_error = nil,
            login_status = nil,
            login_status_error = nil,
        }
        function Api.login()
            Api.calls.login = Api.calls.login + 1
            return Api.login_result, Api.login_error
        end
        function Api.getBookState(book_id)
            table.insert(Api.calls.getBookState, book_id)
            return Api.book_state, Api.book_state_error
        end
        function Api.searchByISBN(isbn)
            table.insert(Api.calls.searchByISBN, isbn)
            return Api.search_results, Api.search_error
        end
        function Api.getLoginStatus()
            Api.calls.getLoginStatus = Api.calls.getLoginStatus + 1
            return Api.login_status, Api.login_status_error
        end

        Sync = {
            calls = {},
            queue = {},
            process_result = true,
            process_error = nil,
        }
        function Sync.onBookOpen(book_id)
            table.insert(Sync.calls, { type = "open", book_id = book_id })
        end
        function Sync.onBookClose(book_id, percentage, page_count)
            table.insert(Sync.calls, {
                type = "close",
                book_id = book_id,
                percentage = percentage,
                page_count = page_count,
            })
        end
        function Sync.processQueue()
            table.insert(Sync.calls, { type = "processQueue" })
            return Sync.process_result, Sync.process_error
        end
        function Sync.clearQueue()
            table.insert(Sync.calls, { type = "clearQueue" })
            Sync.queue = {}
        end
        function Sync.getQueue()
            return Sync.queue
        end

        package.loaded["api"] = nil
        package.loaded["sync"] = nil
        package.loaded["main"] = nil
        package.preload["api"] = function() return Api end
        package.preload["sync"] = function() return Sync end
        StoryGraphPlugin = require("main")
        package.loaded["main"] = nil

        plugin = make_plugin()
    end)

    describe("init", function()
        it("registers itself to the main menu", function()
            assert.are.equal("storygraph", StoryGraphPlugin.name)
            assert.are.equal(1, #registered_menus)
            assert.are.equal(plugin, registered_menus[1])
        end)
    end)

    describe("getBookId", function()
        it("extracts ISBN from real KOReader identifiers", function()
            doc_props = { title = "Dune", authors = "Frank Herbert", identifiers = "ISBN:9780141439518" }
            assert.are.equal("isbn:9780141439518", plugin:getBookId())
        end)

        it("normalizes urn:isbn and hyphenated ISBN-13", function()
            doc_props = { identifiers = "urn:isbn:978-0-14-143951-8" }
            assert.are.equal("isbn:9780141439518", plugin:getBookId())
        end)

        it("normalizes ISBN-10 including X check digit", function()
            doc_props = { identifiers = "ISBN: 0-8044-2957-X" }
            assert.are.equal("isbn:080442957X", plugin:getBookId())
        end)

        it("supports a top-level props.isbn field", function()
            doc_props = { isbn = "978-3-16-148410-0" }
            assert.are.equal("isbn:9783161484100", plugin:getBookId())
        end)

        it("does not treat a UUID identifier as an ISBN", function()
            doc_props = {
                title = "Book",
                authors = "Author",
                identifiers = "urn:uuid:12345678-1234-5678-1234-567812345678",
            }
            local id = plugin:getBookId()
            assert.truthy(id:match("^hash:%x%x%x%x%x%x%x%x$"))
        end)

        it("prefers ISBN when UUID and ISBN identifiers are both present", function()
            doc_props = {
                identifiers = "urn:uuid:12345678-1234-5678-1234-567812345678 ISBN:9780141439518",
            }
            assert.are.equal("isbn:9780141439518", plugin:getBookId())
        end)

        it("hashes title+author when no ISBN is available", function()
            doc_props = { title = "Dune", authors = "Frank Herbert" }
            local id = plugin:getBookId()
            assert.truthy(id:match("^hash:%x%x%x%x%x%x%x%x$"))
            doc_props = { title = "Dune", authors = "Frank Herbert" }
            assert.are.equal(id, plugin:getBookId())
        end)

        it("returns nil when no identifying metadata exists", function()
            doc_props = {}
            assert.is_nil(plugin:getBookId())
            doc_props = { isbn = "", title = "", authors = "" }
            assert.is_nil(plugin:getBookId())
        end)
    end)

    describe("getReadingPercentage", function()
        it("computes floored percentage from document pages", function()
            current_page, total_pages = 150, 300
            assert.are.equal(50, plugin:getReadingPercentage())
            current_page, total_pages = 1, 3
            assert.are.equal(33, plugin:getReadingPercentage())
            current_page, total_pages = 300, 300
            assert.are.equal(100, plugin:getReadingPercentage())
        end)

        it("returns 0 for zero or nil page count", function()
            current_page, total_pages = 50, 0
            assert.are.equal(0, plugin:getReadingPercentage())
            current_page, total_pages = 50, nil
            assert.are.equal(0, plugin:getReadingPercentage())
        end)
    end)

    describe("onReaderReady", function()
        it("resolves mapping, shows remote status and queues open", function()
            doc_props = { identifiers = "ISBN:9780141439518" }
            Config.setBookMapping("isbn:9780141439518", "uuid-1")
            Api.book_state = { registered = true, status = "currently-reading", percentage = 42 }

            plugin:onReaderReady()

            assert.are.same({ "uuid-1" }, Api.calls.getBookState)
            assert.are.same({}, Api.calls.searchByISBN)
            assert.are.equal(1, #Sync.calls)
            assert.are.equal("open", Sync.calls[1].type)
            assert.are.equal("uuid-1", Sync.calls[1].book_id)
            assert.are.equal(1, #UIManager.shown)
            assert.are.equal(
                "StoryGraph Status:\n\nRegistered: Yes\nStatus: Currently Reading\nProgress: 42%",
                UIManager.shown[1].text)
            assert.are.equal(3, UIManager.shown[1].timeout)
        end)

        it("shows unregistered status", function()
            doc_props = { identifiers = "ISBN:9780141439518" }
            Config.setBookMapping("isbn:9780141439518", "uuid-1")
            Api.book_state = { registered = false }

            plugin:onReaderReady()

            assert.are.equal(
                "StoryGraph Status:\n\nRegistered: No\nProgress: Not tracked",
                UIManager.shown[1].text)
        end)

        it("shows cached state when remote lookup fails", function()
            doc_props = { identifiers = "ISBN:9780141439518" }
            Config.setBookMapping("isbn:9780141439518", "uuid-1")
            Config.setLastSyncState("uuid-1", "read", 100)
            Api.book_state = nil
            Api.book_state_error = "network down"

            plugin:onReaderReady()

            assert.are.equal(
                "StoryGraph Status (cached):\n\nStatus: Finished\nProgress: 100%",
                UIManager.shown[1].text)
        end)

        it("shows remote lookup error when no cached state exists", function()
            doc_props = { identifiers = "ISBN:9780141439518" }
            Config.setBookMapping("isbn:9780141439518", "uuid-1")
            Api.book_state = nil
            Api.book_state_error = "HTTP 500"

            plugin:onReaderReady()

            assert.are.equal("StoryGraph: Could not load status: HTTP 500", UIManager.shown[1].text)
        end)

        it("resolves ISBN through search and persists mapping", function()
            doc_props = { identifiers = "ISBN:9780141439518" }
            Api.search_results = { { uuid = "uuid-2", title = "T", author = "A" } }
            Api.book_state = { registered = true, status = "read", percentage = 100 }

            plugin:onReaderReady()

            assert.are.same({ "9780141439518" }, Api.calls.searchByISBN)
            assert.are.equal("uuid-2", Config.getBookMapping("isbn:9780141439518"))
            assert.are.same({ "uuid-2" }, Api.calls.getBookState)
            assert.are.equal("uuid-2", Sync.calls[1].book_id)
        end)

        it("falls back to local id when ISBN search finds nothing", function()
            doc_props = { identifiers = "ISBN:9780141439518" }
            Api.search_results = nil
            Api.search_error = "No books found for ISBN"
            Api.book_state = nil
            Api.book_state_error = "Login failed"

            plugin:onReaderReady()

            assert.are.same({ "isbn:9780141439518" }, Api.calls.getBookState)
            assert.are.equal("isbn:9780141439518", Sync.calls[1].book_id)
        end)

        it("does nothing without a book identifier", function()
            doc_props = {}
            plugin:onReaderReady()
            assert.are.equal(0, #Sync.calls)
            assert.are.equal(0, #UIManager.shown)
            assert.are.equal(0, #Api.calls.getBookState)
        end)
    end)

    describe("onCloseDocument", function()
        it("queues percentage and page count with resolved UUID", function()
            doc_props = { identifiers = "ISBN:9780141439518" }
            Config.setBookMapping("isbn:9780141439518", "uuid-1")
            current_page, total_pages = 75, 300

            plugin:onCloseDocument()

            assert.are.equal(1, #Sync.calls)
            assert.are.equal("close", Sync.calls[1].type)
            assert.are.equal("uuid-1", Sync.calls[1].book_id)
            assert.are.equal(25, Sync.calls[1].percentage)
            assert.are.equal(300, Sync.calls[1].page_count)
        end)

        it("resolves ISBN before closing when mapping is not cached", function()
            doc_props = { identifiers = "ISBN:9780141439518" }
            Api.search_results = { { uuid = "uuid-9" } }
            current_page, total_pages = 10, 100

            plugin:onCloseDocument()

            assert.are.equal("uuid-9", Config.getBookMapping("isbn:9780141439518"))
            assert.are.equal("uuid-9", Sync.calls[1].book_id)
            assert.are.equal(10, Sync.calls[1].percentage)
        end)

        it("uses title+author hash when no ISBN is available", function()
            doc_props = { title = "Dune", authors = "Frank Herbert" }
            current_page, total_pages = 50, 100
            plugin:onCloseDocument()
            assert.truthy(Sync.calls[1].book_id:match("^hash:"))
        end)
    end)

    describe("showCredentialsDialog", function()
        local function dialog()
            return plugin.credentials_dialog
        end

        it("builds a real MultiInputDialog with email and password fields", function()
            Config.setCredentials("old@example.com", "oldpass")
            plugin:showCredentialsDialog()

            local d = dialog()
            assert.are.equal("StoryGraph Credentials", d.title)
            assert.are.equal(2, #d.fields)
            assert.are.equal("old@example.com", d.fields[1].text)
            assert.are.equal("oldpass", d.fields[2].text)
            assert.are.equal("password", d.fields[2].text_type)
            assert.are.same({ "Cancel", "Save & Test" }, { d.buttons[1][1].text, d.buttons[1][2].text })
            assert.is_true(d.buttons[1][2].is_enter_default)
            assert.is_true(d.keyboard_shown)
            assert.are.equal(d, UIManager.shown[1])
        end)

        it("saves credentials and reports successful login", function()
            Api.login_result = true
            plugin:showCredentialsDialog()
            local d = dialog()
            d.fields[1].text = "new@example.com"
            d.fields[2].text = "newpass"

            d.buttons[1][2].callback()

            local creds = Config.getCredentials()
            assert.are.equal("new@example.com", creds.email)
            assert.are.equal("newpass", creds.password)
            assert.are.equal(1, Api.calls.login)
            assert.are.equal(1, #UIManager.shown)
            assert.are.equal("Credentials saved and verified", UIManager.shown[1].text)
        end)

        it("reports login failure after saving credentials", function()
            Api.login_result = false
            Api.login_error = "Cloudflare error 1020 — HTTP 403"
            plugin:showCredentialsDialog()
            local d = dialog()
            d.fields[1].text = "new@example.com"
            d.fields[2].text = "newpass"

            d.buttons[1][2].callback()

            local creds = Config.getCredentials()
            assert.are.equal("new@example.com", creds.email)
            assert.are.equal("newpass", creds.password)
            assert.are.equal("Login failed: Cloudflare error 1020 — HTTP 403", UIManager.shown[1].text)
        end)

        it("cancel closes the dialog without saving", function()
            Config.setCredentials("old@example.com", "oldpass")
            plugin:showCredentialsDialog()
            local d = dialog()
            d.fields[1].text = "changed@example.com"
            d.buttons[1][1].callback()
            assert.are.equal("old@example.com", Config.getCredentials().email)
            assert.are.equal(0, #UIManager.shown)
        end)
    end)

    describe("checkLoginStatus", function()
        it("reports not configured", function()
            Api.login_status = { configured = false, logged_in = false }
            plugin:checkLoginStatus()
            assert.are.equal(
                "StoryGraph Login:\n\nCredentials: Not configured\nLogged in: No",
                UIManager.shown[1].text)
        end)

        it("reports configured and logged in", function()
            Api.login_status = { configured = true, logged_in = true }
            plugin:checkLoginStatus()
            assert.are.equal(
                "StoryGraph Login:\n\nCredentials: Configured\nLogged in: Yes",
                UIManager.shown[1].text)
        end)

        it("reports configured but logged out", function()
            Api.login_status = { configured = true, logged_in = false }
            plugin:checkLoginStatus()
            assert.are.equal(
                "StoryGraph Login:\n\nCredentials: Configured\nLogged in: No",
                UIManager.shown[1].text)
        end)

        it("reports verification error", function()
            Api.login_status = nil
            Api.login_status_error = "HTTP 500"
            plugin:checkLoginStatus()
            assert.are.equal(
                "StoryGraph Login:\n\nCould not verify login status: HTTP 500",
                UIManager.shown[1].text)
        end)
    end)

    describe("addToMainMenu", function()
        local function get_menu()
            local menu_items = {}
            plugin:addToMainMenu(menu_items)
            return menu_items
        end

        it("defines the four user actions", function()
            local menu = get_menu()
            assert.are.equal("StoryGraph sync", menu.storygraph.text)
            local labels = {}
            for _, item in ipairs(menu.storygraph.sub_item_table) do
                table.insert(labels, item.text)
            end
            assert.are.same({
                "Configure credentials",
                "Sync now",
                "Check login status",
                "Clear sync queue",
            }, labels)
        end)

        it("clear queue action clears and shows confirmation", function()
            local menu = get_menu()
            menu.storygraph.sub_item_table[4].callback()
            assert.are.equal("clearQueue", Sync.calls[1].type)
            assert.are.equal("Sync queue cleared", UIManager.shown[1].text)
        end)

        it("sync now action reports success and failure", function()
            local menu = get_menu()
            Sync.process_result = true
            menu.storygraph.sub_item_table[2].callback()
            assert.are.equal("Sync successful", UIManager.shown[1].text)

            UIManager.shown = {}
            Sync.process_result = false
            Sync.process_error = "network down"
            menu.storygraph.sub_item_table[2].callback()
            assert.are.equal("Sync failed: network down", UIManager.shown[1].text)
        end)

        it("check login action invokes status check", function()
            Api.login_status = { configured = true, logged_in = true }
            local menu = get_menu()
            menu.storygraph.sub_item_table[3].callback()
            assert.are.equal(1, Api.calls.getLoginStatus)
            assert.truthy(UIManager.shown[1].text:find("Logged in: Yes", 1, true))
        end)
    end)

    describe("test interface", function()
        it("exposes and mutates plugin state for HttpInspector", function()
            Config.setCredentials("a@b.com", "pw")
            Config.setSessionCookies({ _storygraph_session = "sess" })
            Config.setCsrfToken("csrf")
            Sync.queue = { { book_id = "b1", action_type = "status" } }

            local state = plugin:testGetState()
            assert.are.equal("a@b.com", state.credentials.email)
            assert.are.equal("sess", state.session_cookies._storygraph_session)
            assert.are.equal("csrf", state.csrf_token)
            assert.are.equal(1, #state.queue)

            plugin:testSetCredentials("x@y.com", "np")
            assert.are.equal("x@y.com", Config.getCredentials().email)

            plugin:testSetSyncState("book-1", "read", 100)
            local sync_state = plugin:testGetSyncState("book-1")
            assert.are.equal("read", sync_state.status)
            assert.are.equal(100, sync_state.percentage)

            plugin:testSimulateBookOpen("book-1")
            plugin:testSimulateBookClose("book-1", 50, 100)
            assert.are.equal("open", Sync.calls[1].type)
            assert.are.equal("close", Sync.calls[2].type)

            assert.is_true(plugin:testManualSync())
            plugin:testClearQueue()
            assert.are.equal("clearQueue", Sync.calls[#Sync.calls].type)

            plugin:testClearSession()
            assert.are.same({}, Config.getSessionCookies())
            assert.are.equal("", Config.getCsrfToken())
        end)
    end)
end)
