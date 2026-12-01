-- Offline regression test suite for rex-blockyank.
-- Run cleanly with:
--   rex do tests/run.lua
-- (Also compatible with standalone lua5.1 / luajit — zero external dependencies.)

local function script_dir()
  local info = debug.getinfo(1, "S")
  local src = info and info.source or ""
  if src:sub(1, 1) == "@" then
    src = src:sub(2)
  end
  return src:match("^(.*)[/\\][^/\\]+$") or "."
end

local TESTS_DIR = script_dir()
local REPO_ROOT = TESTS_DIR:match("^(.*)[/\\][^/\\]+$") or "."

-- Ensure fixtures can be required cleanly without pre-seeding lua/ (so we test root shim too!)
package.path = TESTS_DIR .. "/?.lua;" .. TESTS_DIR .. "/?/init.lua;" .. REPO_ROOT .. "/?.lua;" .. REPO_ROOT .. "/?/init.lua;" .. (package.path or "")

local sample_views = require("fixtures.sample_views")
local sample_blocks = require("fixtures.sample_blocks")

-- Save real global `rex` if executed under `rex do` so we never touch the live server.
local saved_rex = _G.rex

local stats = {
  passed = 0,
  failed = 0,
  failures = {},
}

local function eq(actual, expected, msg)
  if actual ~= expected then
    error((msg or "assertion failed") .. "\n  expected: " .. tostring(expected) .. "\n  actual:   " .. tostring(actual), 2)
  end
end

local function ok(cond, msg)
  if not cond then
    error(msg or "expected truthy value", 2)
  end
end

local function contains(haystack, needle, msg)
  if type(haystack) ~= "string" or not haystack:find(needle, 1, true) then
    error((msg or "substring not found") .. "\n  needle:   " .. tostring(needle) .. "\n  haystack: " .. tostring(haystack), 2)
  end
end

local function not_contains(haystack, needle, msg)
  if type(haystack) == "string" and haystack:find(needle, 1, true) then
    error((msg or "unexpected substring found") .. "\n  needle:   " .. tostring(needle) .. "\n  haystack: " .. tostring(haystack), 2)
  end
end

