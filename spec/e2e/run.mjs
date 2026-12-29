import fs from "node:fs";
import http from "node:http";
import net from "node:net";
import os from "node:os";
import path from "node:path";
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { writeEpub } from "./epub.mjs";

const REPO_ROOT = process.env.REPO_ROOT || process.cwd();
const KOREADER_BIN = process.env.KOREADER_BIN;
const XVFB_RUN = process.env.XVFB_RUN || "xvfb-run";
const SCRATCH_ROOT = process.env.KO_HOME || fs.mkdtempSync(path.join(os.tmpdir(), "storygraph-e2e-"));

if (!KOREADER_BIN) {
  throw new Error("KOREADER_BIN is not set. Run via: nix develop -c run-tests e2e");
}

const TARGET_UUID = "8e4dc319-7f90-41c0-bfa6-030a1c969026";
const OTHER_UUID = "11111111-2222-4333-8444-555555555555";
const ISBN = "9780141439518";
const DEFAULT_EMAIL = "reader+test@example.com";
const DEFAULT_PASSWORD = "s3cret/pass";

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

async function getFreePort() {
  return await new Promise((resolve, reject) => {
    const srv = net.createServer();
    srv.on("error", reject);
    srv.listen(0, "127.0.0.1", () => {
      const { port } = srv.address();
      srv.close(() => resolve(port));
    });
  });
}

async function waitFor(predicate, { timeout = 10000, interval = 50, label = "condition" } = {}) {
  const deadline = Date.now() + timeout;
  let lastError;
  while (Date.now() < deadline) {
    try {
      const value = await predicate();
      if (value) return value;
    } catch (error) {
      lastError = error;
    }
    await sleep(interval);
  }
  throw new Error(`Timed out waiting for ${label}${lastError ? `: ${lastError.message}` : ""}`);
}

function parseCookieHeader(header) {
  const cookies = {};
  for (const part of (header || "").split(";")) {
    const idx = part.indexOf("=");
    if (idx > 0) {
      cookies[part.slice(0, idx).trim()] = part.slice(idx + 1).trim();
    }
  }
  return cookies;
}

function queueItems(state) {
  if (!state || !state.queue) return [];
  if (Array.isArray(state.queue)) return state.queue;
  return Object.values(state.queue);
}

function parseForm(body) {
  const form = {};
  for (const [key, value] of new URLSearchParams(body)) {
    form[key] = value;
  }
  return form;
}

function luaQuote(value) {
  return JSON.stringify(value);
}

function createHome(name) {
  const home = path.join(SCRATCH_ROOT, name);
  fs.rmSync(home, { recursive: true, force: true });
  fs.mkdirSync(path.join(home, "plugins", "storygraph.koplugin"), { recursive: true });
  fs.mkdirSync(path.join(home, "settings"), { recursive: true });
  for (const entry of fs.readdirSync(REPO_ROOT)) {
    const src = path.join(REPO_ROOT, entry);
    if (entry.endsWith(".lua") && fs.statSync(src).isFile()) {
      fs.copyFileSync(src, path.join(home, "plugins", "storygraph.koplugin", entry));
    }
  }
  return home;
}

function writeReaderSettings(home, inspectorPort) {
  fs.writeFileSync(path.join(home, "settings.reader.lua"), `return {
  ["httpinspector_autostart"] = true,
  ["httpinspector_port"] = "${inspectorPort}",
  ["color_rendering"] = true,
}
`);
}

function writeCredentials(home, email, password) {
  fs.writeFileSync(path.join(home, "settings", "storygraph.lua"), `return {
  ["storygraph_email"] = ${luaQuote(email)},
  ["storygraph_password"] = ${luaQuote(password)},
}
`);
}

