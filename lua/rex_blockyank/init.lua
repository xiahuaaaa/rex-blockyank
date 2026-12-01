-- rex-blockyank: Pure-Lua Rex plugin for copying agent-ready pane references
-- and screen snapshots straight to the system clipboard.
--
-- Packaging & Safety Contracts:
--   * Zero side effects on `require()`.
--   * Idempotent `M.setup(opts, ctx?)` safe across `rex config check` & `reload`.
--   * Strictly opt-in keybindings (`opts.keys = nil` by default).
--   * Graceful guard when `rex.ui` is absent (API revision < 17).
--   * CRITICAL: `rex.ui.pick` is NEVER called inside `pcall`, `xpcall`, `rex.invoke`,
--     or a direct key-bound anonymous function (gopher-lua cannot yield across
--     protected frames). Pure helpers are wrapped in `pcall` instead.

local collect = require("rex_blockyank.collect")
local enrich = require("rex_blockyank.enrich")
local formatter = require("rex_blockyank.format")
local clipboard = require("rex_blockyank.clipboard")

local M = {}

local TERMINAL_CREATOR = collect.TERMINAL_CREATOR
local MAX_FORMAT_BYTES = 983040 -- 960 KiB Rex server ceiling
local SNAPSHOT_TAIL_BYTES = 131072 -- 128 KiB tail window when scrollback exceeds 960 KiB

local DEFAULTS = {
  capture_lines = 80,
  snapshot_lines = 60,
  include_transcript = true,
  include_cwd = false,
  format = "agent",
  eager_process_limit = 80,
  clipboard_cmd = nil,
  keys = nil,
}

local VALID_OPTS = {
  capture_lines = true,
  snapshot_lines = true,
  include_transcript = true,
  include_cwd = true,
  format = true,
  eager_process_limit = true,
  clipboard_cmd = true,
  keys = true,
}

local KEY_TO_ACTION = {
  pick = "blockyank_pick",
  current = "blockyank_current",
  pick_multi = "blockyank_pick_multi",
  snapshot = "blockyank_snapshot",
}

local state = {
  config = nil,
  bound_keys = {},
  registered_actions = {},
  actions_registered = false,
  host_id_probed = false,
  local_host_id = nil,
}

local function is_callable(v)
  local t = type(v)
  if t == "function" then
    return true
  end
  if t == "table" or t == "userdata" then
    local mt = getmetatable(v)
    return type(mt) == "table" and type(mt.__call) == "function"
  end
  return false
end

local function log(level, msg)
  if type(rex) == "table" and is_callable(rex.log) then
    pcall(rex.log, level, "[rex-blockyank] " .. tostring(msg))
  end
end

local function get_local_host_id()
  if state.host_id_probed then
    return state.local_host_id
  end
  state.host_id_probed = true
  if type(rex) ~= "table" or not is_callable(rex.call) then
    return nil
  end
  local ok_s, res = pcall(rex.call, "server.status")
  if ok_s and type(res) == "table" and type(res.host_id) == "string" and res.host_id ~= "" then
    state.local_host_id = res.host_id
  end
  return state.local_host_id
end

