-- api.lua — StoryGraph HTTP client
-- Reverse-engineered endpoints for login, ISBN search, status/progress updates

local http = require("socket.http")
local ltn12 = require("ltn12")
local https = require("ssl.https")
local Config = require("config")
local logger = require("logger")

local Api = {}

local DEFAULT_BASE_URL = "https://app.thestorygraph.com"

local function getBaseUrl()
    return (os.getenv("STORYGRAPH_BASE_URL") or DEFAULT_BASE_URL):gsub("/+$", "")
end

local KNOWN_STATUSES = {
    ["currently-reading"] = true,
    ["read"] = true,
    ["own"] = true,
    ["want-to-read"] = true,
    ["did-not-finish"] = true,
}

-- Helper: URL encode
local function urlencode(str)
    if str then
        str = str:gsub("\r?\n", "\r\n")
        str = str:gsub("([^%w %-%_%.%~])", function(c)
            return string.format("%%%02X", string.byte(c))
        end)
        str = str:gsub(" ", "%%20")
    end
    return str
end

-- Helper: Extract CSRF token from HTML
local function extractCsrfToken(html)
    if not html then
        return nil
    end
    for tag in html:gmatch("<meta[^>]+>") do
        if tag:find('name="csrf-token"', 1, true)
            or tag:find("name='csrf-token'", 1, true) then
            local token = tag:match('content="([^"]+)"') or tag:match("content='([^']+)'")
            if token then
                return token
            end
        end
    end
    return nil
end