async function startFakeStoryGraph(options = {}) {
  const expectedEmail = options.email || DEFAULT_EMAIL;
  const expectedPassword = options.password || DEFAULT_PASSWORD;
  const requests = [];
  let loginCount = 1;
  let loginCsrf = `login-csrf-${loginCount}`;
  let sessionCsrf = `session-csrf-${loginCount}`;
  let sessionToken = `session-token-${loginCount}`;
  let rememberToken = `remember-token-${loginCount}`;
  let bookState = { registered: true, status: "currently-reading", percentage: 42 };

  const server = http.createServer(async (req, res) => {
    const chunks = [];
    for await (const chunk of req) chunks.push(chunk);
    const body = Buffer.concat(chunks).toString("utf8");
    const url = new URL(req.url, "http://127.0.0.1");
    const contentType = req.headers["content-type"] || "";
    const record = {
      method: req.method,
      path: url.pathname,
      url: req.url,
      query: Object.fromEntries(url.searchParams),
      headers: req.headers,
      cookies: parseCookieHeader(req.headers.cookie),
      body,
      form: contentType.startsWith("application/x-www-form-urlencoded") ? parseForm(body) : null,
      validationError: null,
    };
    requests.push(record);

    const send = (status, headers, text = "") => {
      const payload = Buffer.from(text, "utf8");
      res.writeHead(status, {
        "Content-Length": payload.length,
        "Connection": "close",
        ...headers,
      });
      res.end(payload);
    };

    if (req.method === "GET" && url.pathname === "/users/sign_in") {
      return send(200, { "Content-Type": "text/html" }, `<html><head><meta name="csrf-token" content="${loginCsrf}"></head><body><a href="/users/sign_in">Sign in</a></body></html>`);
    }

    if (req.method === "POST" && url.pathname === "/users/sign_in") {
      const form = record.form || {};
      if (form.authenticity_token !== loginCsrf
          || form["user[email]"] !== expectedEmail
          || form["user[password]"] !== expectedPassword
          || form["user[remember_me]"] !== "1"
          || form["return_to"] !== "") {
        record.validationError = `bad login form: ${JSON.stringify(form)}`;
        return send(422, { "Content-Type": "text/plain" }, "Invalid login");
      }
      sessionCsrf = `session-csrf-${loginCount}`;
      sessionToken = `session-token-${loginCount}`;
      rememberToken = `remember-token-${loginCount}`;
      loginCount += 1;
      loginCsrf = `login-csrf-${loginCount}`;
      return send(303, {
        "Location": "/",
        "Set-Cookie": [
          `_storygraph_session=${sessionToken}; path=/; HttpOnly`,
          `remember_user_token=${rememberToken}; path=/; Expires=Wed, 21 Oct 2037 07:28:00 GMT`,
        ],
      });
    }

    if (req.method === "GET" && url.pathname === "/") {
      if (record.cookies._storygraph_session === sessionToken) {
        return send(200, { "Content-Type": "text/html" }, `<html><head><meta name="csrf-token" content="${sessionCsrf}"></head><body><a href="/users/sign_out">Sign out</a></body></html>`);
      }
      return send(200, { "Content-Type": "text/html" }, `<html><head><meta name="csrf-token" content="${loginCsrf}"></head><body><a href="/users/sign_in">Sign in</a></body></html>`);
    }

    const requireAuth = () => {
      if (record.cookies._storygraph_session !== sessionToken) {
        record.validationError = `missing/invalid session cookie: ${JSON.stringify(record.cookies)}`;
        return false;
      }
      if (record.cookies.remember_user_token !== rememberToken) {
        record.validationError = `missing/invalid remember cookie: ${JSON.stringify(record.cookies)}`;
        return false;
      }
      return true;
    };

    if (req.method === "GET" && url.pathname === "/search") {
      if (!requireAuth()) return send(401, { "Content-Type": "text/plain" }, "Unauthorized");
      const term = url.searchParams.get("search_term") || "";
      if (term !== ISBN) {
        return send(200, { "Content-Type": "text/html" }, "<html><body>No results</body></html>");
      }
      const results = `<html><body>
<a class="list-option book-list-option"
   id="search_result_book_${TARGET_UUID}"
   href="/books/${TARGET_UUID}">
  <h1 class="sr-only">Test Book With ISBN by Test Author</h1>
  <div class="book-cover">cover</div>
</a>
<a class="list-option book-list-option"
   href="/books/${OTHER_UUID}">
  <h1 class="sr-only">Wrong Edition by Another Author</h1>
</a>
</body></html>`;
      return send(200, { "Content-Type": "text/html" }, results);
    }

    if (req.method === "GET" && url.pathname.startsWith("/books/")) {
      if (!requireAuth()) return send(401, { "Content-Type": "text/plain" }, "Unauthorized");
      const bookId = url.pathname.slice("/books/".length);
      if (bookId !== TARGET_UUID) {
        record.validationError = `unexpected book id: ${bookId}`;
        return send(404, { "Content-Type": "text/plain" }, "Not found");
      }
      if (!bookState.registered) {
        return send(200, { "Content-Type": "text/html" }, "<html><body><h1>Unregistered book</h1></body></html>");
      }
      return send(200, { "Content-Type": "text/html" }, `<html><body>
<div class="progress-tracker-pane" data-current-status="${bookState.status}">
  <input name="read_status[progress_number]" value="${bookState.percentage}" />
</div>
</body></html>`);
    }

    if (req.method === "POST" && url.pathname === "/update-status.js") {
      if (!requireAuth()) return send(401, { "Content-Type": "text/plain" }, "Unauthorized");
      if (record.headers["x-csrf-token"] !== sessionCsrf
          || record.headers["x-requested-with"] !== "XMLHttpRequest"
          || (record.form && record.form.authenticity_token) !== sessionCsrf) {
        record.validationError = "bad csrf/auth headers on update-status";
        return send(403, { "Content-Type": "text/plain" }, "Forbidden");
      }
      if (url.searchParams.get("book_id") !== TARGET_UUID) {
        record.validationError = `bad status book_id: ${url.searchParams.get("book_id")}`;
        return send(404, { "Content-Type": "text/plain" }, "Not found");
      }
      const status = url.searchParams.get("status");
      if (!["currently-reading", "read", "own", "want-to-read", "did-not-finish"].includes(status)) {
        record.validationError = `bad status: ${status}`;
        return send(422, { "Content-Type": "text/plain" }, "Invalid status");
      }
      bookState.status = status;
      return send(200, { "Content-Type": "text/javascript" }, "$('.status').html('ok');");
    }

    if (req.method === "POST" && url.pathname === "/update-progress") {
      if (!requireAuth()) return send(401, { "Content-Type": "text/plain" }, "Unauthorized");
      const form = record.form || {};
      if (record.headers["x-csrf-token"] !== sessionCsrf
          || record.headers["x-requested-with"] !== "XMLHttpRequest"
          || form.authenticity_token !== sessionCsrf) {
        record.validationError = "bad csrf/auth headers on update-progress";
        return send(403, { "Content-Type": "text/plain" }, "Forbidden");
      }
      if (form.book_id !== TARGET_UUID) {
        record.validationError = `bad progress book_id: ${form.book_id}`;
        return send(404, { "Content-Type": "text/plain" }, "Not found");
      }
      if (form["read_status[progress_type]"] !== "percentage"
          || form.commit !== "Save"
          || form.on_book_page !== "true") {
        record.validationError = `bad progress form: ${JSON.stringify(form)}`;
        return send(422, { "Content-Type": "text/plain" }, "Invalid progress");
      }
      bookState.percentage = Number(form["read_status[progress_number]"]);
      return send(200, { "Content-Type": "text/javascript" }, "$('.progress').html('ok');");
    }

    record.validationError = `unexpected request ${req.method} ${req.url}`;
    return send(404, { "Content-Type": "text/plain" }, "Not found");
  });

  await new Promise((resolve, reject) => {
    server.once("error", reject);
    server.listen(0, "127.0.0.1", resolve);
  });
  const port = server.address().port;

  return {
    url: `http://127.0.0.1:${port}`,
    requests,
    mark: () => requests.length,
    since: (index) => requests.slice(index),
    setBookState: (state) => { bookState = { ...bookState, ...state }; },
    getBookState: () => ({ ...bookState }),
    getSessionCsrf: () => sessionCsrf,
    getSessionToken: () => sessionToken,
    getRememberToken: () => rememberToken,
    close: () => new Promise((resolve) => server.close(resolve)),
  };
}

