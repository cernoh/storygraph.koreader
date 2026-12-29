require("spec_helper")

local function make_transport(handler)
    local calls = {}
    local function request(opts)
        local body = nil
        if opts.source then
            local chunks = {}
            while true do
                local chunk = opts.source()
                if not chunk then break end
                table.insert(chunks, chunk)
            end
            body = table.concat(chunks)
        end
        local record = {
            url = opts.url,
            method = opts.method or "GET",
            headers = opts.headers or {},
            body = body,
        }
        table.insert(calls, record)
        local response_body, code, headers = handler(record)
        if opts.sink and response_body then
            opts.sink(response_body)
        end
        return 1, code, headers or {}
    end
    return request, calls
end

local function login_page(csrf)
    return '<html><head><meta name="csrf-token" content="' .. csrf .. '"></head></html>'
end

local function login_route(calls, csrf_login, csrf_session, cookies)
    calls.get_login = {
        "<html><head><meta name=\"csrf-token\" content=\"" .. csrf_login .. "\"></head></html>", 200, {},
    }
    calls.post_login = {
        "", 303, { ["set-cookie"] = cookies or ("_storygraph_session=sess1; path=/; HttpOnly, "
            .. "remember_user_token=rem1; path=/; Expires=Wed, 21 Oct 2037 07:28:00 GMT") },
    }
    calls.home = {
        login_page(csrf_session), 200, {},
    }
end

