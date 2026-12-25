-- rift-test harness: the half of rift-test that runs inside rift.
--
-- run.py copies this folder into a throwaway rift config next to the plugin
-- under test and starts headless rift (rift-replay) once per test case. Don't
-- install it in your real config.
--
-- How a case runs:
--   1. The spec file is loaded and its describe/it blocks are collected.
--   2. Discovery (RIFT_TEST_MODE=discover): every `it` body runs once with
--      t.feed() only recording its keys, and the list of cases is written
--      out. run.py needs the keys up front, because a replay script is fixed.
--   3. Run (RIFT_TEST_MODE=run): the body of case RIFT_TEST_CASE runs as a
--      coroutine. Each t.feed() yields; the replay script types the keys and
--      then <F12>, which this harness maps in every mode to resume the body.
--      When the body ends (or an assertion fails) the result is written out.
local M = { name = "rift-test", version = "0.1.0", api_level = 1 }

local function env(name)
  local v = rift.env.get(name)
  if v == "" then return nil end
  return v
end

local MODE = env("RIFT_TEST_MODE")       -- "discover" or "run"
local SPEC = env("RIFT_TEST_SPEC")       -- the *_spec.lua file
local OUT = env("RIFT_TEST_OUT")         -- where to write the JSON result
local CASE = tonumber(env("RIFT_TEST_CASE") or "")
local TMP = env("RIFT_TEST_TMP")         -- a fresh folder for this case's files
local PLUGIN = env("RIFT_TEST_PLUGIN")   -- name of the plugin under test
local FEEDS = tonumber(env("RIFT_TEST_FEEDS") or "") -- key batches found by discovery

-- Helpers ----------------------------------------------------------------------