class KoreaderSession {
  constructor({ home, bookPath, inspectorPort, serverUrl }) {
    this.home = home;
    this.bookPath = bookPath;
    this.inspectorPort = inspectorPort;
    this.serverUrl = serverUrl;
    this.output = "";
    this.exit = null;
  }

  async start() {
    this.logPath = path.join(this.home, `koreader-${Date.now()}.log`);
    this.logStream = fs.createWriteStream(this.logPath);
    const args = ["-a", "-s", "-screen 0 1200x800x24", KOREADER_BIN, this.bookPath];
    const env = {
      ...process.env,
      KO_HOME: this.home,
      HOME: this.home,
      SDL_AUDIODRIVER: "dummy",
      SDL_VIDEODRIVER: "x11",
      STORYGRAPH_BASE_URL: this.serverUrl,
    };
    delete env.LD_LIBRARY_PATH;
    this.child = spawn(XVFB_RUN, args, {
      env,
      detached: true,
      stdio: ["ignore", "pipe", "pipe"],
    });
    this.child.stdout.on("data", (chunk) => {
      this.output += chunk.toString();
      this.logStream.write(chunk);
    });
    this.child.stderr.on("data", (chunk) => {
      this.output += chunk.toString();
      this.logStream.write(chunk);
    });
    this.child.on("exit", (code, signal) => {
      this.exit = { code, signal };
      this.logStream.end();
    });

    const deadline = Date.now() + 30000;
    while (Date.now() < deadline) {
      if (this.exit) {
        throw new Error(`KOReader exited before inspector was ready (code=${this.exit.code} signal=${this.exit.signal})\n${this.recentLog()}`);
      }
      try {
        const res = await fetch(`http://127.0.0.1:${this.inspectorPort}/koreader/ui/storygraph/testGetState/`, {
          signal: AbortSignal.timeout(500),
        });
        if (res.ok) {
          return;
        }
      } catch {
        // Not listening yet.
      }
      await sleep(100);
    }
    this.stop();
    throw new Error(`Timed out waiting for KOReader HTTP inspector on port ${this.inspectorPort}\n${this.recentLog()}`);
  }