-- Helper: Parse cookies from Set-Cookie headers
local function parseCookies(response_headers)
    local cookies = {}
    local function parseSetCookieHeader(value)
        if type(value) == "table" then
            for _, item in ipairs(value) do
                parseSetCookieHeader(item)
            end
            return
        end
        if type(value) ~= "string" then
            return
        end
        -- LuaSocket concatenates repeated headers with ", ". Do not split on
        -- commas inside Expires dates; only split when a new cookie starts.
        local start = 1
        while start <= #value do
            local delim
            local pos = start
            while true do
                local comma = value:find(",", pos, true)
                if not comma then
                    break
                end
                local next_name = value:sub(comma + 1):match("^%s*([%w_%-%.]+)=")
                if next_name then
                    delim = comma
                    break
                end
                pos = comma + 1
            end
            local chunk = value:sub(start, (delim and delim - 1) or #value)
            local name, cookie_value = chunk:match("^%s*([^=;,%s]+)=([^;,]*)")
            if name and cookie_value then
                cookies[name] = cookie_value
            end
            if not delim then
                break
            end
            start = delim + 1
        end
    end
    if response_headers then
        for k, v in pairs(response_headers) do
            if k:lower() == "set-cookie" then
                parseSetCookieHeader(v)
            end
        end
    end
    return cookies
end

-- Helper: Build cookie header string
local function buildCookieHeader(cookies)
    local parts = {}
    for name, value in pairs(cookies) do
        table.insert(parts, name .. "=" .. value)
    end
    return table.concat(parts, "; ")
end

-- Helper: Parse current StoryGraph status/progress from a book page
local function extractBookState(html)
    if not html or html == "" then
        return nil
    end

    local status_patterns = {
        'data%-current%-status="([%w%-]+)"',
        'data%-read%-status="([%w%-]+)"',
        'name="read_status%[status%]"[^>]-value="([%w%-]+)"',
        'status=([%w%-]+)"[^>]-aria%-pressed="true"',
        'status=([%w%-]+)"[^>]-is%-active',
        'status=([%w%-]+)"[^>]-active',
    }

    local status
    for _, pattern in ipairs(status_patterns) do
        local candidate = html:match(pattern)
        if candidate and KNOWN_STATUSES[candidate] then
            status = candidate
            break
        end
    end

    local percentage_patterns = {
        'name="read_status%[progress_number%]"[^>]-value="(%d+)"',
        'name="read_status%[last_reached_percent%]"[^>]-value="(%d+)"',
    }

    local percentage
    for _, pattern in ipairs(percentage_patterns) do
        local candidate = html:match(pattern)
        if candidate then
            percentage = tonumber(candidate)
            break
        end
    end

    if percentage and percentage > 100 then
        percentage = 100
    end

    local registered = status ~= nil
        or percentage ~= nil
        or html:find("progress%-tracker%-pane") ~= nil

    return {
        registered = registered,
        status = status,
        percentage = percentage,
    }
end

-- Helper: Detect whether home page HTML indicates logged-in session
local function extractLoginState(html)
    if not html or html == "" then
        return nil
    end

    if html:find("/users/sign_out", 1, true)
        or html:find("Sign out", 1, true)
        or html:find("Log out", 1, true) then
        return true
    end

    if html:find("/users/sign_in", 1, true)
        or html:find("Sign in", 1, true)
        or html:find("Log in", 1, true) then
        return false
    end

    return nil
end

-- Helper: Decode common HTML entities in search result text
local function decodeHtmlEntities(text)
    if not text then
        return text
    end
    text = text:gsub("&lt;", "<"):gsub("&gt;", ">"):gsub("&quot;", '"')
    text = text:gsub("&#39;", "'"):gsub("&apos;", "'"):gsub("&amp;", "&")
    return text
end

-- Helper: Parse StoryGraph search results from HTML
local function extractSearchResults(html)
    local books = {}
    local seen = {}
    if not html or html == "" then
        return books
    end
    local pos = 1
    while true do
        local open_start, open_end, uuid = html:find('<a[^>]-href="/books/([%x%-]+)"[^>]->', pos)
        if not open_start then
            break
        end
        local close_start, close_end = html:find("</a>", open_end + 1, true)
        if not close_start then
            break
        end
        if not seen[uuid] then
            local anchor = html:sub(open_end + 1, close_start - 1)
            local h1 = anchor:match("<h1[^>]->(.-)</h1>")
            if h1 then
                h1 = h1:gsub("<[^>]->", "")
                h1 = decodeHtmlEntities(h1)
                local title, author = h1:match("^%s*(.-)%s+by%s+(.-)%s*$")
                if title and author and title ~= "" and author ~= "" then
                    seen[uuid] = true
                    table.insert(books, {
                        uuid = uuid,
                        title = title,
                        author = author,
                    })
                end
            end
        end
        pos = close_end + 1
    end
    return books
end

-- Helper: Format HTTP failure, surfacing Cloudflare-specific codes
local function formatHttpError(action, code, body, response_headers)
    local cf_error, cf_ray
    if response_headers then
        for k, v in pairs(response_headers) do
            if k:lower() == "cf-ray" then
                cf_ray = v
                break
            end
        end
    end
    if body then
        cf_error = body:match("Error%s+(%d%d%d%d?)")
            or body:match("error%s+code[%s:]*(%d%d%d%d?)")
            or body:match("cloudflare.-(%d%d%d%d?)")
    end

    local parts = { action .. " failed" }
    if cf_error then
        table.insert(parts, "Cloudflare error " .. cf_error)
    elseif cf_ray then
        table.insert(parts, "Cloudflare blocked request")
    end
    if cf_ray then
        table.insert(parts, "ray " .. cf_ray)
    end
    table.insert(parts, "HTTP " .. tostring(code or "unknown"))

    return table.concat(parts, " — ")
end

-- Helper: HTTP GET request
local function httpGet(url, cookies)
    local response_body = {}
    local headers = {
        ["Cookie"] = buildCookieHeader(cookies or {}),
        ["User-Agent"] = "KOReader/StoryGraph Plugin",
    }

    local client = url:match("^http://") and http or https
    local _, code, response_headers = client.request{
        url = url,
        headers = headers,
        sink = ltn12.sink.table(response_body),
    }

    return table.concat(response_body), code, response_headers
end

-- Helper: HTTP POST request
local function httpPost(url, body, cookies, csrf_token)
    local response_body = {}
    local base_url = getBaseUrl()
    local headers = {
        ["Content-Type"] = "application/x-www-form-urlencoded; charset=UTF-8",
        ["Content-Length"] = #body,
        ["Cookie"] = buildCookieHeader(cookies or {}),
        ["User-Agent"] = "KOReader/StoryGraph Plugin",
        ["Origin"] = base_url,
        ["Referer"] = base_url,
    }

    if csrf_token then
        headers["x-csrf-token"] = csrf_token
        headers["x-requested-with"] = "XMLHttpRequest"
    end

    local client = url:match("^http://") and http or https
    local _, code, response_headers = client.request{
        url = url,
        method = "POST",
        headers = headers,
        source = ltn12.source.string(body),
        sink = ltn12.sink.table(response_body),
    }

    return table.concat(response_body), code, response_headers
end

-- Login to StoryGraph
function Api.login()
    local creds = Config.getCredentials()
    if not creds.email or creds.email == "" or not creds.password or creds.password == "" then
        return false, "No credentials configured"
    end

    local base_url = getBaseUrl()

    -- Step 1: GET login page to get initial CSRF token
    local html, code, headers = httpGet(base_url .. "/users/sign_in")
    if not html or code ~= 200 then
        return false, formatHttpError("Login page load", code, html, headers)
    end

    local csrf_token = extractCsrfToken(html)
    if not csrf_token then
        return false, "Could not extract CSRF token"
    end

    -- Step 2: POST login
    local body = string.format(
        "authenticity_token=%s&user[email]=%s&user[password]=%s&user[remember_me]=1&return_to=",
        urlencode(csrf_token),
        urlencode(creds.email),
        urlencode(creds.password)
    )

    local response, status, post_headers = httpPost(base_url .. "/users/sign_in", body, {})

    if status ~= 303 and status ~= 200 then
        return false, formatHttpError("Login", status, response, post_headers)
    end

    -- Step 3: Extract session cookies
    local cookies = parseCookies(post_headers)
    if not cookies["_storygraph_session"] then
        return false, "Login failed: no session cookie"
    end

    Config.setSessionCookies(cookies)

    -- Step 4: Follow redirect to get new CSRF token
    local home_html, home_code = httpGet(base_url .. "/", cookies)
    if home_html and home_code == 200 then
        local new_csrf = extractCsrfToken(home_html)
        if new_csrf then
            Config.setCsrfToken(new_csrf)
        end
    end

    logger.info("StoryGraph: Login successful")
    return true
end

-- Log in first when no session exists, or re-login after session expiry
local function fetchWithAuth(url, action)
    local cookies = Config.getSessionCookies()
    if not cookies["_storygraph_session"] then
        local ok, err = Api.login()
        if not ok then
            return nil, err
        end
        cookies = Config.getSessionCookies()
    end

    local html, code, headers = httpGet(url, cookies)
    if code == 401 or code == 403 then
        local ok, err = Api.login()
        if ok then
            cookies = Config.getSessionCookies()
            html, code, headers = httpGet(url, cookies)
        else
            logger.warn("StoryGraph: Re-login failed: " .. tostring(err))
        end
    end

    if not html or code ~= 200 then
        return nil, formatHttpError(action, code, html, headers)
    end
    return html
end

-- Search for book by ISBN
function Api.searchByISBN(isbn)
    local url = getBaseUrl() .. "/search?search_term=" .. urlencode(isbn) .. "&button="
    local html, err = fetchWithAuth(url, "Search")
    if not html then
        return nil, err
    end

    local books = extractSearchResults(html)
    if #books == 0 then
        return nil, "No books found for ISBN"
    end

    return books
end

local function postAuthenticated(url, make_body, action)
    local cookies = Config.getSessionCookies()
    local csrf_token = Config.getCsrfToken()
    local response, code, headers = httpPost(url, make_body(csrf_token), cookies, csrf_token)

    if code == 401 or code == 403 then
        local ok, err = Api.login()
        if ok then
            cookies = Config.getSessionCookies()
            csrf_token = Config.getCsrfToken()
            response, code, headers = httpPost(url, make_body(csrf_token), cookies, csrf_token)
        else
            logger.warn("StoryGraph: Re-login failed: " .. tostring(err))
        end
    end

    if code ~= 200 then
        return false, formatHttpError(action, code, response, headers)
    end
    return true
end

-- Update reading status
function Api.updateStatus(book_id, status)
    local url = string.format("%s/update-status.js?book_id=%s&status=%s",
        getBaseUrl(), book_id, urlencode(status))

    local ok, err = postAuthenticated(url, function(csrf_token)
        return "authenticity_token=" .. urlencode(csrf_token)
    end, "Status update")

    if not ok then
        return false, err
    end

    logger.info("StoryGraph: Updated status to " .. status)
    return true
end

-- Update reading progress
function Api.updateProgress(book_id, percentage, page_count, last_percentage)
    local url = getBaseUrl() .. "/update-progress"

    local ok, err = postAuthenticated(url, function(csrf_token)
        return string.format(
            "read_status[progress_number]=%d&read_status[progress_type]=percentage&read_status[book_num_of_pages]=%d&read_status[last_reached_percent]=%d&book_id=%s&on_book_page=true&commit=Save&authenticity_token=%s",
            percentage,
            page_count,
            last_percentage or 0,
            book_id,
            urlencode(csrf_token)
        )
    end, "Progress update")

    if not ok then
        return false, err
    end

    logger.info("StoryGraph: Updated progress to " .. percentage .. "%")
    return true
end

-- Check whether current session is logged in
function Api.getLoginStatus()
    local creds = Config.getCredentials()
    if not creds.email or creds.email == "" or not creds.password or creds.password == "" then
        return {
            configured = false,
            logged_in = false,
        }
    end

    local cookies = Config.getSessionCookies()
    if not cookies["_storygraph_session"] then
        return {
            configured = true,
            logged_in = false,
        }
    end

    local html, code, headers = httpGet(getBaseUrl() .. "/", cookies)
    if code == 401 or code == 403 then
        return {
            configured = true,
            logged_in = false,
        }
    end

    if not html or code ~= 200 then
        return nil, formatHttpError("Login state lookup", code, html, headers)
    end

    local logged_in = extractLoginState(html)
    if logged_in == nil then
        -- Fallback heuristic for unknown page shape
        logged_in = html:find("/users/sign_in", 1, true) == nil
    end

    return {
        configured = true,
        logged_in = logged_in,
    }
end

-- Fetch current reading state from StoryGraph for a specific book
function Api.getBookState(book_id)
    local cookies = Config.getSessionCookies()
    if not cookies["_storygraph_session"] then
        local ok, err = Api.login()
        if not ok then
            return nil, err
        end
        cookies = Config.getSessionCookies()
    end

    local url = getBaseUrl() .. "/books/" .. urlencode(book_id)
    local html, code, headers = httpGet(url, cookies)

    if code == 401 or code == 403 then
        local ok, err = Api.login()
        if not ok then
            return nil, err
        end
        cookies = Config.getSessionCookies()
        html, code, headers = httpGet(url, cookies)
    end

    if not html or code ~= 200 then
        return nil, formatHttpError("Book state lookup", code, html, headers)
    end

    return extractBookState(html)
end

-- Export helpers for testing
Api._urlencode = urlencode
Api._extractCsrfToken = extractCsrfToken
Api._parseCookies = parseCookies
Api._buildCookieHeader = buildCookieHeader
Api._formatHttpError = formatHttpError
Api._extractBookState = extractBookState
Api._extractLoginState = extractLoginState
Api._extractSearchResults = extractSearchResults

return Api