describe("Api HTTP client", function()
    local helper, Api, Config

    before_each(function()
        helper = require("spec_helper")
        helper.reset()
        Config = require("config")
        Api = require("api")
    end)

    describe("login", function()
        it("rejects missing or empty credentials without making requests", function()
            local request, calls = make_transport(function()
                error("should not send request")
            end)
            helper.https.request = request

            local ok, err = Api.login()
            assert.is_false(ok)
            assert.are.equal("No credentials configured", err)

            Config.setCredentials("user@example.com", "secret")
            Config.setCredentials("user@example.com", "")
            ok, err = Api.login()
            assert.is_false(ok)
            assert.are.equal("No credentials configured", err)
            assert.are.equal(0, #calls)
        end)

        it("performs the full CSRF, login, cookie and home-page flow", function()
            Config.setCredentials("user+tag@example.com", "p@ss word/1")
            local routes = {}
            local request, calls = make_transport(function(record)
                if record.url == "https://app.thestorygraph.com/users/sign_in" and record.method == "GET" then
                    return routes.get_login[1], routes.get_login[2], routes.get_login[3]
                elseif record.url == "https://app.thestorygraph.com/users/sign_in" and record.method == "POST" then
                    return routes.post_login[1], routes.post_login[2], routes.post_login[3]
                elseif record.url == "https://app.thestorygraph.com/" then
                    return routes.home[1], routes.home[2], routes.home[3]
                end
                error("unexpected request " .. record.method .. " " .. record.url)
            end)
            login_route(routes, "login+csrf/token", "session+csrf")
            helper.https.request = request

            local ok, err = Api.login()
            assert.is_true(ok, err)
            assert.are.equal(3, #calls)

            assert.are.equal("GET", calls[1].method)
            assert.are.equal("https://app.thestorygraph.com/users/sign_in", calls[1].url)
            assert.are.equal("", calls[1].headers["Cookie"])
            assert.are.equal("KOReader/StoryGraph Plugin", calls[1].headers["User-Agent"])

            assert.are.equal("POST", calls[2].method)
            assert.are.equal("https://app.thestorygraph.com/users/sign_in", calls[2].url)
            assert.are.equal(
                "authenticity_token=login%2Bcsrf%2Ftoken&user[email]=user%2Btag%40example.com"
                    .. "&user[password]=p%40ss%20word%2F1&user[remember_me]=1&return_to=",
                calls[2].body)
            assert.are.equal(#calls[2].body, calls[2].headers["Content-Length"])
            assert.are.equal("application/x-www-form-urlencoded; charset=UTF-8", calls[2].headers["Content-Type"])
            assert.are.equal("https://app.thestorygraph.com", calls[2].headers["Origin"])
            assert.are.equal("https://app.thestorygraph.com", calls[2].headers["Referer"])
            assert.is_nil(calls[2].headers["x-csrf-token"])
            assert.is_nil(calls[2].headers["x-requested-with"])

            assert.are.equal("GET", calls[3].method)
            assert.are.equal("https://app.thestorygraph.com/", calls[3].url)
            assert.truthy(calls[3].headers["Cookie"]:find("_storygraph_session=sess1", 1, true))
            assert.truthy(calls[3].headers["Cookie"]:find("remember_user_token=rem1", 1, true))

            local cookies = Config.getSessionCookies()
            assert.are.equal("sess1", cookies["_storygraph_session"])
            assert.are.equal("rem1", cookies["remember_user_token"])
            assert.are.equal("session+csrf", Config.getCsrfToken())
        end)

        it("reports missing CSRF token on login page", function()
            Config.setCredentials("user@example.com", "secret")
            local request, calls = make_transport(function()
                return "<html><body>No token</body></html>", 200, {}
            end)
            helper.https.request = request
            local ok, err = Api.login()
            assert.is_false(ok)
            assert.are.equal("Could not extract CSRF token", err)
            assert.are.equal(1, #calls)
        end)

        it("reports Cloudflare details from a failed login page load", function()
            Config.setCredentials("user@example.com", "secret")
            local request = make_transport(function()
                return '<title>Attention Required! | Cloudflare</title><div>Error 1020</div>', 403,
                    { ["cf-ray"] = "abc123-ORD" }
            end)
            helper.https.request = request
            local ok, err = Api.login()
            assert.is_false(ok)
            assert.truthy(err:find("Login page load failed", 1, true))
            assert.truthy(err:find("Cloudflare error 1020", 1, true))
            assert.truthy(err:find("ray abc123-ORD", 1, true))
            assert.truthy(err:find("HTTP 403", 1, true))
        end)

        it("reports failed login POST status", function()
            Config.setCredentials("user@example.com", "secret")
            local request = make_transport(function(record)
                if record.method == "GET" then
                    return login_page("login-csrf"), 200, {}
                end
                return "Invalid email or password", 422, {}
            end)
            helper.https.request = request
            local ok, err = Api.login()
            assert.is_false(ok)
            assert.truthy(err:find("Login failed", 1, true))
            assert.truthy(err:find("HTTP 422", 1, true))
            assert.are.same({}, Config.getSessionCookies())
        end)

        it("fails when login response has no session cookie", function()
            Config.setCredentials("user@example.com", "secret")
            local request = make_transport(function(record)
                if record.method == "GET" then
                    return login_page("login-csrf"), 200, {}
                end
                return "", 200, { ["set-cookie"] = "remember_user_token=only-remember; path=/" }
            end)
            helper.https.request = request
            local ok, err = Api.login()
            assert.is_false(ok)
            assert.are.equal("Login failed: no session cookie", err)
        end)
    end)

    describe("updateStatus", function()
        it("sends exact URL, headers and body", function()
            Config.setSessionCookies({
                _storygraph_session = "sess1",
                remember_user_token = "rem1",
            })
            Config.setCsrfToken("token+1")
            local request, calls = make_transport(function(record)
                assert.are.equal("https://app.thestorygraph.com/update-status.js?book_id=8e4dc319-7f90-41c0-bfa6-030a1c969026&status=currently-reading", record.url)
                assert.are.equal("POST", record.method)
                assert.are.equal("token+1", record.headers["x-csrf-token"])
                assert.are.equal("XMLHttpRequest", record.headers["x-requested-with"])
                assert.are.equal("application/x-www-form-urlencoded; charset=UTF-8", record.headers["Content-Type"])
                assert.are.equal("https://app.thestorygraph.com", record.headers["Origin"])
                assert.are.equal("https://app.thestorygraph.com", record.headers["Referer"])
                assert.truthy(record.headers["Cookie"]:find("_storygraph_session=sess1", 1, true))
                assert.truthy(record.headers["Cookie"]:find("remember_user_token=rem1", 1, true))
                assert.are.equal("authenticity_token=token%2B1", record.body)
                return "$('.status').html('ok');", 200, {}
            end)
            helper.https.request = request

            local ok, err = Api.updateStatus("8e4dc319-7f90-41c0-bfa6-030a1c969026", "currently-reading")
            assert.is_true(ok, err)
            assert.are.equal(1, #calls)
        end)

        it("returns formatted error on failure", function()
            Config.setSessionCookies({ _storygraph_session = "sess1" })
            Config.setCsrfToken("token")
            helper.https.request = make_transport(function()
                return "Forbidden", 403, { ["cf-ray"] = "ray-no" }
            end)
            local ok, err = Api.updateStatus("uuid", "read")
            assert.is_false(ok)
            assert.truthy(err:find("Status update failed", 1, true))
            assert.truthy(err:find("HTTP 403", 1, true))
        end)

        it("re-logs in once and retries after 401", function()
            Config.setCredentials("user@example.com", "secret")
            Config.setSessionCookies({ _storygraph_session = "old" })
            Config.setCsrfToken("old-token")
            local routes = {}
            local update_attempts = 0
            local request, calls = make_transport(function(record)
                if record.url:find("/update-status.js", 1, true) then
                    update_attempts = update_attempts + 1
                    if update_attempts == 1 then
                        assert.are.equal("old-token", record.headers["x-csrf-token"])
                        assert.are.equal("old", record.headers["Cookie"]:match("_storygraph_session=([^;]+)"))
                        return "Unauthorized", 401, {}
                    end
                    assert.are.equal("new-csrf", record.headers["x-csrf-token"])
                    assert.are.equal("new-sess", record.headers["Cookie"]:match("_storygraph_session=([^;]+)"))
                    assert.are.equal("authenticity_token=new-csrf", record.body)
                    return "ok", 200, {}
                elseif record.url:find("/users/sign_in", 1, true) and record.method == "GET" then
                    return routes.get_login[1], routes.get_login[2], routes.get_login[3]
                elseif record.url:find("/users/sign_in", 1, true) and record.method == "POST" then
                    return routes.post_login[1], routes.post_login[2], routes.post_login[3]
                elseif record.url == "https://app.thestorygraph.com/" then
                    return routes.home[1], routes.home[2], routes.home[3]
                end
                error("unexpected request " .. record.method .. " " .. record.url)
            end)
            login_route(routes, "login-csrf", "new-csrf",
                "_storygraph_session=new-sess; path=/, remember_user_token=new-rem; path=/")
            helper.https.request = request

            local ok, err = Api.updateStatus("uuid", "read")
            assert.is_true(ok, err)
            assert.are.equal(2, update_attempts)
            assert.are.equal(5, #calls)
            assert.are.equal("new-sess", Config.getSessionCookies()._storygraph_session)
        end)

        it("returns original failure when re-login fails", function()
            Config.setCredentials("user@example.com", "secret")
            Config.setSessionCookies({ _storygraph_session = "old" })
            Config.setCsrfToken("old-token")
            local request, calls = make_transport(function(record)
                if record.url:find("/update-status.js", 1, true) then
                    return "Forbidden", 403, {}
                end
                return "Cloudflare error 1020", 403, { ["cf-ray"] = "ray1" }
            end)
            helper.https.request = request
            local ok, err = Api.updateStatus("uuid", "read")
            assert.is_false(ok)
            assert.truthy(err:find("Status update failed", 1, true))
            assert.truthy(err:find("HTTP 403", 1, true))
            assert.are.equal(2, #calls)
        end)
    end)

    describe("updateProgress", function()
        it("sends exact form body including authenticity token", function()
            Config.setSessionCookies({ _storygraph_session = "sess1" })
            Config.setCsrfToken("csrf+2")
            local request, calls = make_transport(function(record)
                assert.are.equal("https://app.thestorygraph.com/update-progress", record.url)
                assert.are.equal("POST", record.method)
                assert.are.equal("csrf+2", record.headers["x-csrf-token"])
                assert.are.equal("XMLHttpRequest", record.headers["x-requested-with"])
                assert.are.equal(
                    "read_status[progress_number]=95&read_status[progress_type]=percentage"
                        .. "&read_status[book_num_of_pages]=320&read_status[last_reached_percent]=40"
                        .. "&book_id=uuid-1&on_book_page=true&commit=Save"
                        .. "&authenticity_token=csrf%2B2",
                    record.body)
                return "$('.progress').html('ok');", 200, {}
            end)
            helper.https.request = request

            local ok, err = Api.updateProgress("uuid-1", 95, 320, 40)
            assert.is_true(ok, err)
            assert.are.equal(1, #calls)
        end)

        it("defaults last_reached_percent to zero", function()
            Config.setSessionCookies({ _storygraph_session = "sess1" })
            Config.setCsrfToken("csrf")
            local request = make_transport(function(record)
                assert.truthy(record.body:find("read_status[last_reached_percent]=0", 1, true))
                return "ok", 200, {}
            end)
            helper.https.request = request
            local ok = Api.updateProgress("uuid-1", 50, 200, nil)
            assert.is_true(ok)
        end)

        it("returns formatted error on HTTP failure", function()
            Config.setSessionCookies({ _storygraph_session = "sess1" })
            Config.setCsrfToken("csrf")
            helper.https.request = make_transport(function()
                return "server error", 500, {}
            end)
            local ok, err = Api.updateProgress("uuid-1", 50, 200, 0)
            assert.is_false(ok)
            assert.truthy(err:find("Progress update failed", 1, true))
            assert.truthy(err:find("HTTP 500", 1, true))
        end)
    end)

    describe("getBookState", function()
        it("logs in first when no session cookie exists and fetches encoded book id", function()
            Config.setCredentials("user@example.com", "secret")
            local routes = {}
            local request, calls = make_transport(function(record)
                if record.url:find("/users/sign_in", 1, true) and record.method == "GET" then
                    return routes.get_login[1], routes.get_login[2], routes.get_login[3]
                elseif record.url:find("/users/sign_in", 1, true) and record.method == "POST" then
                    return routes.post_login[1], routes.post_login[2], routes.post_login[3]
                elseif record.url == "https://app.thestorygraph.com/" then
                    return routes.home[1], routes.home[2], routes.home[3]
                elseif record.url == "https://app.thestorygraph.com/books/isbn%3A9780141439518" then
                    assert.truthy(record.headers["Cookie"]:find("_storygraph_session=sess1", 1, true))
                    return '<div data-current-status="read"></div><input name="read_status[progress_number]" value="100" />', 200, {}
                end
                error("unexpected request " .. record.method .. " " .. record.url)
            end)
            login_route(routes, "login-csrf", "session-csrf")
            helper.https.request = request

            local state, err = Api.getBookState("isbn:9780141439518")
            assert.is_nil(err)
            assert.are.equal(true, state.registered)
            assert.are.equal("read", state.status)
            assert.are.equal(100, state.percentage)
            assert.are.equal(4, #calls)
        end)

        it("re-logs in and retries after 401", function()
            Config.setCredentials("user@example.com", "secret")
            Config.setSessionCookies({ _storygraph_session = "expired" })
            Config.setCsrfToken("old")
            local routes = {}
            local book_attempts = 0
            local request = make_transport(function(record)
                if record.url:find("/books/uuid-1", 1, true) then
                    book_attempts = book_attempts + 1
                    if book_attempts == 1 then
                        return "Unauthorized", 401, {}
                    end
                    return '<div data-current-status="currently-reading"></div>', 200, {}
                elseif record.url:find("/users/sign_in", 1, true) and record.method == "GET" then
                    return routes.get_login[1], routes.get_login[2], routes.get_login[3]
                elseif record.url:find("/users/sign_in", 1, true) and record.method == "POST" then
                    return routes.post_login[1], routes.post_login[2], routes.post_login[3]
                elseif record.url == "https://app.thestorygraph.com/" then
                    return routes.home[1], routes.home[2], routes.home[3]
                end
                error("unexpected request " .. record.method .. " " .. record.url)
            end)
            login_route(routes, "login-csrf", "session-csrf")
            helper.https.request = request

            local state, err = Api.getBookState("uuid-1")
            assert.is_nil(err)
            assert.are.equal("currently-reading", state.status)
            assert.are.equal(2, book_attempts)
        end)

        it("returns error when unauthenticated and re-login fails", function()
            Config.setCredentials("user@example.com", "secret")
            Config.setSessionCookies({ _storygraph_session = "expired" })
            helper.https.request = make_transport(function(record)
                if record.url:find("/books/", 1, true) then
                    return "Unauthorized", 401, {}
                end
                return "Forbidden", 403, {}
            end)
            local state, err = Api.getBookState("uuid-1")
            assert.is_nil(state)
            assert.truthy(err:find("Login page load failed", 1, true))
        end)

        it("returns formatted error for non-200 response", function()
            Config.setSessionCookies({ _storygraph_session = "sess1" })
            helper.https.request = make_transport(function()
                return "Not found", 404, {}
            end)
            local state, err = Api.getBookState("uuid-1")
            assert.is_nil(state)
            assert.truthy(err:find("Book state lookup failed", 1, true))
            assert.truthy(err:find("HTTP 404", 1, true))
        end)
    end)

    describe("searchByISBN", function()
        local html_results = [[
            <a href="/books/8e4dc319-7f90-41c0-bfa6-030a1c969026">
              <h1>Test Book by Test Author</h1>
            </a>
        ]]

        it("logs in first, then searches with the session cookie", function()
            Config.setCredentials("user@example.com", "secret")
            local routes = {}
            local request, calls = make_transport(function(record)
                if record.url:find("/users/sign_in", 1, true) and record.method == "GET" then
                    return routes.get_login[1], routes.get_login[2], routes.get_login[3]
                elseif record.url:find("/users/sign_in", 1, true) and record.method == "POST" then
                    return routes.post_login[1], routes.post_login[2], routes.post_login[3]
                elseif record.url == "https://app.thestorygraph.com/" then
                    return routes.home[1], routes.home[2], routes.home[3]
                elseif record.url == "https://app.thestorygraph.com/search?search_term=9780141439518&button=" then
                    assert.truthy(record.headers["Cookie"]:find("_storygraph_session=sess1", 1, true))
                    return html_results, 200, {}
                end
                error("unexpected request " .. record.method .. " " .. record.url)
            end)
            login_route(routes, "login-csrf", "session-csrf")
            helper.https.request = request

            local books, err = Api.searchByISBN("9780141439518")
            assert.is_nil(err)
            assert.are.equal(1, #books)
            assert.are.equal("8e4dc319-7f90-41c0-bfa6-030a1c969026", books[1].uuid)
            assert.are.equal("Test Book", books[1].title)
            assert.are.equal("Test Author", books[1].author)
            assert.are.equal(4, #calls)
        end)

        it("re-logs in and retries after 401", function()
            Config.setCredentials("user@example.com", "secret")
            Config.setSessionCookies({ _storygraph_session = "expired" })
            local routes = {}
            local search_attempts = 0
            local request = make_transport(function(record)
                if record.url:find("/search", 1, true) then
                    search_attempts = search_attempts + 1
                    if search_attempts == 1 then
                        return "Unauthorized", 401, {}
                    end
                    return html_results, 200, {}
                elseif record.url:find("/users/sign_in", 1, true) and record.method == "GET" then
                    return routes.get_login[1], routes.get_login[2], routes.get_login[3]
                elseif record.url:find("/users/sign_in", 1, true) and record.method == "POST" then
                    return routes.post_login[1], routes.post_login[2], routes.post_login[3]
                elseif record.url == "https://app.thestorygraph.com/" then
                    return routes.home[1], routes.home[2], routes.home[3]
                end
                error("unexpected request " .. record.method .. " " .. record.url)
            end)
            login_route(routes, "login-csrf", "session-csrf")
            helper.https.request = request

            local books, err = Api.searchByISBN("9780141439518")
            assert.is_nil(err)
            assert.are.equal(1, #books)
            assert.are.equal(2, search_attempts)
        end)

        it("returns localized error when no books match", function()
            Config.setSessionCookies({ _storygraph_session = "sess1" })
            helper.https.request = make_transport(function()
                return "<html><body>No results</body></html>", 200, {}
            end)
            local books, err = Api.searchByISBN("0000000000")
            assert.is_nil(books)
            assert.are.equal("No books found for ISBN", err)
        end)

        it("returns login error without HTTP request when unconfigured", function()
            local request, calls = make_transport(function()
                error("should not request")
            end)
            helper.https.request = request
            local books, err = Api.searchByISBN("9780141439518")
            assert.is_nil(books)
            assert.are.equal("No credentials configured", err)
            assert.are.equal(0, #calls)
        end)
    end)

    describe("getLoginStatus", function()
        it("reports unconfigured without requests", function()
            local request, calls = make_transport(function()
                error("should not request")
            end)
            helper.https.request = request
            local status, err = Api.getLoginStatus()
            assert.is_nil(err)
            assert.are.equal(false, status.configured)
            assert.are.equal(false, status.logged_in)
            assert.are.equal(0, #calls)
        end)

        it("reports configured but logged out when no session cookie exists", function()
            Config.setCredentials("user@example.com", "secret")
            local request, calls = make_transport(function()
                error("should not request")
            end)
            helper.https.request = request
            local status, err = Api.getLoginStatus()
            assert.is_nil(err)
            assert.are.equal(true, status.configured)
            assert.are.equal(false, status.logged_in)
            assert.are.equal(0, #calls)
        end)

        it("checks home page with session cookie and detects logged in", function()
            Config.setCredentials("user@example.com", "secret")
            Config.setSessionCookies({ _storygraph_session = "sess1" })
            local request = make_transport(function(record)
                assert.are.equal("https://app.thestorygraph.com/", record.url)
                assert.are.equal("_storygraph_session=sess1", record.headers["Cookie"])
                return '<a href="/users/sign_out">Sign out</a>', 200, {}
            end)
            helper.https.request = request
            local status, err = Api.getLoginStatus()
            assert.is_nil(err)
            assert.are.equal(true, status.configured)
            assert.are.equal(true, status.logged_in)
        end)

        it("detects logged out home page", function()
            Config.setCredentials("user@example.com", "secret")
            Config.setSessionCookies({ _storygraph_session = "sess1" })
            helper.https.request = make_transport(function()
                return '<a href="/users/sign_in">Sign in</a>', 200, {}
            end)
            local status = Api.getLoginStatus()
            assert.are.equal(true, status.configured)
            assert.are.equal(false, status.logged_in)
        end)

        it("treats 403/401 as logged out", function()
            Config.setCredentials("user@example.com", "secret")
            Config.setSessionCookies({ _storygraph_session = "sess1" })
            helper.https.request = make_transport(function()
                return "Forbidden", 403, {}
            end)
            local status = Api.getLoginStatus()
            assert.are.equal(true, status.configured)
            assert.are.equal(false, status.logged_in)
        end)

        it("returns error for HTTP 500", function()
            Config.setCredentials("user@example.com", "secret")
            Config.setSessionCookies({ _storygraph_session = "sess1" })
            helper.https.request = make_transport(function()
                return "Internal error", 500, {}
            end)
            local status, err = Api.getLoginStatus()
            assert.is_nil(status)
            assert.truthy(err:find("Login state lookup failed", 1, true))
            assert.truthy(err:find("HTTP 500", 1, true))
        end)
    end)
end)