  recentLog() {
    return this.output.slice(-6000);
  }

  async request(urlPath, timeout = 5000) {
    const res = await fetch(`http://127.0.0.1:${this.inspectorPort}${urlPath}`, {
      signal: AbortSignal.timeout(timeout),
    });
    return { status: res.status, ok: res.ok, text: await res.text() };
  }

  async callPlugin(name, args = []) {
    const encoded = args.map((value) => encodeURIComponent(String(value))).join("/");
    const suffix = encoded ? `${encoded}/` : "";
    const { status, text } = await this.request(`/koreader/ui/storygraph/${name}/${suffix}`);
    if (status !== 200) {
      throw new Error(`plugin ${name} failed (HTTP ${status}): ${text}`);
    }
    const json = JSON.parse(text);
    return Array.isArray(json) && json.length === 1 ? json[0] : json;
  }

  async pluginState() {
    return await this.callPlugin("testGetState");
  }

  async windowStackIndices() {
    const { text } = await this.request("/koreader/UIManager/_window_stack/");
    const ids = new Set();
    for (const match of text.matchAll(/\/koreader\/UIManager\/_window_stack\/(\d+)/g)) {
      ids.add(Number(match[1]));
    }
    return [...ids].sort((a, b) => a - b);
  }

  async windowText(index) {
    const { status, text } = await this.request(`/koreader/UIManager/_window_stack/${index}/widget/text`);
    return status === 200 ? text : null;
  }

  async waitForWindowText(needle, timeout = 8000) {
    return await waitFor(async () => {
      const indices = await this.windowStackIndices();
      for (const index of indices) {
        const text = await this.windowText(index);
        if (text && text.includes(needle)) {
          return { index, text, indices };
        }
      }
      return null;
    }, { timeout, interval: 100, label: `window text containing ${JSON.stringify(needle)}` });
  }

  async closePopupAt(index) {
    const before = (await this.windowStackIndices()).length;
    const { status, text } = await this.request(`/koreader/UIManager/_window_stack/${index}/widget/onTapClose/`);
    if (status !== 200) {
      throw new Error(`failed to close popup ${index}: HTTP ${status}: ${text}`);
    }
    await waitFor(async () => (await this.windowStackIndices()).length < before, {
      timeout: 5000,
      label: "popup to close",
    });
  }

  async waitForStackCount(count, timeout = 8000) {
    return await waitFor(async () => {
      const indices = await this.windowStackIndices();
      return indices.length === count ? indices : null;
    }, { timeout, interval: 100, label: `window stack count ${count}` });
  }

  async dismissPopups(timeout = 8000) {
    const deadline = Date.now() + timeout;
    while (Date.now() < deadline) {
      const indices = await this.windowStackIndices();
      const popups = indices.filter((index) => index > 1).reverse();
      if (popups.length === 0) return;
      let closedAny = false;
      for (const index of popups) {
        const text = await this.windowText(index);
        if (text === null) continue;
        const { status } = await this.request(`/koreader/UIManager/_window_stack/${index}/widget/onTapClose/`);
        if (status === 200) {
          closedAny = true;
          await sleep(100);
          break;
        }
      }
      if (!closedAny) {
        // A popup without an InfoMessage-style text may be in the middle of
        // an animation or timeout; wait for the next poll.
        await sleep(150);
      }
    }
    throw new Error(`Timed out dismissing popups; window stack: ${JSON.stringify(await this.windowStackIndices())}`);
  }