local function copy_config(opts)
  local cfg = {}
  for k, v in pairs(DEFAULTS) do
    cfg[k] = v
  end

  if opts == nil then
    return cfg
  end
  if type(opts) ~= "table" then
    log("warn", "setup(opts) expected a table, got " .. type(opts) .. "; using defaults")
    return cfg
  end

  for k, v in pairs(opts) do
    if not VALID_OPTS[k] then
      log("warn", "unknown option '" .. tostring(k) .. "' ignored")
    elseif k == "capture_lines" or k == "snapshot_lines" then
      if type(v) == "number" and v >= 1 then
        cfg[k] = math.floor(v)
      else
        log("warn", "option '" .. k .. "' must be a positive number; keeping default " .. tostring(DEFAULTS[k]))
      end
    elseif k == "eager_process_limit" then
      if type(v) == "number" and v >= 0 then
        cfg[k] = math.floor(v)
      else
        log("warn", "option '" .. k .. "' must be a non-negative number; keeping default " .. tostring(DEFAULTS[k]))
      end
    elseif k == "include_transcript" or k == "include_cwd" then
      if type(v) == "boolean" then
        cfg[k] = v
      else
        log("warn", "option '" .. k .. "' must be a boolean; keeping default " .. tostring(DEFAULTS[k]))
      end
    elseif k == "format" then
      if v == "agent" or v == "compact" or v == "snapshot" or type(v) == "function" then
        cfg[k] = v
      else
        log("warn", "invalid format '" .. tostring(v) .. "'; keeping default 'agent'")
      end
    elseif k == "clipboard_cmd" then
      if v == nil or v == false or type(v) == "string" or type(v) == "table" then
        cfg[k] = (v == false) and nil or v
      else
        log("warn", "option 'clipboard_cmd' must be a string, argv table, or nil")
      end
    elseif k == "keys" then
      if v == nil or v == false then
        cfg[k] = nil
      elseif type(v) == "table" then
        local keys_copy = {}
        for kk, kv in pairs(v) do
          if not KEY_TO_ACTION[kk] then
            log("warn", "unknown keys entry '" .. tostring(kk) .. "' ignored")
          elseif kv == nil or kv == false then
            keys_copy[kk] = false
          elseif type(kv) == "string" and kv ~= "" then
            keys_copy[kk] = kv
          else
            log("warn", "keys." .. tostring(kk) .. " must be a key string or false")
          end
        end
        cfg[k] = keys_copy
      else
        log("warn", "option 'keys' must be a table or nil")
      end
    end
  end

  return cfg
end

