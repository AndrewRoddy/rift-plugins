# rift-test

Tests for rift plugins, written like busted/plenary specs and run in headless
rift (`rift-replay`, which comes with rift).

```sh
python rift-test/run.py                    # every plugin with a tests/ folder
python rift-test/run.py rift-flipcase      # one plugin
python rift-test/run.py rift-comment -k gcc   # only cases whose name contains "gcc"
```

Options: `-j N` parallel processes, `-v` print each replay script, `--keep` keep
the sandbox folders. Needs Python 3 and `rift-replay` on `PATH`.

## Writing tests

Put `tests/<anything>_spec.lua` in the plugin's folder:

```lua
local t = require("rift-test")

describe("~ in Normal mode", function()
  it("flips the character under the cursor", function()
    t.buffer({ "hello" }, { cursor = { 1, 0 } })   -- opens a file with these lines
    t.feed("~")                                     -- keys, in Vim notation
    t.expect_lines({ "Hello" })
    t.expect_cursor(1, 1)
  end)
end)
```

| Function | Does |
|---|---|
| `describe(name, fn)`, `it(name, fn)`, `pending(name)` | Group and declare cases |
| `before_each(fn)`, `after_each(fn)` | Run around every case in the block |
| `t.config(opts)` | Options passed to the plugin's `setup()` for this block (or file) |
| `t.buffer(lines, { name =, cursor = })` | Open a file holding `lines`. `name` sets the filetype (default `test.txt`); `cursor` is `{ row, col }`, row 1-based, col a 0-based byte |
| `t.feed(keys, { wait = ms })` | Type keys: `"dd"`, `"<C-o>"`, `":Join 3<CR>"`. A space types `<Space>` |
| `t.feed({ keys1, keys2 })` | Type batches with a short idle between them. For prompts and pickers, which open a tick later and take every key until closed: `t.feed({ ":Theme<CR>", "<Down><CR>" })` |
| `t.type(text)`, `t.literal(text)` | Type text literally (`<` becomes `<lt>`) |
| `t.wait(ms)` | Let rift idle (timers, jobs, CursorHold) |
| `t.wait_until(cond, timeout_ms, step_ms)` | Let rift idle until `cond()` is true, checking every `step_ms` (default 1000). Each check is a keypress and restarts rift's idle time, so for plugins driven by CursorHold a plain `t.wait(ms)` is safer |
| `t.lines()`, `t.line(n)`, `t.cursor()`, `t.mode()` | Read the editor |
| `t.messages(level)` | Notifications so far, `{ level, message }` |
| `t.buf()`, `t.win()`, `t.plugin()` | rift's Buf, Win, and the plugin's module table |
| `t.eq(expected, actual, what)`, `t.neq`, `t.ok(value, what)` | Assertions |
| `t.expect_lines`, `t.expect_cursor(row, col)`, `t.expect_mode` | Shorthands |
| `t.allow_errors()` | Don't fail the case on error notifications |

A case fails on a failed assertion, a Lua error, or **any error
notification**. That is how rift reports errors raised in a plugin's
handlers, commands and keymaps.

## How it works

`run.py` builds a throwaway `%APPDATA%/rift` holding only the plugin under
test and `harness/` (a rift plugin), so your real config is never read.
Each `it` runs in its own `rift-replay` process. `TEMP` points at a folder of
that case's own.

A replay script is fixed before rift starts, so the body of each `it` runs
twice:

1. **Collecting keys.** Every body runs once with nothing happening:
   `t.feed()` only records its keys, `t.lines()` returns `{}`, assertions
   pass. Code between feeds must cope with that (`tostring(x):match(...)`
   rather than `x:match(...)`).
2. **Running.** The body runs as a coroutine. Each `t.feed()` pauses it, the
   replay types the keys and then `<F12>`, which the harness maps in every
   mode to carry on. So a test can't use `<F12>` itself.

Expected results are meant to be what Neovim does for the same keys, where
the plugin copies a Neovim feature. Check with `nvim --clean --headless`.