  async pageCount() {
    const { status, text } = await this.request("/koreader/ui/document/info/number_of_pages");
    if (status !== 200) {
      throw new Error(`could not read page count: ${text}`);
    }
    return Number(text);
  }

  async currentPage() {
    const { status, text } = await this.request("/koreader/ui/document/getCurrentPage/");
    if (status !== 200) {
      throw new Error(`could not read current page: ${text}`);
    }
    const json = JSON.parse(text);
    return Array.isArray(json) ? json[0] : json;
  }

  async gotoPage(page) {
    const { status, text } = await this.request(`/koreader/ui/rolling/onGotoPage/${page}/`);
    if (status !== 200) {
      throw new Error(`gotoPage failed: ${text}`);
    }
    await waitFor(async () => (await this.currentPage()) === page, {
      timeout: 5000,
      label: `current page ${page}`,
    });
  }

  async sendEvent(name) {
    const { status, text } = await this.request(`/koreader/event/${name}`);
    if (status !== 200) {
      throw new Error(`event ${name} failed: HTTP ${status}: ${text}`);
    }
  }

  async closeBook() {
    await this.dismissPopups(10000);
    await this.waitForStackCount(1, 5000);
    await this.sendEvent("Close");
    const exit = await waitFor(() => this.exit, { timeout: 15000, label: "KOReader to exit after Close" });
    if (exit.code !== 0) {
      throw new Error(`KOReader exited with code=${exit.code} signal=${exit.signal}\n${this.recentLog()}`);
    }
    return exit;
  }

  stop() {
    if (this.exit || !this.child) return;
    try {
      process.kill(-this.child.pid, "SIGTERM");
    } catch {
      try { this.child.kill("SIGTERM"); } catch { /* already gone */ }
    }
    setTimeout(() => {
      if (this.exit) return;
      try {
        process.kill(-this.child.pid, "SIGKILL");
      } catch {
        try { this.child.kill("SIGKILL"); } catch { /* already gone */ }
      }
    }, 1000).unref();
  }
}

async function openSession(options) {
  const session = new KoreaderSession(options);
  await session.start();
  return session;
}

function assertNoServerValidationErrors(server, fromIndex = 0) {
  const bad = server.since(fromIndex).filter((request) => request.validationError);
  assert.deepEqual(
    bad.map((request) => `${request.method} ${request.url}: ${request.validationError}`),
    [],
    "fake StoryGraph server rejected requests",
  );
}

const tests = [];
function test(name, fn) {
  tests.push({ name, fn });
}