local function test(name, fn)
  local success, err = pcall(fn)
  if success then
    stats.passed = stats.passed + 1
    print("  [PASS] " .. name)
  else
    stats.failed = stats.failed + 1
    stats.failures[#stats.failures + 1] = { name = name, err = tostring(err) }
    print("  [FAIL] " .. name .. "\n         " .. tostring(err))
  end
end

-- In-memory virtual filesystem helper for io.open mocking
local function make_vfs(files)
  return function(path, _mode)
    local content = files[path]
    if content == nil then
      return nil, "no such file: " .. tostring(path)
    end
    local pos = 1
    local len = #content
    return {
      read = function(_self, n)
        if pos > len then
          return nil
        end
        if type(n) == "number" then
          local chunk = content:sub(pos, pos + n - 1)
          pos = pos + #chunk
          return chunk
        end
        local rest = content:sub(pos)
        pos = len + 1
        return rest
      end,
      close = function() end,
    }
  end
end

-- Helper to construct a callable table matching real Rex's `rex.exec` (`type == "table"` + `__call` + `.start`)
local function make_callable_exec(fn)
  return setmetatable({
    start = function()
      error("unexpected rex.exec.start call in test")
    end,
  }, {
    __call = function(_self, argv, opts)
      return fn(argv, opts)
    end,
  })
end

-- Build a controllable offline mock `rex` global matching real Rex types
local function install_mock_rex(overrides)
  overrides = overrides or {}
  local logs = {}
  local actions = {}
  local action_reg_count = 0
  local bindings = {}
  local unbinds = {}
  local exec_calls = {}
  local server_status_calls = 0

  local exec_impl = overrides.exec or function(argv, opts)
    exec_calls[#exec_calls + 1] = { argv = argv, opts = opts }
    if argv[1] == "/usr/bin/uname" or argv[1] == "uname" then
      return { ok = true, code = 0, stdout = "Darwin\n", stderr = "" }
    end
    return { ok = true, code = 0, stdout = "", stderr = "" }
  end

  local mock = {
    logs = logs,
    actions = actions,
    get_action_reg_count = function() return action_reg_count end,
    get_server_status_calls = function() return server_status_calls end,
    bindings = bindings,
    unbinds = unbinds,
    exec_calls = exec_calls,
    log = function(level, msg)
      logs[#logs + 1] = { level = level, msg = msg }
    end,
    action = function(def)
      action_reg_count = action_reg_count + 1
      actions[def.name] = def
    end,
    bind = function(chord, target)
      bindings[chord] = target
    end,
    unbind = function(chord)
      unbinds[#unbinds + 1] = chord
      bindings[chord] = nil
    end,
    call = overrides.call or function(method, _params)
      if method == "server.status" then
        server_status_calls = server_status_calls + 1
        return { host_id = sample_views.LOCAL_HOST_ID, api_revision = 24 }
      elseif method == "session.attach_all" then
        return { sessions = sample_views.sessions }
      elseif method == "session.list" then
        return { sessions = sample_views.sessions }
      end
      return nil
    end,
    session = {
      view = overrides.session_view or function(params)
        return sample_views.views[params.session_id]
      end,
    },
    block = {
      call = overrides.block_call or function(_creator, method, params)
        local b = sample_blocks.blocks[params.block_id]
        if b and b[method] then
          return b[method]
        end
        if method == "program_resume_records" or method == "program_status" then
          return { records = {} }
        end
        return nil
      end,
    },
    -- Real Rex exposes `rex.exec` as a callable table (`type == "table"` with `__call` + `.start`)
    exec = make_callable_exec(exec_impl),
  }

  if not overrides.no_ui then
    mock.ui = {
      pick = overrides.pick or function(_opts)
        return nil, "cancelled"
      end,
    }
  end

  _G.rex = mock
  return mock
end

-- =============================================================================
-- 1. Root shim & zero side effects on require()
-- =============================================================================
print("\n[Suite 1] Packaging & Root Shim")

local plugin
test("root init.lua loads lua/rex_blockyank with zero side effects and idempotent package.path", function()
  local mock = install_mock_rex()
  eq(type(mock.exec), "table", "mock rex.exec must be a callable table matching real Rex")
  local path_before = package.path
  local fn, load_err = loadfile(REPO_ROOT .. "/init.lua")
  ok(fn ~= nil, "loadfile root init.lua failed: " .. tostring(load_err))
  plugin = fn()
  ok(type(plugin) == "table", "root init.lua must return module table")
  ok(type(plugin.setup) == "function", "module must expose setup()")
  ok(type(plugin._internal) == "table", "module must expose _internal")

  -- Zero side effects on require
  eq(mock.get_action_reg_count(), 0, "require() must not register actions before setup()")
  eq(mock.get_server_status_calls(), 0, "require() must not call server.status")
  local bind_count = 0
  for _ in pairs(mock.bindings) do bind_count = bind_count + 1 end
  eq(bind_count, 0, "require() must not bind keys before setup()")

  local path_after_1 = package.path
  contains(path_after_1, REPO_ROOT .. "/lua/?.lua", "shim should prepend lua/?.lua")
  local fn2 = assert(loadfile(REPO_ROOT .. "/init.lua"))
  local plugin2 = fn2()
  eq(plugin2, plugin, "subsequent loads must return cached module")
  eq(package.path, path_after_1, "package.path must remain idempotent across reloads")
  ok(path_before ~= nil)
end)

local collect = plugin._internal.collect
local enrich = plugin._internal.enrich
local formatter = plugin._internal.format
local clipboard = plugin._internal.clipboard

-- =============================================================================
-- 2. Tree Traversal & Hybrid B1+B2 Collector
-- =============================================================================
print("\n[Suite 2] Session Tree Traversal & Picker Collector")

test("traverses splits, floating, minimized, zoomed, filters non-terminal blocks, handles CJK & && labels", function()
  local entries = {}
  local ctx = { block_id = "block:00000000-0000-4000-8000-000000000001" }
  for i = 1, #sample_views.sessions do
    local s = sample_views.sessions[i]
    local list = collect.traverse_session_view(s, sample_views.views[s.session_id], ctx, sample_views.LOCAL_HOST_ID)
    for j = 1, #list do
      entries[#entries + 1] = list[j]
    end
  end

  -- Total terminal blocks across 4 sessions:
  -- dev/docs & notes: 2 tiled (1 fs filtered) + 1 floating + 1 minimized (2 onboarding/tunnel filtered) = 4
  -- dev/unnamed: 1
  -- ops/多模块并行构建: 2
  -- ops/logs && alerts: 1
  -- work/服务端: 2
  -- work/web ui: 1
  -- side project/sandbox: 1
  eq(#entries, 12, "expected 12 terminal blocks after filtering fs/onboarding/tunnel")

  -- Layout-tree order in dev/docs & notes (block_id order differs from raw blocks[] order!)
  eq(entries[1].block_id, "block:00000000-0000-4000-8000-000000000001")
  eq(entries[1].pane_index, 1)
  eq(entries[1].pane_count, 4)
  eq(entries[1].is_current, true)
  eq(entries[1].is_active_window, true)
  eq(entries[1].is_focused, true)
  eq(entries[1].is_floating, false)

  eq(entries[2].block_id, "block:00000000-0000-4000-8000-000000000002")
  eq(entries[2].pane_index, 2)
  eq(entries[2].is_remote, true)

  eq(entries[3].block_id, "block:00000000-0000-4000-8000-000000000003")
  eq(entries[3].is_floating, true)
  eq(entries[3].is_minimized, false)

  eq(entries[4].block_id, "block:00000000-0000-4000-8000-000000000004")
  eq(entries[4].is_floating, true)
  eq(entries[4].is_minimized, true)

  -- Unnamed window falls back to short window_id suffix
  eq(entries[5].window_label, "aa11bb")

  -- CJK zoomed tab
  eq(entries[6].window_label, "多模块并行构建")
  eq(entries[6].is_zoomed, false)
  eq(entries[7].is_zoomed, true)

  -- `logs && alerts` active tab
  eq(entries[8].window_label, "logs && alerts")
  eq(entries[8].is_active_window, true)

  -- CJK `服务端` 2-pane split
  eq(entries[9].window_label, "服务端")
  eq(entries[9].pane_index, 1)
  eq(entries[10].pane_index, 2)

  -- Session label with space
  eq(entries[12].session_label, "side project")
end)

test("collect_sessions uses session.attach_all first and falls back to session.list on failure", function()
  local calls = {}
  local sessions, used_aa = collect.collect_sessions({
    call = function(method, params)
      calls[#calls + 1] = { method = method, params = params }
      if method == "session.attach_all" then
        eq(params.event_scope, "session")
        return { sessions = sample_views.sessions }
      end
      error("should not call session.list when attach_all succeeds")
    end,
  })
  eq(used_aa, true)
  eq(#sessions, 4)
  eq(#calls, 1)

  -- Fallback path when attach_all errors
  local calls2 = {}
  local sessions2, used_aa2 = collect.collect_sessions({
    call = function(method)
      calls2[#calls2 + 1] = method
      if method == "session.attach_all" then
        error("unsupported")
      end
      if method == "session.list" then
        return { sessions = sample_views.sessions }
      end
      return nil
    end,
  })
  eq(used_aa2, false)
  eq(#sessions2, 4)
  eq(calls2[1], "session.attach_all")
  eq(calls2[2], "session.list")
end)

test("Hybrid B1+B2 eager vs degraded eager_process_limit, 2000-item cap, unique IDs, and valid icons", function()
  local proc_calls = 0
  local api = {
    call = function(method)
      if method == "session.attach_all" then
        return { sessions = sample_views.sessions }
      end
      return { sessions = {} }
    end,
    session_view = function(params)
      return sample_views.views[params.session_id]
    end,
    block_call = function(_creator, method, params)
      if method == "process" then
        proc_calls = proc_calls + 1
        local b = sample_blocks.blocks[params.block_id]
        return b and b.process or { foreground = { pid = 1, name = "zsh", cwd = "/home/alice" }, home = "/home/alice" }
      end
      return nil
    end,
  }

  -- Eager mode (12 <= 80)
  local res_eager = collect.collect_all(
    { eager_process_limit = 80 },
    { block_id = "block:00000000-0000-4000-8000-000000000001" },
    api,
    sample_views.LOCAL_HOST_ID
  )
  eq(res_eager.eager, true)
  eq(proc_calls, 12)

  local items, by_id = collect.build_picker_items(res_eager.entries)
  eq(#items, 12)
  eq(items[1].icon, "code", "agy must get code icon")
  eq(items[1].detail, "current")
  contains(items[1].subtitle, "agy · ~", "eager subtitle should show foreground prog and shortened cwd")
  eq(items[2].icon, "server", "remote host block must get server icon even for zsh")
  eq(items[3].detail, "float")
  eq(items[4].detail, "minimized")
  eq(items[7].detail, "zoomed")
  eq(items[8].detail, "active")

  -- All icons must be within Rex's allowed subset
  for i = 1, #items do
    ok(collect.VALID_ICONS[items[i].icon], "invalid icon: " .. tostring(items[i].icon))
    ok(by_id[items[i].id] ~= nil, "by_id mapping missing for " .. tostring(items[i].id))
  end

  -- Degraded mode (12 > 5)
  proc_calls = 0
  local res_deg = collect.collect_all({ eager_process_limit = 5 }, nil, api, sample_views.LOCAL_HOST_ID)
  eq(res_deg.eager, false)
  eq(proc_calls, 0, "degraded mode must skip eager process RPCs")
  local deg_items = collect.build_picker_items(res_deg.entries)
  contains(deg_items[1].subtitle, "shell · ", "degraded subtitle falls back to block label + short id")

  -- Hard 2000-item cap + duplicate ID deduplication
  local huge = {}
  for i = 1, 2050 do
    huge[i] = {
      session_id = "session:s1",
      session_label = "s1",
      window_label = "w1",
      pane_index = i,
      pane_count = 2050,
      block_id = (i <= 3) and "block:dup-same-id" or ("block:id-" .. tostring(i)),
      block_label = "shell",
    }
  end
  local capped = collect.build_picker_items(huge)
  eq(#capped, 2000, "picker items must be hard-capped at 2000")
  local seen = {}
  for i = 1, #capped do
    ok(not seen[capped[i].id], "duplicate picker id emitted: " .. tostring(capped[i].id))
    seen[capped[i].id] = true
  end
end)

-- =============================================================================
-- 3. Pure-Lua Formatter
-- =============================================================================
print("\n[Suite 3] Pure-Lua Reference & Snapshot Formatter")

test("default agent format emits exact winning format with read screen, tail -n 80, and absolute transcript path", function()
  local ref = formatter.format_ref({
    session_label = "work",
    window_label = "服务端",
    pane_index = 2,
    block_id = "block:00000000-0000-4000-8000-000000000010",
    program = "claude",
    agent = "claude",
    cwd = "/home/alice/dev/demo-app",
    home = "/home/alice",
    transcript_path = "/home/alice/.claude/projects/-home-alice-dev-demo-app/66666666-6666-4666-8666-666666666666.jsonl",
    transcript_lines = 2362,
  }, { capture_lines = 80, include_transcript = true, include_cwd = false })

  eq(
    ref,
    "[rex: work/服务端 #2 | claude | read screen: `rex capture -s block:00000000-0000-4000-8000-000000000010 -b block:00000000-0000-4000-8000-000000000010 --trim | tail -n 80` | transcript: /home/alice/.claude/projects/-home-alice-dev-demo-app/66666666-6666-4666-8666-666666666666.jsonl (2362L, read tail)]"
  )
  not_contains(ref, "cwd:", "include_cwd defaults to false")
  not_contains(ref, "~/", "transcript path must never contain ~/")
end)

test("shell without transcript, include_transcript=false, include_cwd=true, compact, snapshot, custom, no tilde", function()
  local shell_ref = formatter.format_ref({
    session_label = "ops",
    window_label = "logs && alerts",
    pane_index = 1,
    block_id = "block:00000000-0000-4000-8000-000000000008",
    program = "fish",
    cwd = "/Volumes/Data/ops/service-a",
  }, {})
  eq(
    shell_ref,
    "[rex: ops/logs && alerts #1 | fish | read screen: `rex capture -s block:00000000-0000-4000-8000-000000000008 -b block:00000000-0000-4000-8000-000000000008 --trim | tail -n 80`]"
  )
  not_contains(shell_ref, "transcript:")

  -- include_transcript = false hides transcript even if present
  local no_tr = formatter.format_ref({
    session_label = "work",
    window_label = "api",
    pane_index = 1,
    block_id = "block:abc",
    agent = "agy",
    transcript_path = "/home/alice/.gemini/antigravity-cli/brain/u1/.system_generated/logs/transcript.jsonl",
    transcript_lines = 42,
  }, { include_transcript = false })
  not_contains(no_tr, "transcript:")

  -- include_cwd = true places cwd AFTER read screen command
  local with_cwd = formatter.format_ref({
    session_label = "work",
    window_label = "api",
    pane_index = 1,
    block_id = "block:abc",
    agent = "agy",
    cwd = "/home/alice/dev/demo-api",
    transcript_path = "/home/alice/tr.jsonl",
    transcript_lines = 10,
  }, { include_cwd = true })
  local pos_screen = with_cwd:find("read screen:", 1, true)
  local pos_cwd = with_cwd:find("cwd: /home/alice/dev/demo-api", 1, true)
  ok(pos_screen and pos_cwd and pos_cwd > pos_screen, "cwd must appear after read screen command")

  -- Never emits `~` in transcript path (expands using home if accidentally passed, drops if unexpandable)
  local expanded = formatter.format_ref({
    session_label = "s",
    window_label = "w",
    pane_index = 1,
    block_id = "block:1",
    agent = "claude",
    home = "/home/alice",
    transcript_path = "~/.claude/projects/x/u.jsonl",
    transcript_lines = 5,
  }, {})
  contains(expanded, "transcript: /home/alice/.claude/projects/x/u.jsonl (5L, read tail)")
  not_contains(expanded, "~/")

  local dropped_tilde = formatter.format_ref({
    session_label = "s",
    window_label = "w",
    pane_index = 1,
    block_id = "block:1",
    agent = "claude",
    transcript_path = "~/.claude/projects/x/u.jsonl",
  }, {})
  not_contains(dropped_tilde, "transcript:")

  -- Compact format
  local compact = formatter.format_ref({
    session_label = "dev",
    window_label = "main",
    pane_index = 1,
    block_id = "block:999",
    program = "fish",
  }, { format = "compact" })
  eq(compact, "[rex: dev/main #1 | fish | block:999]")

  -- Snapshot format (last N lines, trailing blanks stripped)
  local many_lines = {}
  for i = 1, 100 do
    many_lines[i] = "line-" .. tostring(i)
  end
  many_lines[101] = ""
  many_lines[102] = "   "
  local snap = formatter.format_snapshot({
    session_label = "dev",
    window_label = "main",
    pane_index = 1,
    block_id = "block:999",
    program = "fish",
  }, table.concat(many_lines, "\n"), { snapshot_lines = 3 })
  eq(snap, '<rex-screen target="dev/main #1 | fish | block:999">\nline-98\nline-99\nline-100\n</rex-screen>')

  -- Custom formatter function
  local custom = formatter.format_ref({
    session_label = "dev",
    window_label = "main",
    pane_index = 1,
    block_id = "block:999",
    program = "agy",
  }, {
    format = function(info)
      return "CUSTOM:" .. info.block_id .. ":" .. info.program
    end,
  })
  eq(custom, "CUSTOM:block:999:agy")
end)

-- =============================================================================
-- 4. Enrichment Chain (OSC 7577, lsof/ps Fallbacks, Transcript Resolvers)
-- =============================================================================
print("\n[Suite 4] Lazy Enrichment & Multi-Agent Transcript Resolution")

test("OSC 7577 hits for agy, claude, codex, opencode, pi + cwd mismatch & APFS /volumes case fix", function()
  local agy_tr = "/home/alice/.gemini/antigravity-cli/brain/11111111-1111-4111-8111-111111111111/.system_generated/logs/transcript.jsonl"
  local claude_tr = "/home/alice/.claude/projects/-Volumes-Data-v1-2-demo-app/66666666-6666-4666-8666-666666666666.jsonl"
  local codex_tr = "/home/alice/.codex/sessions/2026/11/30/rollout-2026-11-30T10-00-00-77777777-7777-4777-8777-777777777777.jsonl"
  local pi_tr = "/home/alice/.pi/agent/sessions/--home-alice-pi--/2026-11-30T10-00-00Z_88888888-8888-4888-8888-888888888888.jsonl"

  local vfs = make_vfs({
    [agy_tr] = "l1\nl2\nl3\n",
    [claude_tr] = "c1\nc2\nc3\nc4", -- no trailing newline -> 4 lines
    [codex_tr] = "x1\nx2\n",
    [pi_tr] = "p1\n",
  })

  local find_calls = {}
  local function make_deps(block_map)
    return {
      block_call = function(_creator, method, params)
        local b = block_map[params.block_id]
        return b and b[method] or { records = {} }
      end,
      exec = function(argv)
        find_calls[#find_calls + 1] = argv
        if argv[1] == "/usr/bin/find" and argv[2] == "/home/alice/.codex/sessions" then
          return { ok = true, code = 0, stdout = codex_tr .. "\n" }
        end
        if argv[1] == "/usr/bin/find" and argv[2] == "/home/alice/.pi/agent/sessions" then
          return { ok = true, code = 0, stdout = pi_tr .. "\n" }
        end
        return { ok = true, code = 0, stdout = "" }
      end,
      open = vfs,
      getenv = function() return "/home/alice" end,
    }
  end

  -- 1. agy OSC 7577 (prefers resume.cwd with dot segment over stale fg.cwd)
  local agy_info = enrich.enrich_pane({
    session_id = "s1", session_label = "dev", window_label = "docs & notes", pane_index = 1,
    block_id = "block:00000000-0000-4000-8000-000000000001",
  }, {}, make_deps(sample_blocks.blocks))
  eq(agy_info.agent, "agy")
  eq(agy_info.source, "osc7577")
  eq(agy_info.cwd, "/home/alice/.config/demo-app", "must prefer resume.cwd when fg.cwd mismatches")
  eq(agy_info.transcript_path, agy_tr)
  eq(agy_info.transcript_lines, 3)

  -- 2. claude OSC 7577 (encodes `.` & `/` -> `-` and resolves `/volumes` -> `/Volumes` without running find!)
  find_calls = {}
  local claude_info = enrich.enrich_pane({
    session_id = "s3", session_label = "work", window_label = "服务端", pane_index = 2,
    block_id = "block:00000000-0000-4000-8000-000000000010",
  }, {}, make_deps(sample_blocks.blocks))
  eq(claude_info.agent, "claude")
  eq(claude_info.source, "osc7577")
  eq(claude_info.transcript_path, claude_tr)
  eq(claude_info.transcript_lines, 4)
  eq(#find_calls, 0, "targeted Claude encoding + /Volumes variant must hit without invoking find")

  -- 3. codex OSC 7577 (date-sharded rollout-*-<uuid>.jsonl)
  local extra_blocks = {
    ["block:codex"] = {
      process = { foreground = { pid = 2001, name = "codex", cwd = "/home/alice/app" }, home = "/home/alice" },
      program_resume_records = {
        records = {
          {
            owner = { pid = 2001, name = "codex" },
            rule = "codex",
            chosen = true,
            command = { "codex", "resume", "77777777-7777-4777-8777-777777777777" },
          },
        },
      },
    },
    ["block:opencode"] = {
      process = { foreground = { pid = 2002, name = "opencode", cwd = "/home/alice/app" }, home = "/home/alice" },
      program_resume_records = {
        records = {
          {
            owner = { pid = 2002, name = "opencode" },
            rule = "opencode",
            chosen = true,
            command = { "opencode", "--session", "ses_demo123" },
          },
        },
      },
    },
    ["block:pi"] = {
      process = { foreground = { pid = 2003, name = "pi", cwd = "/home/alice/pi" }, home = "/home/alice" },
      program_resume_records = {
        records = {
          {
            owner = { pid = 2003, name = "pi" },
            rule = "pi",
            chosen = true,
            command = { "pi", "--session", "88888888-8888-4888-8888-888888888888" },
          },
        },
      },
    },
  }

  local codex_info = enrich.enrich_pane({ session_id = "s", block_id = "block:codex", pane_index = 1 }, {}, make_deps(extra_blocks))
  eq(codex_info.agent, "codex")
  eq(codex_info.agent_session_id, "77777777-7777-4777-8777-777777777777")
  eq(codex_info.transcript_path, codex_tr)
  eq(codex_info.transcript_lines, 2)

  -- 4. opencode OSC 7577 (sqlite-backed: records agent_session_id, omits fabricated transcript path)
  local oc_info = enrich.enrich_pane({ session_id = "s", block_id = "block:opencode", pane_index = 1 }, {}, make_deps(extra_blocks))
  eq(oc_info.agent, "opencode")
  eq(oc_info.agent_session_id, "ses_demo123")
  eq(oc_info.transcript_path, nil)

  -- 5. pi OSC 7577
  local pi_info = enrich.enrich_pane({ session_id = "s", block_id = "block:pi", pane_index = 1 }, {}, make_deps(extra_blocks))
  eq(pi_info.agent, "pi")
  eq(pi_info.transcript_path, pi_tr)
  eq(pi_info.transcript_lines, 1)

  -- 6. claude bounded -maxdepth 2 fallback when cwd moved or differs from encoded project dir
  local moved_claude_tr = "/home/alice/.claude/projects/-other-moved-dir/66666666-6666-4666-8666-666666666666.jsonl"
  local vfs_moved = make_vfs({ [moved_claude_tr] = "m1\nm2\n" })
  local claude_find_argv = nil
  local moved_info = enrich.enrich_pane({
    session_id = "s3", block_id = "block:00000000-0000-4000-8000-000000000010", pane_index = 2,
  }, {}, {
    block_call = function(_c, m, p) return sample_blocks.blocks[p.block_id][m] end,
    exec = function(argv)
      claude_find_argv = argv
      return { ok = true, code = 0, stdout = moved_claude_tr .. "\n" }
    end,
    open = vfs_moved,
    getenv = function() return "/home/alice" end,
  })
  eq(claude_find_argv[1], "/usr/bin/find")
  eq(claude_find_argv[3], "-maxdepth")
  eq(claude_find_argv[4], "2")
  eq(moved_info.transcript_path, moved_claude_tr)
  eq(moved_info.transcript_lines, 2)
end)

test("agy without OSC 7577 prefers lsof presence lock (/new), maps child->root, and falls back to ps", function()
  local root_uuid = "22222222-2222-4222-8222-222222222222"
  local child_uuid = "33333333-3333-4333-8333-333333333333"
  local ps_uuid = "44444444-4444-4444-8444-444444444444"
  local root_tr = "/home/alice/.gemini/antigravity-cli/brain/" .. root_uuid .. "/.system_generated/logs/transcript.jsonl"
  local child_tr = "/home/alice/.gemini/antigravity-cli/brain/" .. child_uuid .. "/.system_generated/logs/transcript.jsonl"
  local ps_tr = "/home/alice/.gemini/antigravity-cli/brain/" .. ps_uuid .. "/.system_generated/logs/transcript.jsonl"

  local vfs = make_vfs({
    [root_tr] = "r1\nr2\n",
    [child_tr] = '{"content":"sender=' .. root_uuid .. ' priority=HIGH"}\n',
    [ps_tr] = "p1\np2\np3\n",
  })

  -- Case A: lsof presence lock beats stale ps argv (e.g. after `/new`)
  local exec_order = {}
  local info_lsof = enrich.enrich_pane({
    session_id = "s3", session_label = "work", window_label = "服务端", pane_index = 1,
    block_id = "block:00000000-0000-4000-8000-000000000009",
  }, {}, {
    block_call = function(_c, m, p) return sample_blocks.blocks[p.block_id][m] end,
    exec = function(argv)
      exec_order[#exec_order + 1] = argv[1]
      if argv[1] == "/usr/sbin/lsof" then
        return {
          ok = true,
          code = 0,
          stdout = "n/home/alice/.gemini/antigravity-cli/brain/" .. child_uuid .. "\n"
            .. "n/home/alice/.gemini/antigravity-cli/presence/" .. root_uuid .. ".lock\n",
        }
      end
      return { ok = true, code = 0, stdout = "agy --conversation " .. ps_uuid .. "\n" }
    end,
    open = vfs,
    getenv = function() return "/home/alice" end,
  })
  eq(exec_order[1], "/usr/sbin/lsof", "agy must prefer lsof first to catch /new sessions")
  eq(#exec_order, 1, "should short-circuit without calling ps once lsof succeeds")
  eq(info_lsof.agent_session_id, root_uuid)
  eq(info_lsof.transcript_path, root_tr)

  -- Case B: lsof only sees brain/<child> -> maps child->root via transcript header sender=
  local info_child = enrich.enrich_pane({
    session_id = "s3", block_id = "block:00000000-0000-4000-8000-000000000009", pane_index = 1,
  }, {}, {
    block_call = function(_c, m, p) return sample_blocks.blocks[p.block_id][m] end,
    exec = function(argv)
      if argv[1] == "/usr/sbin/lsof" then
        return { ok = true, code = 0, stdout = "n/home/alice/.gemini/antigravity-cli/brain/" .. child_uuid .. "\n" }
      end
      return { ok = false, code = 1, stdout = "" }
    end,
    open = vfs,
    getenv = function() return "/home/alice" end,
  })
  eq(info_child.agent_session_id, root_uuid, "child agy brain must map to root conversation UUID")
  eq(info_child.transcript_path, root_tr)

  -- Case C: lsof unavailable (nil) -> falls back to lsof on PATH -> fails -> falls back to /bin/ps
  local order_c = {}
  local info_ps = enrich.enrich_pane({
    session_id = "s3", block_id = "block:00000000-0000-4000-8000-000000000009", pane_index = 1,
  }, {}, {
    block_call = function(_c, m, p) return sample_blocks.blocks[p.block_id][m] end,
    exec = function(argv)
      order_c[#order_c + 1] = argv[1]
      if argv[1] == "/usr/sbin/lsof" or argv[1] == "lsof" then
        return nil, "not found"
      end
      if argv[1] == "/bin/ps" then
        return { ok = true, code = 0, stdout = "/opt/homebrew/bin/agy --conversation " .. ps_uuid .. "\n" }
      end
      return nil, "err"
    end,
    open = vfs,
    getenv = function() return "/home/alice" end,
  })
  eq(order_c[1], "/usr/sbin/lsof")
  eq(order_c[2], "lsof")
  eq(order_c[3], "/bin/ps")
  eq(info_ps.agent_session_id, ps_uuid)
  eq(info_ps.source, "ps")
  eq(info_ps.transcript_path, ps_tr)
  eq(info_ps.transcript_lines, 3)
end)

test("kimi uses ps first and scopes wire.jsonl lookup to session_<uuid> at maxdepth 2", function()
  local kimi_uuid = "99999999-9999-4999-8999-999999999999"
  local sdir = "/home/alice/.kimi-code/sessions/wd_demo-app_a1b2c3d4e5f6/session_" .. kimi_uuid
  local wire = sdir .. "/agents/main/wire.jsonl"
  local vfs = make_vfs({ [wire] = "k1\nk2\nk3\nk4\nk5\n" })

  local cmds = {}
  local info = enrich.enrich_pane({
    session_id = "s1", block_id = "block:kimi", pane_index = 1,
  }, {}, {
    block_call = function(_c, m)
      if m == "process" then
        return { foreground = { pid = 3333, name = "kimi", cwd = "/home/alice/dev/demo-app" }, home = "/home/alice" }
      end
      return { records = {} }
    end,
    exec = function(argv)
      cmds[#cmds + 1] = argv
      if argv[1] == "/bin/ps" then
        return { ok = true, code = 0, stdout = "kimi --session " .. kimi_uuid .. "\n" }
      end
      if argv[1] == "/usr/bin/find" then
        eq(argv[2], "/home/alice/.kimi-code/sessions")
        eq(argv[3], "-maxdepth")
        eq(argv[4], "2")
        eq(argv[5], "-type")
        eq(argv[6], "d")
        eq(argv[7], "-name")
        eq(argv[8], "session_" .. kimi_uuid)
        return { ok = true, code = 0, stdout = sdir .. "\n" }
      end
      return { ok = false, code = 1, stdout = "" }
    end,
    open = vfs,
    getenv = function() return "/home/alice" end,
  })
  eq(cmds[1][1], "/bin/ps", "kimi must try fast ps before lsof")
  eq(info.agent, "kimi")
  eq(info.transcript_path, wire)
  eq(info.transcript_lines, 5)
end)

test("stale program_status and stale program_resume_records are strictly ignored when owner.pid ~= fg.pid", function()
  local b = sample_blocks.blocks["block:00000000-0000-4000-8000-000000000011"]
  -- Direct check on get_valid_program_status
  eq(enrich.get_valid_program_status(b.program_status, 95621, "fish"), nil, "stale pid 95893 must be rejected for fg pid 95621")
  ok(enrich.get_valid_program_status(b.program_status, 95893, "agy") ~= nil, "matching pid 95893 must be accepted")

  -- Full enrich on plain fish with stale program_status
  local info = enrich.enrich_pane({
    session_id = "s3",
    session_label = "work",
    window_label = "web ui",
    pane_index = 1,
    block_id = "block:00000000-0000-4000-8000-000000000011",
    program_status = b.program_status,
  }, {}, {
    block_call = function(_c, m, p) return sample_blocks.blocks[p.block_id][m] end,
    exec = function() error("should not exec ps/lsof on plain fish shell") end,
    open = make_vfs({}),
    getenv = function() return "/home/alice" end,
  })
  eq(info.program, "fish")
  eq(info.agent, nil, "stale program_status/resume must not turn fish into agy")
  eq(info.program_status, nil)
  eq(info.transcript_path, nil)
end)

test("pure-Lua count_lines handles empty, multi-chunk (>64KB), and missing trailing newline", function()
  local big_lines = {}
  for i = 1, 2000 do
    big_lines[i] = string.rep("x", 40) -- ~82KB total, spans multiple 64KB reads
  end
  local vfs = make_vfs({
    ["/empty"] = "",
    ["/one_no_nl"] = "hello",
    ["/two_nl"] = "a\nb\n",
    ["/big"] = table.concat(big_lines, "\n") .. "\n",
  })
  eq(enrich.count_lines("/empty", vfs), 0)
  eq(enrich.count_lines("/one_no_nl", vfs), 1)
  eq(enrich.count_lines("/two_nl", vfs), 2)
  eq(enrich.count_lines("/big", vfs), 2000)
  eq(enrich.count_lines("/missing", vfs), nil)
end)

-- =============================================================================
-- 5. Cross-Platform Clipboard Backends
-- =============================================================================
print("\n[Suite 5] Cross-Platform Clipboard")

test("default_exec works with real-Rex callable table `rex.exec` (type=='table' + __call) and macOS UTF-8 env", function()
  clipboard.reset_cache()
  local calls = {}
  local mock = install_mock_rex({
    exec = function(argv, opts)
      calls[#calls + 1] = { argv = argv, opts = opts }
      if argv[1] == "/usr/bin/uname" then
        return { ok = true, code = 0, stdout = "Darwin\n", stderr = "" }
      end
      if argv[1] == "/usr/bin/pbcopy" then
        return { ok = true, code = 0, stdout = "", stderr = "" }
      end
      return nil, "unexpected binary: " .. tostring(argv[1])
    end,
  })
  eq(type(mock.exec), "table", "rex.exec must be a callable table")

  -- Do NOT pass deps.exec so clipboard.copy exercises real default_exec -> _G.rex.exec!
  local payload = "[rex: work/服务端 #2 | logs && alerts | read screen: `rex capture`]"
  local success, backend = clipboard.copy(payload, {})
  eq(success, true, "clipboard.copy must succeed when rex.exec is a callable table")
  eq(backend, "pbcopy")
  eq(calls[1].argv[1], "/usr/bin/uname", "detect_platform must invoke uname via callable rex.exec")
  eq(calls[2].argv[1], "/usr/bin/pbcopy")
  eq(calls[2].opts.stdin, payload)
  eq(calls[2].opts.timeout, 3)
  eq(calls[2].opts.env.LC_ALL, false, "LC_ALL must be explicitly unset (false)")
  eq(calls[2].opts.env.LC_CTYPE, "UTF-8")
  eq(calls[2].opts.env.LANG, "en_US.UTF-8")
end)

test("Linux tries wl-copy -> xclip -> xsel with stdout=false, stderr=false and handles missing nil returns safely", function()
  local calls = {}
  local success, backend = clipboard.copy("hello", {}, {
    platform = "linux",
    getenv = function(k) return k == "WAYLAND_DISPLAY" and "wayland-0" or nil end,
    exec = function(argv, opts)
      calls[#calls + 1] = { argv = argv, opts = opts }
      if argv[1] == "wl-copy" then
        return nil, "wl-copy: executable file not found in PATH"
      elseif argv[1] == "xclip" then
        return { ok = false, code = 1, stderr = "Error: Can't open display" }
      elseif argv[1] == "xsel" then
        return { ok = true, code = 0 }
      end
      return nil, "unexpected"
    end,
  })
  eq(success, true)
  eq(backend, "xsel")
  eq(#calls, 3)
  eq(calls[1].argv[1], "wl-copy")
  eq(calls[2].argv[1], "xclip")
  eq(calls[2].argv[2], "-selection")
  eq(calls[2].argv[3], "clipboard")
  eq(calls[3].argv[1], "xsel")
  eq(calls[3].argv[2], "--clipboard")
  eq(calls[3].argv[3], "--input")
  for i = 1, 3 do
    eq(calls[i].opts.stdout, false, "Linux clipboard backend must disable stdout capture")
    eq(calls[i].opts.stderr, false, "Linux clipboard backend must disable stderr capture")
    eq(calls[i].opts.timeout, 3)
  end

  -- When all Linux backends are missing, return (false, err) without throwing
  local ok_none, err_none = clipboard.copy("hello", {}, {
    platform = "linux",
    getenv = function() return nil end,
    exec = function(argv) return nil, argv[1] .. ": not found" end,
  })
  eq(ok_none, false)
  contains(err_none, "clipboard write failed (linux)")
end)

test("Windows, WSL detection, and opts.clipboard_cmd override work cleanly", function()
  -- Windows: powershell.exe -> clip.exe fallback
  local win_calls = {}
  local ok_w, b_w = clipboard.copy("win-utf8-服务端", {}, {
    path_sep = "\\",
    exec = function(argv, opts)
      win_calls[#win_calls + 1] = { argv = argv, opts = opts }
      if argv[1] == "powershell.exe" then
        return nil, "not found"
      end
      return { ok = true, code = 0 }
    end,
  })
  eq(ok_w, true)
  eq(b_w, "clip.exe")
  eq(win_calls[1].argv[1], "powershell.exe")
  eq(win_calls[1].opts.stdout, false)
  eq(win_calls[1].opts.stderr, false)
  eq(win_calls[2].argv[1], "clip.exe")

  -- WSL detection via /proc/version
  local plat_wsl = clipboard.detect_platform({
    path_sep = "/",
    exec = function() return { ok = true, code = 0, stdout = "Linux\n" } end,
    open = make_vfs({ ["/proc/version"] = "Linux version 5.15.153.1-microsoft-standard-WSL2" }),
    getenv = function() return nil end,
  })
  eq(plat_wsl, "wsl")

  -- User clipboard_cmd override
  local ov_call = nil
  local ok_ov, b_ov = clipboard.copy("override", { clipboard_cmd = { "/custom/clip", "--copy" } }, {
    platform = "macos",
    exec = function(argv, opts)
      ov_call = { argv = argv, opts = opts }
      return { ok = true, code = 0 }
    end,
  })
  eq(ok_ov, true)
  eq(b_ov, "/custom/clip")
  eq(ov_call.argv[1], "/custom/clip")
  eq(ov_call.argv[2], "--copy")
  eq(ov_call.opts.stdin, "override")
end)

-- =============================================================================
-- 6. setup(), Idempotency, local_host_id Wiring, & Coroutine Yield Proof
-- =============================================================================
print("\n[Suite 6] setup() Contract, Guards, local_host_id, & Coroutine Yield Proof")

test("setup() is idempotent (0 duplicate rex.action calls), warns on unknown keys, and keeps keybinds opt-in", function()
  plugin._internal.reset_state()
  local mock = install_mock_rex()

  -- First setup: registers 4 actions once, 0 bindings, 0 live RPCs (server.status not called at load time)
  plugin.setup({ unknown_opt = 123 })
  eq(mock.get_action_reg_count(), 4, "first setup() must register 4 actions")
  eq(mock.get_server_status_calls(), 0, "setup() must not invoke live RPCs")
  ok(mock.actions.blockyank_pick ~= nil)
  ok(mock.actions.blockyank_current ~= nil)
  ok(mock.actions.blockyank_pick_multi ~= nil)
  ok(mock.actions.blockyank_snapshot ~= nil)
  for name, _ in pairs(mock.actions) do
    not_contains(name, ".", "action names must not contain dots")
  end

  local warned = false
  for i = 1, #mock.logs do
    if mock.logs[i].level == "warn" and mock.logs[i].msg:find("unknown_opt", 1, true) then
      warned = true
    end
  end
  ok(warned, "unknown option must emit rex.log('warn', ...)")

  local bcount = 0
  for _ in pairs(mock.bindings) do bcount = bcount + 1 end
  eq(bcount, 0, "keys must be strictly opt-in by default")

  -- Second setup with keys (idempotent: MUST invoke rex.action 0 additional times!)
  plugin.setup({
    keys = {
      pick = "alt+cmd+c",
      current = "alt+cmd+y",
      snapshot = false,
    },
  }, { amber_ctx = true })
  eq(mock.get_action_reg_count(), 4, "second setup() must invoke rex.action 0 additional times")
  eq(mock.bindings["alt+cmd+c"], "blockyank_pick")
  eq(mock.bindings["alt+cmd+y"], "blockyank_current")
  eq(mock.bindings["shift+cmd+c"], nil, "must never bind shift+cmd+c")

  -- Third setup moves keybinding cleanly without duplicate action registration or stale binding
  plugin.setup({
    keys = {
      pick = "alt+cmd+p",
    },
  })
  eq(mock.get_action_reg_count(), 4, "third setup() must invoke rex.action 0 additional times")
  eq(mock.bindings["alt+cmd+p"], "blockyank_pick")
  eq(mock.bindings["alt+cmd+c"], nil, "previous plugin binding should be unbound on re-setup")
end)

test("rex.ui == nil (API < rev 17) and ctx.block_id == nil degrade gracefully with zero crash", function()
  plugin._internal.reset_state()
  local mock = install_mock_rex({ no_ui = true })
  plugin.setup({})

  -- Picker warns cleanly instead of crashing
  mock.actions.blockyank_pick.run({ block_id = "block:1" })
  mock.actions.blockyank_pick_multi.run({ block_id = "block:1" })
  -- Current & snapshot with nil block_id are safe no-ops
  mock.actions.blockyank_current.run({})
  mock.actions.blockyank_current.run(nil)
  mock.actions.blockyank_snapshot.run({})
  ok(#mock.logs >= 4, "graceful guards should log warnings")
end)

test("lazy server.status wires local_host_id once: remote blocks get server icon and skip local ps/lsof", function()
  plugin._internal.reset_state()
  local seen_items = nil
  local local_probe_called = false
  local copied = nil

  local mock = install_mock_rex({
    pick = function(opts)
      seen_items = opts.items
      return nil, "cancelled"
    end,
    block_call = function(_creator, method, params)
      if params.block_id == "block:00000000-0000-4000-8000-000000000002" then
        -- Remote block running agy without OSC 7577: must NOT run local lsof/ps!
        if method == "process" then
          return { foreground = { pid = 77777, name = "agy", cwd = "/srv/remote" }, home = "/home/remote" }
        end
        return { records = {} }
      end
      local b = sample_blocks.blocks[params.block_id]
      return b and b[method] or { records = {} }
    end,
    exec = function(argv, opts)
      if argv[1] == "/usr/bin/uname" or argv[1] == "uname" then
        return { ok = true, code = 0, stdout = "Darwin\n" }
      end
      if argv[1] == "/usr/bin/pbcopy" then
        copied = opts.stdin
        return { ok = true, code = 0 }
      end
      if argv[1] == "/usr/sbin/lsof" or argv[1] == "/bin/ps" then
        local_probe_called = true
      end
      return { ok = false, code = 1, stdout = "" }
    end,
  })
  plugin.setup({ include_transcript = true })
  eq(mock.get_server_status_calls(), 0, "server.status must be lazy, not called in setup()")

  -- First action triggers server.status once and marks remote block #2 as server icon
  mock.actions.blockyank_pick.run({ block_id = "block:00000000-0000-4000-8000-000000000001" })
  eq(mock.get_server_status_calls(), 1)
  ok(seen_items ~= nil)
  eq(seen_items[2].id, "block:00000000-0000-4000-8000-000000000002")
  eq(seen_items[2].icon, "code", "coding agent keeps code icon; remote flag still tracked")

  -- Second action uses cached local_host_id (server.status NOT called again) and skips local lsof/ps on remote block
  mock.actions.blockyank_current.run({
    session_id = "session:10000000-0000-4000-8000-000000000001",
    block_id = "block:00000000-0000-4000-8000-000000000002",
  })
  eq(mock.get_server_status_calls(), 1, "local_host_id must be cached across action invocations")
  eq(local_probe_called, false, "remote block must never invoke local ps/lsof")
  contains(copied, "read screen: `rex capture -s block:00000000-0000-4000-8000-000000000002")
  not_contains(copied, "transcript:")
end)

test("COROUTINE PROOF: rex.ui.pick runs OUTSIDE pcall/xpcall (yields across gopher-lua frame cleanly)", function()
  plugin._internal.reset_state()
  local copied_payload = nil
  local mock = install_mock_rex({
    pick = function(opts)
      -- In Lua 5.1 / gopher-lua, coroutine.yield() throws
      -- "attempt to yield across metamethod/C-call boundary" if called inside pcall/xpcall!
      return coroutine.yield(opts)
    end,
    exec = function(argv, opts)
      if argv[1] == "/usr/bin/uname" or argv[1] == "uname" then
        return { ok = true, code = 0, stdout = "Darwin\n" }
      end
      if argv[1] == "/usr/bin/pbcopy" then
        copied_payload = opts.stdin
        return { ok = true, code = 0 }
      end
      return { ok = false, code = 1, stdout = "" }
    end,
  })
  plugin.setup({ include_transcript = false })

  -- Single pick via coroutine yield/resume
  local co = coroutine.create(function()
    mock.actions.blockyank_pick.run({
      session_id = "session:10000000-0000-4000-8000-000000000001",
      block_id = "block:00000000-0000-4000-8000-000000000001",
    })
  end)
  local ok1, pick_opts = coroutine.resume(co)
  ok(ok1, "blockyank_pick failed to yield (rex.ui.pick was likely wrapped in pcall!): " .. tostring(pick_opts))
  eq(coroutine.status(co), "suspended", "coroutine must suspend inside rex.ui.pick")
  eq(#pick_opts.items, 12)
  eq(pick_opts.items[2].icon, "server", "remote zsh block must get server icon via wired local_host_id")

  local ok2, err2 = coroutine.resume(co, "block:00000000-0000-4000-8000-000000000008")
  ok(ok2, "blockyank_pick resume failed: " .. tostring(err2))
  eq(coroutine.status(co), "dead")
  eq(
    copied_payload,
    "[rex: ops/logs && alerts #1 | agy | read screen: `rex capture -s block:00000000-0000-4000-8000-000000000008 -b block:00000000-0000-4000-8000-000000000008 --trim | tail -n 80`]"
  )

  -- Multi pick via coroutine yield/resume (joins references with `\n`)
  copied_payload = nil
  local co_m = coroutine.create(function()
    mock.actions.blockyank_pick_multi.run({})
  end)
  local ok_m1, pick_opts_m = coroutine.resume(co_m)
  ok(ok_m1, "blockyank_pick_multi failed to yield: " .. tostring(pick_opts_m))
  eq(pick_opts_m.multiple, true)

  local ok_m2, err_m2 = coroutine.resume(co_m, {
    "block:00000000-0000-4000-8000-000000000008",
    "block:00000000-0000-4000-8000-000000000011",
  })
  ok(ok_m2, "blockyank_pick_multi resume failed: " .. tostring(err_m2))
  contains(copied_payload, "[rex: ops/logs && alerts #1 | agy | read screen:")
  contains(copied_payload, "\n[rex: work/web ui #1 | fish | read screen:")
end)

test("blockyank_current and blockyank_snapshot (including blob_read tail jump on large scrollback)", function()
  plugin._internal.reset_state()
  local copied_payload = nil
  local blob_offsets = {}

  local mock = install_mock_rex({
    block_call = function(_creator, method, params)
      if method == "format" then
        -- Simulate >960 KiB scrollback returning id + total
        return { content = "old-head\n", id = 77, total = 1500000, eof = false }
      end
      if method == "blob_read" then
        blob_offsets[#blob_offsets + 1] = params.offset
        return {
          id = 77,
          data = "err line 1\nerr line 2\nerr line 3\n",
          total = 1500000,
          eof = true,
        }
      end
      local b = sample_blocks.blocks[params.block_id]
      if b and b[method] then
        return b[method]
      end
      return { records = {} }
    end,
    exec = function(argv, opts)
      if argv[1] == "/usr/bin/uname" or argv[1] == "uname" then
        return { ok = true, code = 0, stdout = "Darwin\n" }
      end
      if argv[1] == "/usr/bin/pbcopy" then
        copied_payload = opts.stdin
        return { ok = true, code = 0 }
      end
      return { ok = false, code = 1, stdout = "" }
    end,
  })
  plugin.setup({ include_transcript = false, snapshot_lines = 2 })

  -- blockyank_current
  mock.actions.blockyank_current.run({
    session_id = "session:10000000-0000-4000-8000-000000000003",
    block_id = "block:00000000-0000-4000-8000-000000000011",
  })
  eq(
    copied_payload,
    "[rex: work/web ui #1 | fish | read screen: `rex capture -s block:00000000-0000-4000-8000-000000000011 -b block:00000000-0000-4000-8000-000000000011 --trim | tail -n 80`]"
  )

  -- blockyank_snapshot with >960KiB blob_read tail seek
  copied_payload = nil
  mock.actions.blockyank_snapshot.run({
    session_id = "session:10000000-0000-4000-8000-000000000003",
    block_id = "block:00000000-0000-4000-8000-000000000011",
  })
  eq(#blob_offsets, 1)
  eq(blob_offsets[1], 1500000 - 131072, "snapshot must seek near tail via blob_read instead of reading from 0")
  eq(
    copied_payload,
    '<rex-screen target="work/web ui #1 | fish | block:00000000-0000-4000-8000-000000000011">\nerr line 2\nerr line 3\n</rex-screen>'
  )
end)

-- Restore real global `rex`
_G.rex = saved_rex

print(string.format("\nSummary: %d passed, %d failed", stats.passed, stats.failed))
if stats.failed > 0 then
  error(string.format("%d test(s) failed", stats.failed))
end