local function capture_screen_tail(session_id, block_id)
  local res, err = rex.block.call(TERMINAL_CREATOR, "format", {
    session_id = session_id,
    block_id = block_id,
    format = "text",
    trim = true,
    max_bytes = MAX_FORMAT_BYTES,
  })
  if type(res) ~= "table" then
    return nil, tostring(err or "format RPC failed")
  end

  -- Small/normal scrollback fits completely in one reply (no `id` present)
  if res.id == nil then
    return res.content or ""
  end

  -- Huge scrollback (>960 KiB): jump near the tail via blob_read instead of downloading everything
  local total = type(res.total) == "number" and res.total or nil
  local offset = 0
  if total and total > SNAPSHOT_TAIL_BYTES then
    offset = total - SNAPSHOT_TAIL_BYTES
  elseif type(res.content) == "string" then
    offset = #res.content
  end

  local chunks = {}
  local guard = 0
  while guard < 16 do
    guard = guard + 1
    local bres, berr = rex.block.call(TERMINAL_CREATOR, "blob_read", {
      session_id = session_id,
      block_id = block_id,
      id = res.id,
      offset = offset,
      max_bytes = SNAPSHOT_TAIL_BYTES,
    })
    if type(bres) ~= "table" or type(bres.data) ~= "string" then
      if #chunks > 0 then
        break
      end
      return res.content or "", tostring(berr or "blob_read failed")
    end
    chunks[#chunks + 1] = bres.data
    offset = offset + #bres.data
    if bres.eof or #bres.data == 0 or (bres.total and offset >= bres.total) then
      break
    end
  end

  return table.concat(chunks)
end

local function enrich_and_format_entry(entry, cfg)
  local info = enrich.enrich_pane(entry, cfg)
  if cfg.format == "snapshot" then
    local screen_text = capture_screen_tail(entry.session_id, entry.block_id)
    info.screen_text = screen_text or ""
  end
  return formatter.format_ref(info, cfg), info
end

local function copy_single_entry(entry, cfg)
  local ok_fmt, text_or_err = pcall(enrich_and_format_entry, entry, cfg)
  if not ok_fmt then
    log("error", "failed to format pane reference: " .. tostring(text_or_err))
    return false
  end
  local ok_call, copied, clip_err = pcall(clipboard.copy, text_or_err, cfg)
  if not ok_call then
    log("error", "clipboard error: " .. tostring(copied))
    return false
  end
  if not copied then
    log("error", tostring(clip_err or "clipboard copy failed"))
    return false
  end
  return true
end

local function copy_multiple_entries(selected_entries, cfg)
  local lines = {}
  for i = 1, #selected_entries do
    local ok_fmt, text_or_err = pcall(enrich_and_format_entry, selected_entries[i], cfg)
    if ok_fmt and type(text_or_err) == "string" then
      lines[#lines + 1] = text_or_err
    else
      log("warn", "skipped pane due to format error: " .. tostring(text_or_err))
    end
  end
  if #lines == 0 then
    return false
  end
  local payload = table.concat(lines, "\n")
  local ok_call, copied, clip_err = pcall(clipboard.copy, payload, cfg)
  if not ok_call then
    log("error", "clipboard error: " .. tostring(copied))
    return false
  end
  if not copied then
    log("error", tostring(clip_err or "clipboard copy failed"))
    return false
  end
  return true
end

local function has_picker_ui()
  return type(rex) == "table" and type(rex.ui) == "table" and is_callable(rex.ui.pick)
end

local function run_pick(ctx, _args)
  local cfg = state.config or copy_config(nil)
  if not has_picker_ui() then
    log("warn", "rex.ui.pick is unavailable (requires Rex control API rev 17+)")
    return
  end

  local local_host_id = get_local_host_id()
  local ok_col, res_or_err = pcall(collect.collect_all, cfg, ctx, nil, local_host_id)
  if not ok_col or type(res_or_err) ~= "table" then
    log("error", "failed to collect panes: " .. tostring(res_or_err))
    return
  end

  local ok_items, items, by_id = pcall(collect.build_picker_items, res_or_err.entries, cfg)
  if not ok_items or type(items) ~= "table" then
    log("error", "failed to build picker items: " .. tostring(items))
    return
  end
  if #items == 0 then
    log("info", "no terminal panes available")
    return
  end

  -- IMPORTANT: Never wrap rex.ui.pick in pcall/xpcall/rex.invoke!
  -- Rex yields the action coroutine across this call.
  local picked_id, why, detail = rex.ui.pick({
    title = "Copy Pane Reference",
    placeholder = "Filter session, tab, agent, or directory…",
    items = items,
  })

  if picked_id == nil then
    if why ~= "cancelled" and why ~= "timeout" then
      log("warn", "picker did not complete (" .. tostring(why) .. (detail and (": " .. tostring(detail)) or "") .. ")")
    end
    return
  end

  local entry = by_id[picked_id]
  if not entry then
    log("warn", "selected item not found: " .. tostring(picked_id))
    return
  end

  copy_single_entry(entry, cfg)
end

local function run_pick_multi(ctx, _args)
  local cfg = state.config or copy_config(nil)
  if not has_picker_ui() then
    log("warn", "rex.ui.pick is unavailable (requires Rex control API rev 17+)")
    return
  end

  local local_host_id = get_local_host_id()
  local ok_col, res_or_err = pcall(collect.collect_all, cfg, ctx, nil, local_host_id)
  if not ok_col or type(res_or_err) ~= "table" then
    log("error", "failed to collect panes: " .. tostring(res_or_err))
    return
  end

  local ok_items, items, by_id = pcall(collect.build_picker_items, res_or_err.entries, cfg)
  if not ok_items or type(items) ~= "table" then
    log("error", "failed to build picker items: " .. tostring(items))
    return
  end
  if #items == 0 then
    log("info", "no terminal panes available")
    return
  end

  -- IMPORTANT: Never wrap rex.ui.pick in pcall/xpcall/rex.invoke!
  local picked_ids, why, detail = rex.ui.pick({
    title = "Copy Multiple Pane References",
    placeholder = "Select panes (Tab/Space), confirm with Cmd+Return…",
    items = items,
    multiple = true,
  })

  if picked_ids == nil then
    if why ~= "cancelled" and why ~= "timeout" then
      log("warn", "multi-picker did not complete (" .. tostring(why) .. (detail and (": " .. tostring(detail)) or "") .. ")")
    end
    return
  end

  if type(picked_ids) ~= "table" or #picked_ids == 0 then
    return
  end

  local selected = {}
  for i = 1, #picked_ids do
    local e = by_id[picked_ids[i]]
    if e then
      selected[#selected + 1] = e
    end
  end

  if #selected > 0 then
    copy_multiple_entries(selected, cfg)
  end
end

local function run_current(ctx, _args)
  local cfg = state.config or copy_config(nil)
  if type(ctx) ~= "table" or type(ctx.block_id) ~= "string" or ctx.block_id == "" then
    log("warn", "blockyank_current: no focused pane in context")
    return
  end

  local local_host_id = get_local_host_id()
  local ok_find, entry_or_err = pcall(collect.find_pane, ctx.block_id, ctx.session_id, ctx, nil, local_host_id)
  if not ok_find or type(entry_or_err) ~= "table" then
    log("error", "failed to locate focused pane: " .. tostring(entry_or_err))
    return
  end

  copy_single_entry(entry_or_err, cfg)
end

local function run_snapshot(ctx, _args)
  local cfg = state.config or copy_config(nil)
  if type(ctx) ~= "table" or type(ctx.block_id) ~= "string" or ctx.block_id == "" then
    log("warn", "blockyank_snapshot: no focused pane in context")
    return
  end

  local ok, err = pcall(function()
    local local_host_id = get_local_host_id()
    local entry = collect.find_pane(ctx.block_id, ctx.session_id, ctx, nil, local_host_id)
    if not entry then
      error("focused pane not found")
    end
    local info = enrich.enrich_pane(entry, { include_transcript = false })
    local screen_text, cap_err = capture_screen_tail(entry.session_id, entry.block_id)
    if screen_text == nil then
      error(cap_err or "screen capture failed")
    end
    local payload = formatter.format_snapshot(info, screen_text, cfg)
    local copied, clip_err = clipboard.copy(payload, cfg)
    if not copied then
      error(clip_err or "clipboard copy failed")
    end
  end)

  if not ok then
    log("error", "blockyank_snapshot failed: " .. tostring(err))
  end
end

local function register_actions()
  if state.actions_registered then
    return
  end
  if type(rex) ~= "table" or not is_callable(rex.action) then
    return
  end

  local defs = {
    {
      name = "blockyank_pick",
      title = "BlockYank: Copy Pane Reference…",
      run = run_pick,
    },
    {
      name = "blockyank_current",
      title = "BlockYank: Copy Focused Pane Reference",
      run = run_current,
    },
    {
      name = "blockyank_pick_multi",
      title = "BlockYank: Copy Multiple Pane References…",
      run = run_pick_multi,
    },
    {
      name = "blockyank_snapshot",
      title = "BlockYank: Copy Focused Pane Screen Snapshot",
      run = run_snapshot,
    },
  }

  state.registered_actions = {}
  for i = 1, #defs do
    local d = defs[i]
    rex.action({
      name = d.name,
      title = d.title,
      run = d.run,
    })
    state.registered_actions[d.name] = d
  end
  state.actions_registered = true
end

local function apply_keybindings(keys)
  if type(rex) ~= "table" or not is_callable(rex.bind) then
    return
  end

  -- Unbind any keys previously bound by this plugin during an earlier setup() call.
  if is_callable(rex.unbind) then
    for old_key, _ in pairs(state.bound_keys) do
      pcall(rex.unbind, old_key)
    end
  end
  state.bound_keys = {}

  if type(keys) ~= "table" then
    return
  end

  local order = { "pick", "current", "pick_multi", "snapshot" }
  for i = 1, #order do
    local k = order[i]
    local chord = keys[k]
    local action_name = KEY_TO_ACTION[k]
    if type(chord) == "string" and chord ~= "" and action_name then
      rex.bind(chord, action_name)
      state.bound_keys[chord] = action_name
    end
  end
end

function M.setup(opts, _ctx)
  state.config = copy_config(opts)
  register_actions()
  apply_keybindings(state.config.keys)
  return M
end

M._internal = {
  DEFAULTS = DEFAULTS,
  VALID_OPTS = VALID_OPTS,
  KEY_TO_ACTION = KEY_TO_ACTION,
  collect = collect,
  enrich = enrich,
  format = formatter,
  clipboard = clipboard,
  copy_config = copy_config,
  capture_screen_tail = capture_screen_tail,
  get_local_host_id = get_local_host_id,
  run_pick = run_pick,
  run_pick_multi = run_pick_multi,
  run_current = run_current,
  run_snapshot = run_snapshot,
  get_state = function()
    return state
  end,
  reset_state = function()
    state.config = nil
    state.bound_keys = {}
    state.registered_actions = {}
    state.actions_registered = false
    state.host_id_probed = false
    state.local_host_id = nil
    clipboard.reset_cache()
  end,
}

return M