test("actual KOReader: full sync lifecycle across restarts", async () => {
  const server = await startFakeStoryGraph();
  const home = createHome("lifecycle");
  const inspectorPort = await getFreePort();
  writeReaderSettings(home, inspectorPort);
  writeCredentials(home, DEFAULT_EMAIL, DEFAULT_PASSWORD);
  const bookPath = path.join(home, "books", "book.epub");
  writeEpub(bookPath, {
    title: "Test Book With ISBN",
    author: "Test Author",
    identifiers: [{ value: ISBN, scheme: "ISBN" }],
  });

  let session;
  try {
    const mark1 = server.mark();
    session = await openSession({ home, bookPath, inspectorPort, serverUrl: server.url });

    const statusMessage = await session.waitForWindowText("StoryGraph Status:", 10000);
    assert.match(statusMessage.text, /Status: Currently Reading/);
    assert.match(statusMessage.text, /Progress: 42%/);
    await session.closePopupAt(statusMessage.index);
    await session.dismissPopups();

    await waitFor(() => server.since(mark1).some((r) => r.method === "POST" && r.path === "/update-status.js"),
      { label: "status sync POST on book open" });

    const firstSession = server.since(mark1);
    const signInGet = firstSession.find((r) => r.method === "GET" && r.path === "/users/sign_in");
    const signInPost = firstSession.find((r) => r.method === "POST" && r.path === "/users/sign_in");
    const homeGet = firstSession.find((r) => r.method === "GET" && r.path === "/");
    const searchGet = firstSession.find((r) => r.method === "GET" && r.path === "/search");
    const bookGet = firstSession.find((r) => r.method === "GET" && r.path === `/books/${TARGET_UUID}`);
    const statusPost = firstSession.find((r) => r.method === "POST" && r.path === "/update-status.js");

    assert.ok(signInGet, "should fetch login page");
    assert.ok(signInPost, "should post login form");
    assert.equal(signInPost.headers.cookie || "", "", "login POST must not send cookies");
    assert.equal(signInPost.form["user[email]"], DEFAULT_EMAIL, "email must be URL-decoded correctly");
    assert.equal(signInPost.form["user[password]"], DEFAULT_PASSWORD, "password must be URL-decoded correctly");
    assert.equal(signInPost.form.authenticity_token, "login-csrf-1");
    assert.ok(homeGet, "should follow login redirect to home");
    assert.match(homeGet.headers.cookie, /_storygraph_session=session-token-1/);
    assert.match(homeGet.headers.cookie, /remember_user_token=remember-token-1/);
    assert.ok(searchGet, "should search StoryGraph for ISBN");
    assert.equal(searchGet.query.search_term, ISBN);
    assert.equal(searchGet.query.button, "");
    assert.match(searchGet.headers.cookie, /_storygraph_session=session-token-1/);
    assert.ok(bookGet, "should load book state using resolved UUID, not local ISBN");
    assert.ok(statusPost, "should push currently-reading on open");
    assert.equal(statusPost.query.book_id, TARGET_UUID);
    assert.equal(statusPost.query.status, "currently-reading");
    assert.equal(statusPost.headers["x-csrf-token"], "session-csrf-1");
    assert.equal(statusPost.headers["x-requested-with"], "XMLHttpRequest");
    assert.match(statusPost.headers["content-type"], /^application\/x-www-form-urlencoded/);
    assert.equal(statusPost.headers.origin, server.url);
    assert.equal(statusPost.headers.referer, server.url);
    assert.equal(statusPost.form.authenticity_token, "session-csrf-1");
    assert.equal(firstSession.filter((r) => r.method === "POST" && r.path === "/update-status.js").length, 1);

    const pluginState = await session.pluginState();
    assert.equal(pluginState.credentials.email, DEFAULT_EMAIL);
    assert.equal(pluginState.credentials.password, DEFAULT_PASSWORD);
    assert.equal(pluginState.session_cookies._storygraph_session, "session-token-1");
    assert.equal(pluginState.session_cookies.remember_user_token, "remember-token-1");
    assert.equal(pluginState.csrf_token, "session-csrf-1");
    assert.deepEqual(queueItems(pluginState), []);

    assert.equal(await session.callPlugin("getBookId"), `isbn:${ISBN}`);
    const pageCount = await session.pageCount();
    assert.ok(pageCount >= 10, `expected multi-page EPUB, got ${pageCount} pages`);
    const midPage = Math.floor(pageCount / 2);
    await session.gotoPage(midPage);
    const midPercentage = await session.callPlugin("getReadingPercentage");
    const expectedMid = Math.floor((midPage / pageCount) * 100);
    assert.equal(midPercentage, expectedMid);

    await session.closeBook();
    const closeRequests = server.since(mark1).filter((r) => r.method === "POST");
    const progressPost = closeRequests.find((r) => r.path === "/update-progress");
    assert.ok(progressPost, "should push progress on close");
    assert.equal(progressPost.form.book_id, TARGET_UUID);
    assert.equal(progressPost.form["read_status[progress_number]"], String(expectedMid));
    assert.equal(progressPost.form["read_status[progress_type]"], "percentage");
    assert.equal(progressPost.form["read_status[book_num_of_pages]"], String(pageCount));
    assert.equal(progressPost.form["read_status[last_reached_percent]"], "0");
    assert.equal(progressPost.form.on_book_page, "true");
    assert.equal(progressPost.form.commit, "Save");
    assert.equal(progressPost.form.authenticity_token, "session-csrf-1");
    assert.equal(closeRequests.filter((r) => r.path === "/update-status.js").length, 1, "unchanged status should not be re-sent on close");
    assertNoServerValidationErrors(server, mark1);

    // Second app launch: persisted cookies, mapping, and sync state should let it
    // skip login/search and then sync "read" + 100% at the 95% threshold.
    const mark2 = server.mark();
    session = await openSession({ home, bookPath, inspectorPort, serverUrl: server.url });
    await waitFor(() => server.since(mark2).some((r) => r.method === "GET" && r.path === `/books/${TARGET_UUID}`),
      { label: "book state GET on reopen" });
    const reopenRequests = server.since(mark2);
    assert.equal(reopenRequests.filter((r) => r.path === "/users/sign_in" || r.path === "/search").length, 0,
      "persisted session and ISBN mapping should avoid login and search");
    assert.equal(reopenRequests.filter((r) => r.method === "POST").length, 0,
      "opening a currently-reading book at the same state should not push updates");
    const reopenMessage = await session.waitForWindowText("StoryGraph Status:", 10000);
    assert.match(reopenMessage.text, /Status: Currently Reading/);
    assert.match(reopenMessage.text, new RegExp(`Progress: ${expectedMid}%`));
    await session.closePopupAt(reopenMessage.index);
    await session.dismissPopups();

    const pageCount2 = await session.pageCount();
    assert.equal(pageCount2, pageCount);
    const nearEndPage = pageCount2 - 1;
    await session.gotoPage(nearEndPage);
    const nearEndPercentage = await session.callPlugin("getReadingPercentage");
    assert.ok(nearEndPercentage >= 95, `expected >=95%, got ${nearEndPercentage}%`);

    await session.closeBook();
    const finishPosts = server.since(mark2).filter((r) => r.method === "POST");
    assert.equal(finishPosts.filter((r) => r.path === "/update-status.js").length, 1);
    assert.equal(finishPosts.filter((r) => r.path === "/update-progress").length, 1);
    const readStatusPost = finishPosts.find((r) => r.path === "/update-status.js");
    const finishProgressPost = finishPosts.find((r) => r.path === "/update-progress");
    assert.equal(readStatusPost.query.book_id, TARGET_UUID);
    assert.equal(readStatusPost.query.status, "read");
    assert.equal(finishProgressPost.form.book_id, TARGET_UUID);
    assert.equal(finishProgressPost.form["read_status[progress_number]"], "100");
    assert.equal(finishProgressPost.form["read_status[last_reached_percent]"], String(expectedMid));
    assertNoServerValidationErrors(server, mark2);

    // Third app launch: finished book stays read at 100%, even when reopened and closed.
    const mark3 = server.mark();
    session = await openSession({ home, bookPath, inspectorPort, serverUrl: server.url });
    await waitFor(() => server.since(mark3).some((r) => r.method === "GET" && r.path === `/books/${TARGET_UUID}`),
      { label: "book state GET on finished reopen" });
    const finishedMessage = await session.waitForWindowText("StoryGraph Status:", 10000);
    assert.match(finishedMessage.text, /Status: Finished/);
    assert.match(finishedMessage.text, /Progress: 100%/);
    await session.closePopupAt(finishedMessage.index);
    await session.dismissPopups();
    assert.equal(server.since(mark3).filter((r) => r.method === "POST").length, 0,
      "opening a finished book must not push status updates");

    await session.callPlugin("checkLoginStatus");
    const loginMessage = await session.waitForWindowText("StoryGraph Login:", 5000);
    assert.match(loginMessage.text, /Credentials: Configured/);
    assert.match(loginMessage.text, /Logged in: Yes/);
    await session.closePopupAt(loginMessage.index);
    await session.dismissPopups();

    await session.closeBook();
    assert.equal(server.since(mark3).filter((r) => r.method === "POST").length, 0,
      "closing a finished book must not downgrade status or progress");
    assertNoServerValidationErrors(server, mark3);
    assert.doesNotMatch(session.output, /failed to call event handler/i);
  } finally {
    session?.stop();
    await server.close();
  }
});