local function sorted_keys(t)
  local keys = {}
  for k in pairs(t) do keys[#keys + 1] = k end
  table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
  return keys
end

-- A readable one-line rendering of any value, for failure messages.
local function show(v, depth)
  depth = depth or 0
  if type(v) == "string" then return string.format("%q", v) end
  if type(v) ~= "table" then return tostring(v) end
  if depth > 4 then return "{...}" end
  local parts, n = {}, #v
  for i = 1, n do parts[#parts + 1] = show(v[i], depth + 1) end
  for _, k in ipairs(sorted_keys(v)) do
    if not (math.type(k) == "integer" and k >= 1 and k <= n) then
      parts[#parts + 1] = tostring(k) .. " = " .. show(v[k], depth + 1)
    end
  end
  return "{ " .. table.concat(parts, ", ") .. " }"
end

local function deep_equal(a, b)
  if a == b then return true end
  if type(a) ~= "table" or type(b) ~= "table" then return false end
  for k, v in pairs(a) do
    if not deep_equal(v, b[k]) then return false end
  end
  for k in pairs(b) do
    if a[k] == nil then return false end
  end
  return true
end

local function merge(base, over)
  local out = {}
  for k, v in pairs(base or {}) do out[k] = v end
  for k, v in pairs(over or {}) do out[k] = v end
  return out
end

local function write_result(result)
  rift.fs.write(OUT, rift.json.encode(result))
end

-- Collecting describe / it ------------------------------------------------------

local cases = {}
local root = { name = nil, before = {}, after = {}, config = nil }
local current = root

local function full_name(block, name)
  local parts = { name }
  while block and block.name do
    table.insert(parts, 1, block.name)
    block = block.parent
  end
  return table.concat(parts, " ")
end

-- before_each hooks from the outermost block in, after_each from the innermost out.
local function hooks(block, which)
  local chain = {}
  while block do
    table.insert(chain, 1, block)
    block = block.parent
  end
  local out = {}
  for _, b in ipairs(chain) do
    for _, fn in ipairs(b[which]) do out[#out + 1] = fn end
  end
  if which == "after" then
    local rev = {}
    for i = #out, 1, -1 do rev[#rev + 1] = out[i] end
    return rev
  end
  return out
end

local function describe(name, fn)
  local block = { name = name, parent = current, before = {}, after = {}, config = current.config }
  current = block
  fn()
  current = block.parent
end

local function it(name, fn)
  cases[#cases + 1] = { name = full_name(current, name), fn = fn, block = current }
end

-- A case that is written down but not run yet.
local function pending(name)
  cases[#cases + 1] = { name = full_name(current, name), pending = true, block = current }
end

local function before_each(fn) table.insert(current.before, fn) end
local function after_each(fn) table.insert(current.after, fn) end

-- The test API (require("rift-test")) -------------------------------------------

local T = {}

local discovering = (MODE == "discover")
local recorded       -- discovery: the keys of the case being recorded
local fed = 0        -- run: key batches asked for so far
local allow_errors = false

-- Options for the plugin's setup(), for the enclosing describe block (or the
-- whole file when called at the top). Merged over the outer block's options.
function T.config(opts)
  current.config = merge(current.config, opts)
end

-- Open a file holding `lines` (no newline after the last line; add "" for one).
-- opts.name: file name, which sets the filetype (default "test.txt").
-- opts.cursor: { row, col }, row 1-based and col a 0-based byte offset.
function T.buffer(lines, opts)
  opts = opts or {}
  if not discovering then
    local path = TMP .. "/" .. (opts.name or "test.txt")
    assert(rift.fs.write(path, table.concat(lines, "\n")))
    rift.buf.open(path, { win = rift.win() })
  end
  -- The file loads (and BufOpen handlers run) on the next tick.
  T.wait(100)
  if opts.cursor and not discovering then T.set_cursor(opts.cursor[1], opts.cursor[2]) end
end

-- Type keys into rift, in Vim notation: "dd", "<C-o>", "<Esc>", ":Join 3<CR>".
-- A space is typed as <Space>. opts.wait: ms to let rift idle afterwards
-- (for timers, jobs and CursorHold); the default is short.
-- A list of strings is typed as batches with a short idle between them, for
-- prompts and pickers: they open on the next tick, and take every key while
-- open, so they must be closed before the feed ends.
function T.feed(keys, opts)
  opts = opts or {}
  if discovering then
    recorded[#recorded + 1] = { keys = keys, wait = opts.wait }
    return
  end
  fed = fed + 1
  if FEEDS and fed > FEEDS then
    error("t.feed() number " .. fed .. " wasn't reached when the keys were collected, because "
      .. "the test body stopped early with an error then. While keys are collected nothing "
      .. "runs: t.lines() is {}, t.cursor() is {0, 0}. Make code between feeds cope with that.", 2)
  end
  coroutine.yield("feed")
end

-- `text` spelled in key notation, so it types literally ("<" becomes "<lt>").
function T.literal(text)
  return (text:gsub("<", "<lt>"))
end

-- Type `text` literally, as keys: T.type("<div>") types the five characters.
function T.type(text, opts) T.feed(T.literal(text), opts) end

-- Let rift idle for `ms` milliseconds (timers, jobs, CursorHold).
function T.wait(ms) T.feed("", { wait = ms }) end

-- Let rift idle until cond() is true, checking every `step` ms (default
-- 1000), for at most `timeout` ms. Returns whether cond() came true. Use it
-- for background work (jobs, timers) instead of a long fixed t.wait().
-- Each check is a keypress (<F12>), which restarts rift's idle time, so keep
-- `step` above the CursorHold delay (400 ms) when a plugin waits for that.
function T.wait_until(cond, timeout, step)
  step = step or 1000
  for _ = 1, math.ceil(timeout / step) do
    if not discovering and cond() then return true end
    T.wait(step)
  end
  return not discovering and cond() and true or false
end

-- Mark this case as expecting error notifications. Otherwise any error
-- notification (a plugin error caught by rift, say) fails the case.
function T.allow_errors() allow_errors = true end

function T.buf() return rift.buf() end
function T.win() return rift.win() end
function T.plugin() return rift.plugin.require(PLUGIN) end
function T.mode() return rift.mode.get() end

function T.lines()
  if discovering then return {} end
  return rift.buf():lines(1, -1)
end

function T.line(row)
  if discovering then return "" end
  return rift.buf():line(row)
end

-- The cursor as { row, col }: row 1-based, col a 0-based byte offset.
function T.cursor()
  if discovering then return { 0, 0 } end
  local c = rift.win():cursor()
  return { c.row, c.col }
end

function T.set_cursor(row, col)
  rift.win():set_cursor({ row = row, col = col })
end

-- Notifications shown so far, as { level = ..., message = ... } tables.
-- level: "info", "warn", "error" or "success" to keep only that level.
function T.messages(level)
  if discovering then return {} end
  return coroutine.yield("messages", level)
end

-- Assertions. Each fails the case with a message pointing at the spec line
-- that called it. `level` counts from the caller of the assertion.
local function check_eq(expected, actual, what, level)
  if discovering or deep_equal(expected, actual) then return end
  error((what and (what .. "\n") or "") ..
    "expected: " .. show(expected) .. "\n  actual: " .. show(actual), level + 1)
end

function T.eq(expected, actual, what) check_eq(expected, actual, what, 2) end

function T.neq(unexpected, actual, what)
  if discovering or not deep_equal(unexpected, actual) then return end
  error((what and (what .. ": ") or "") .. "expected anything but " .. show(unexpected), 2)
end

function T.ok(value, what)
  if discovering or value then return end
  error(what or ("expected a true value, got " .. show(value)), 2)
end

-- Shorthands for the most common checks.
function T.expect_lines(expected, what)
  if discovering then return end
  check_eq(expected, T.lines(), what or "buffer lines", 2)
end

function T.expect_cursor(row, col, what)
  if discovering then return end
  check_eq({ row, col }, T.cursor(), what or "cursor { row, col }", 2)
end

function T.expect_mode(mode, what)
  if discovering then return end
  check_eq(mode, T.mode(), what or "mode", 2)
end

T.show = show

-- Discovery ---------------------------------------------------------------------

local function body(case)
  return function()
    for _, fn in ipairs(hooks(case.block, "before")) do fn() end
    case.fn()
    for _, fn in ipairs(hooks(case.block, "after")) do fn() end
  end
end

local function discover()
  local out = {}
  for i, case in ipairs(cases) do
    recorded = {}
    local entry = { id = i, name = case.name, config = case.block.config or rift.json.null }
    if case.pending then
      entry.pending = true
    else
      local ok, err = pcall(body(case))
      if not ok then entry.error = tostring(err) end
    end
    entry.feeds = recorded
    out[#out + 1] = entry
  end
  write_result({ cases = out })
end

-- Running one case --------------------------------------------------------------

local co, waiting, finished

local function finish(status, message)
  finished = true
  -- Any error notification fails the case: it is how rift reports an error
  -- raised in a plugin's handler, command or keymap.
  rift.ui.messages({ level = "error", jobs = false }, function(err, entries)
    if status == "pass" and not allow_errors and not err and entries and #entries > 0 then
      local msgs = {}
      for _, e in ipairs(entries) do msgs[#msgs + 1] = "  " .. e.message end
      status, message = "fail", "error notification(s):\n" .. table.concat(msgs, "\n")
    end
    write_result({ status = status, message = message })
  end)
  -- Written now too, in case the callback never comes.
  write_result({ status = status, message = message })
end

local resume

-- The body asked for something async (messages); resume it with the answer.
local function handle_yield(kind, arg)
  if kind == "messages" then
    waiting = "async"
    rift.ui.messages({ level = arg, jobs = false }, function(err, entries)
      local list = {}
      for _, e in ipairs(entries or {}) do
        list[#list + 1] = { level = e.level, message = e.message }
      end
      resume(list)
    end)
  else
    waiting = "keys"
  end
end

function resume(...)
  if finished then return end
  waiting = nil
  local ok, kind, arg = coroutine.resume(co, ...)
  if not ok then
    finish("fail", tostring(kind))
  elseif coroutine.status(co) == "dead" then
    finish("pass")
  else
    handle_yield(kind, arg)
  end
end

local function on_f12()
  if MODE ~= "run" or finished then return end
  if not co then
    local case = cases[CASE]
    if not case then return finish("error", "no case " .. tostring(CASE)) end
    co = coroutine.create(body(case))
    return resume()
  end
  if waiting == "keys" then resume() end
end

-- Setup -------------------------------------------------------------------------

function M.setup()
  if not MODE then return end
  -- Collect the spec's cases. A spec that fails to load is an error for every case.
  -- The spec gets describe/it/... and require("rift-test") in its own environment.
  local spec_env = setmetatable({
    describe = describe, it = it, pending = pending,
    before_each = before_each, after_each = after_each,
    require = function(name)
      if name == "rift-test" then return T end
      return require(name)
    end,
  }, { __index = _G })
  local ok, err = pcall(function()
    local chunk = assert(loadfile(SPEC, "t", spec_env))
    chunk()
  end)
  if not ok then
    write_result({ status = "error", message = "loading the spec failed: " .. tostring(err),
      cases = {} })
    MODE = nil
    return
  end
  for _, mode in ipairs({ "n", "i", "v", "c", "s", "o", "t", "tn" }) do
    rift.map.set(mode, "<F12>", function()
      if MODE == "discover" then
        if not finished then finished = true; discover() end
      else
        on_f12()
      end
    end, { desc = "rift-test: next step" })
  end
end

return M
