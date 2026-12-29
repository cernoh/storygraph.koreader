require("spec_helper")

describe("Api pure helpers", function()
    local Api

    before_each(function()
        package.loaded["api"] = nil
        Api = require("api")
    end)

    describe("_urlencode", function()
        it("passes through alphanumeric strings", function()
            assert.are.equal("hello", Api._urlencode("hello"))
        end)

        it("encodes spaces as %20", function()
            assert.are.equal("hello%20world", Api._urlencode("hello world"))
        end)

        it("encodes special characters", function()
            assert.are.equal("%40%23%24", Api._urlencode("@#$"))
        end)

        it("preserves unreserved characters", function()
            assert.are.equal("a-b.c_d~e", Api._urlencode("a-b.c_d~e"))
        end)

        it("handles nil input", function()
            assert.is_nil(Api._urlencode(nil))
        end)

        it("converts newlines to CRLF before encoding", function()
            local result = Api._urlencode("a\nb")
            assert.are.equal("a%0D%0Ab", result)
        end)

        it("encodes square brackets", function()
            local result = Api._urlencode("user[email]")
            assert.are.equal("user%5Bemail%5D", result)
        end)
    end)

    describe("_extractCsrfToken", function()
        it("extracts token from meta tag", function()
            local html = '<meta name="csrf-token" content="abc123xyz">'
            local token = Api._extractCsrfToken(html)
            assert.are.equal("abc123xyz", token)
        end)

        it("returns nil when no meta tag present", function()
            local html = "<html><body>No token here</body></html>"
            local token = Api._extractCsrfToken(html)
            assert.is_nil(token)
        end)

        it("handles multiple meta tags", function()
            local html = [[
                <meta name="viewport" content="width=device-width">
                <meta name="csrf-token" content="token456">
                <meta name="description" content="test">
            ]]
            local token = Api._extractCsrfToken(html)
            assert.are.equal("token456", token)
        end)

        it("supports content before name and single quotes", function()
            local html = [[
                <meta content='single-token' name='csrf-token' />
            ]]
            assert.are.equal("single-token", Api._extractCsrfToken(html))
        end)

        it("supports multi-line meta tags", function()
            local html = [[
                <meta
                    name="csrf-token"
                    content="multiline-token">
            ]]
            assert.are.equal("multiline-token", Api._extractCsrfToken(html))
        end)

        it("returns nil for nil input", function()
            assert.is_nil(Api._extractCsrfToken(nil))
        end)
    end)

    describe("_parseCookies", function()
        it("parses Set-Cookie headers", function()
            local headers = {
                ["set-cookie"] = "_storygraph_session=abc123; path=/; HttpOnly",
            }
            local cookies = Api._parseCookies(headers)
            assert.are.equal("abc123", cookies["_storygraph_session"])
        end)

        it("parses multiple cookies joined with commas but not Expires commas", function()
            local headers = {
                ["set-cookie"] = "_storygraph_session=abc123; path=/; HttpOnly, "
                    .. "remember_user_token=xyz789; path=/; Expires=Wed, 21 Oct 2037 07:28:00 GMT",
            }
            local cookies = Api._parseCookies(headers)
            assert.are.equal("abc123", cookies["_storygraph_session"])
            assert.are.equal("xyz789", cookies["remember_user_token"])
        end)

        it("parses cookies with equals signs in their values", function()
            local headers = {
                ["set-cookie"] = "remember_user_token=abc=def==; path=/",
            }
            local cookies = Api._parseCookies(headers)
            assert.are.equal("abc=def==", cookies["remember_user_token"])
        end)

        it("is case-insensitive on the header name", function()
            local headers = {
                ["Set-Cookie"] = "_storygraph_session=abc123; path=/",
            }
            local cookies = Api._parseCookies(headers)
            assert.are.equal("abc123", cookies["_storygraph_session"])
        end)

        it("returns empty table for no cookies", function()
            local headers = {}
            local cookies = Api._parseCookies(headers)
            assert.are.same({}, cookies)
        end)
    end)

    describe("_buildCookieHeader", function()
        it("builds header from single cookie", function()
            local cookies = { _storygraph_session = "abc123" }
            local header = Api._buildCookieHeader(cookies)
            assert.are.equal("_storygraph_session=abc123", header)
        end)

        it("builds header from multiple cookies", function()
            local cookies = {
                _storygraph_session = "abc",
                remember_user_token = "xyz",
            }
            local header = Api._buildCookieHeader(cookies)
            -- Order may vary, so check both are present
            assert.truthy(header:find("_storygraph_session=abc"))
            assert.truthy(header:find("remember_user_token=xyz"))
            assert.truthy(header:find("; "))
        end)

        it("returns empty string for no cookies", function()
            local header = Api._buildCookieHeader({})
            assert.are.equal("", header)
        end)
    end)

    describe("_formatHttpError", function()
        it("extracts Cloudflare error code and ray ID from body and headers", function()
            local body = '<title>Attention Required! | Cloudflare</title><div class="cf-error-overview">Error 1020</div>'
            local headers = { ["cf-ray"] = "1234567890abcdef-ORD" }
            local err = Api._formatHttpError("Status update", 403, body, headers)
            assert.truthy(err:find("Status update failed"))
            assert.truthy(err:find("Cloudflare error 1020"))
            assert.truthy(err:find("ray 1234567890abcdef%-ORD"))
            assert.truthy(err:find("HTTP 403"))
        end)

        it("reports ray ID when no error code is found", function()
            local headers = { ["CF-Ray"] = "abcdef1234567890-SFO" }
            local err = Api._formatHttpError("Login", 403, "Forbidden", headers)
            assert.truthy(err:find("Cloudflare blocked request"))
            assert.truthy(err:find("ray abcdef1234567890%-SFO"))
        end)

        it("falls back to HTTP status when no Cloudflare markers present", function()
            local err = Api._formatHttpError("Search", 500, "Internal Server Error", {})
            assert.truthy(err:find("Search failed"))
            assert.truthy(err:find("HTTP 500"))
            assert.is_nil(err:find("Cloudflare"))
        end)
    end)

    describe("_extractBookState", function()
        it("parses registered state with status and percentage", function()
            local html = [[
                <div class="progress-tracker-pane" data-current-status="currently-reading"></div>
                <input name="read_status[progress_number]" value="42" />
            ]]
            local state = Api._extractBookState(html)
            assert.are.equal(true, state.registered)
            assert.are.equal("currently-reading", state.status)
            assert.are.equal(42, state.percentage)
        end)

        it("detects unregistered state when no signals are present", function()
            local html = "<html><body><h1>Book page</h1></body></html>"
            local state = Api._extractBookState(html)
            assert.are.equal(false, state.registered)
            assert.is_nil(state.status)
            assert.is_nil(state.percentage)
        end)

        it("clamps parsed percentage to 100", function()
            local html = [[
                <input name="read_status[progress_number]" value="135" />
            ]]
            local state = Api._extractBookState(html)
            assert.are.equal(100, state.percentage)
        end)

        it("parses data-read-status and last_reached_percent fallback", function()
            local html = [[
                <div data-read-status="read"></div>
                <input name="read_status[last_reached_percent]" value="87" />
            ]]
            local state = Api._extractBookState(html)
            assert.are.equal(true, state.registered)
            assert.are.equal("read", state.status)
            assert.are.equal(87, state.percentage)
        end)

        it("parses form status input and progress tracker marker", function()
            local html = [[
                <input name="read_status[status]" type="hidden" value="currently-reading" />
                <div class="progress-tracker-pane"></div>
            ]]
            local state = Api._extractBookState(html)
            assert.are.equal(true, state.registered)
            assert.are.equal("currently-reading", state.status)
            assert.is_nil(state.percentage)
        end)

        it("ignores unknown status values and treats page as unregistered", function()
            local html = '<div data-current-status="not-a-status"></div>'
            local state = Api._extractBookState(html)
            assert.are.equal(false, state.registered)
            assert.is_nil(state.status)
        end)

        it("returns nil for empty page content", function()
            assert.is_nil(Api._extractBookState(""))
            assert.is_nil(Api._extractBookState(nil))
        end)
    end)

    describe("_extractLoginState", function()
        it("returns true when sign-out markers are present", function()
            local html = '<a href="/users/sign_out" data-method="delete">Sign out</a>'
            assert.is_true(Api._extractLoginState(html))
        end)

        it("returns false when sign-in markers are present", function()
            local html = '<a href="/users/sign_in">Sign in</a>'
            assert.is_false(Api._extractLoginState(html))
        end)

        it("returns nil for unknown page shape", function()
            local html = "<html><body><h1>StoryGraph</h1></body></html>"
            assert.is_nil(Api._extractLoginState(html))
        end)

        it("recognizes Log out and Log in variants", function()
            assert.is_true(Api._extractLoginState("<button>Log out</button>"))
            assert.is_false(Api._extractLoginState("<button>Log in</button>"))
        end)

        it("returns nil for empty or nil content", function()
            assert.is_nil(Api._extractLoginState(""))
            assert.is_nil(Api._extractLoginState(nil))
        end)
    end)

    describe("_extractSearchResults", function()
        it("parses multi-line search result markup", function()
            local html = [[
                <a class="list-option book-list-option"
                   id="search_result_book_8e4dc319-7f90-41c0-bfa6-030a1c969026"
                   href="/books/8e4dc319-7f90-41c0-bfa6-030a1c969026">
                  <h1 class="sr-only">Dune &amp; Messiah by Frank Herbert</h1>
                  <div>cover</div>
                </a>
                <a href="/books/11111111-2222-4333-8444-555555555555">
                  <h1>Another Edition by Someone Else</h1>
                </a>
            ]]
            local books = Api._extractSearchResults(html)
            assert.are.equal(2, #books)
            assert.are.equal("8e4dc319-7f90-41c0-bfa6-030a1c969026", books[1].uuid)
            assert.are.equal("Dune & Messiah", books[1].title)
            assert.are.equal("Frank Herbert", books[1].author)
            assert.are.equal("11111111-2222-4333-8444-555555555555", books[2].uuid)
        end)

        it("deduplicates repeated UUIDs and ignores links without h1", function()
            local html = [[
                <a href="/books/abcdef01-2345-4678-9abc-def012345678">no title here</a>
                <a href="/books/abcdef01-2345-4678-9abc-def012345678"><h1>Book by Author</h1></a>
                <a href="/books/abcdef01-2345-4678-9abc-def012345678"><h1>Book by Author</h1></a>
            ]]
            local books = Api._extractSearchResults(html)
            assert.are.equal(1, #books)
            assert.are.equal("abcdef01-2345-4678-9abc-def012345678", books[1].uuid)
        end)

        it("returns empty list for no matches or empty input", function()
            assert.are.same({}, Api._extractSearchResults("<html></html>"))
            assert.are.same({}, Api._extractSearchResults(""))
            assert.are.same({}, Api._extractSearchResults(nil))
        end)
    end)
end)