test("actual KOReader: credentials configured through real dialog and login status UI", async () => {
  const dialogEmail = "dialog@example.com";
  const dialogPassword = "dialogpass";
  const server = await startFakeStoryGraph({ email: dialogEmail, password: dialogPassword });
  const home = createHome("credentials");
  const inspectorPort = await getFreePort();
  writeReaderSettings(home, inspectorPort);
  const bookPath = path.join(home, "books", "book.epub");
  writeEpub(bookPath, {
    title: "Test Book With ISBN",
    author: "Test Author",
    identifiers: [{ value: ISBN, scheme: "ISBN" }],
  });

  let session;
  try {
    const mark = server.mark();
    session = await openSession({ home, bookPath, inspectorPort, serverUrl: server.url });

    const noCredsMessage = await session.waitForWindowText("Could not load status", 10000);
    assert.match(noCredsMessage.text, /No credentials configured/);
    assert.equal(server.since(mark).length, 0, "unconfigured plugin must not make network requests");
    await session.closePopupAt(noCredsMessage.index);
    await session.dismissPopups();

    const stateBefore = await session.pluginState();
    assert.equal(stateBefore.credentials.email, "");
    assert.equal(stateBefore.credentials.password, "");
    const queuedBefore = queueItems(stateBefore);
    assert.equal(queuedBefore.length, 1);
    assert.equal(queuedBefore[0].book_id, `isbn:${ISBN}`);

    await session.callPlugin("showCredentialsDialog");
    await waitFor(async () => {
      const title = await session.request("/koreader/ui/storygraph/credentials_dialog/title");
      return title.status === 200 && title.text === "StoryGraph Credentials";
    }, { label: "credentials dialog" });
    const title = await session.request("/koreader/ui/storygraph/credentials_dialog/title");
    assert.equal(title.text, "StoryGraph Credentials");
    const passwordType = await session.request("/koreader/ui/storygraph/credentials_dialog/input_fields/2/text_type");
    assert.equal(passwordType.text, "password");
    const initialFields = await session.request("/koreader/ui/storygraph/credentials_dialog/getFields/");
    assert.deepEqual(JSON.parse(initialFields.text), [["", ""]]);

    await session.request(`/koreader/ui/storygraph/credentials_dialog/input_fields/1/setText/${encodeURIComponent(`'${dialogEmail}'`)}/`);
    await session.request(`/koreader/ui/storygraph/credentials_dialog/input_fields/2/setText/${encodeURIComponent(`'${dialogPassword}'`)}/`);
    const filledFields = await session.request("/koreader/ui/storygraph/credentials_dialog/getFields/");
    assert.deepEqual(JSON.parse(filledFields.text), [[dialogEmail, dialogPassword]]);

    const saveResponse = await session.request("/koreader/ui/storygraph/credentials_dialog/buttons/1/2/callback/");
    assert.equal(saveResponse.status, 200, `Save & Test callback failed: ${saveResponse.text}`);
    const savedMessage = await session.waitForWindowText("Credentials saved and verified", 8000);
    await session.closePopupAt(savedMessage.index);
    await session.dismissPopups();

    const savedState = await session.pluginState();
    assert.equal(savedState.credentials.email, dialogEmail);
    assert.equal(savedState.credentials.password, dialogPassword);
    assert.equal(savedState.session_cookies._storygraph_session, "session-token-1");
    assert.equal(savedState.csrf_token, "session-csrf-1");
    const loginRequests = server.since(mark);
    assert.ok(loginRequests.some((r) => r.method === "POST" && r.path === "/users/sign_in"));
    assertNoServerValidationErrors(server, mark);

    await session.callPlugin("checkLoginStatus");
    const loginMessage = await session.waitForWindowText("StoryGraph Login:", 5000);
    assert.match(loginMessage.text, /Credentials: Configured/);
    assert.match(loginMessage.text, /Logged in: Yes/);
    await session.closePopupAt(loginMessage.index);
    await session.dismissPopups();

    await session.closeBook();
    const closeRequests = server.since(mark);
    const searchRequest = closeRequests.find((r) => r.method === "GET" && r.path === "/search");
    assert.ok(searchRequest, "closing after configuring credentials should resolve and sync the book");
    const statusPost = closeRequests.find((r) => r.method === "POST" && r.path === "/update-status.js");
    const progressPost = closeRequests.find((r) => r.method === "POST" && r.path === "/update-progress");
    assert.ok(statusPost, "should sync status using resolved UUID");
    assert.ok(progressPost, "should sync progress using resolved UUID");
    assert.equal(statusPost.query.book_id, TARGET_UUID);
    assert.equal(progressPost.form.book_id, TARGET_UUID);
    assert.equal(closeRequests.filter((r) => r.method === "POST" && r.url.includes("isbn")).length, 0,
      "queued local ISBN ID must be migrated to resolved UUID before uploading");
    assertNoServerValidationErrors(server, mark);
    assert.doesNotMatch(session.output, /failed to call event handler/i);
  } finally {
    session?.stop();
    await server.close();
  }
});

let failed = 0;
let passed = 0;
for (const { name, fn } of tests) {
  const started = Date.now();
  try {
    await fn();
    passed += 1;
    console.log(`ok ${passed + failed} - ${name} (${Date.now() - started}ms)`);
  } catch (error) {
    failed += 1;
    console.error(`not ok ${passed + failed} - ${name} (${Date.now() - started}ms)`);
    console.error(error.stack || String(error));
  }
}
console.log(`\n${passed} passed, ${failed} failed`);
if (failed > 0) {
  process.exitCode = 1;
}
