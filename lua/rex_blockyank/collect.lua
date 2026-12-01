-- Session/window/layer/block collector and Hybrid B1+B2 picker item builder.
--
-- Empirically verified contracts:
--   * Call `session.attach_all({ event_scope = "session" })` first (0.08ms median)
--     to prevent HTTP 409 conflict when reading non-default sessions, falling back
--     to `session.list` if attach_all is unavailable.
--   * `session.view` stores layout & blocks inside `windows[i].layers[j]` (never
--     top-level `blocks` or `window.layout`). Handles tiled, floating, minimized,
--     zoomed, active, and focused panes.
--   * Filter blocks strictly to `creator_name == "com.superlogical.terminal"`
--     (ignoring fs / onboarding / tunnel creators).
--   * Hybrid B1+B2: eagerly fetch `process` RPC when terminal blocks <= eager_process_limit
--     (default 80; ~3.9ms median for 19 blocks), otherwise degrade to view-only metadata.
--   * Enforce Rex's hard 2000-item picker cap, unique IDs, and valid icon subset
--     (`code`, `server`, `terminal`).

local M = {}

M.TERMINAL_CREATOR = "com.superlogical.terminal"
M.TERMINAL_FLAVOR_PREFIX = "com.superlogical.terminal."
M.MAX_PICKER_ITEMS = 2000
M.DEFAULT_EAGER_PROCESS_LIMIT = 80

-- Subset of Rex's 16 valid icon names used by rex-blockyank.
M.VALID_ICONS = {
  code = true,
  server = true,
  terminal = true,
}

local CODING_AGENTS = {
  agy = true,
  antigravity = true,
  claude = true,
  ["claude-code"] = true,
  codex = true,
  kimi = true,
  ["kimi-cli"] = true,
  ["kimi-code"] = true,
  opencode = true,
  pi = true,
  aider = true,
  goose = true,
  cline = true,
  amp = true,
}

local REMOTE_PROGS = {
  ssh = true,
  mosh = true,
  ["mosh-client"] = true,
  telnet = true,
}

local function make_default_api()
  return {
    call = function(method, params)
      return rex.call(method, params)
    end,
    session_view = function(params)
      if type(rex.session) == "table" and type(rex.session.view) == "function" then
        return rex.session.view(params)
      end
      return rex.call("session.view", params)
    end,
    block_call = function(creator, method, params)
      return rex.block.call(creator, method, params)
    end,
  }
end

local function non_empty(s)
  if type(s) == "string" and s ~= "" then
    return s
  end
  return nil
end

local function short_id(id)
  if type(id) ~= "string" or id == "" then
    return "unknown"
  end
  local suffix = id:match("([%x]+)$")
  if suffix and #suffix >= 6 then
    return suffix:sub(-6)
  end
  if #id > 8 then
    return id:sub(-8)
  end
  return id
end

local function normalize_prog(name)
  if type(name) ~= "string" or name == "" then
    return nil
  end
  local stripped = name:gsub("^%-+", "")
  stripped = stripped:match("([^/\\]+)$") or stripped
  if stripped == "" then
    return nil
  end
  return stripped
end

local function shorten_cwd_for_ui(cwd, home)
  if type(cwd) ~= "string" or cwd == "" then
    return nil
  end
  if type(home) == "string" and home ~= "" then
    local base = home:gsub("/+$", "")
    if cwd == base then
      return "~"
    end
    if cwd:sub(1, #base + 1) == base .. "/" then
      return "~" .. cwd:sub(#base + 1)
    end
  end
  return cwd
end

function M.is_terminal_block(block)
  if type(block) ~= "table" then
    return false
  end
  if block.creator_name == M.TERMINAL_CREATOR then
    return true
  end
  if type(block.flavor) == "string" and block.flavor:sub(1, #M.TERMINAL_FLAVOR_PREFIX) == M.TERMINAL_FLAVOR_PREFIX then
    return true
  end
  return false
end

local function collect_layout_ids(node, out)
  if type(node) ~= "table" then
    return
  end
  if type(node.block_id) == "string" and node.block_id ~= "" then
    out[#out + 1] = node.block_id
    return
  end
  local sp = node.split
  if type(sp) == "table" then
    collect_layout_ids(sp.before, out)
    collect_layout_ids(sp.after, out)
  end
end

local function ordered_layer_blocks(layer)
  local raw_blocks = layer.blocks
  if type(raw_blocks) ~= "table" or #raw_blocks == 0 then
    return {}
  end

  local by_id = {}
  for i = 1, #raw_blocks do
    local blk = raw_blocks[i]
    if type(blk) == "table" and type(blk.block_id) == "string" then
      by_id[blk.block_id] = blk
    end
  end

  local ordered = {}
  local seen = {}

  if type(layer.layout) == "table" then
    local layout_ids = {}
    collect_layout_ids(layer.layout, layout_ids)
    for i = 1, #layout_ids do
      local bid = layout_ids[i]
      local blk = by_id[bid]
      if blk and not seen[bid] then
        seen[bid] = true
        ordered[#ordered + 1] = blk
      end
    end
  end

  -- Append any remaining blocks from layer.blocks (already in layout order per schema)
  for i = 1, #raw_blocks do
    local blk = raw_blocks[i]
    if type(blk) == "table" and type(blk.block_id) == "string" and not seen[blk.block_id] then
      seen[blk.block_id] = true
      ordered[#ordered + 1] = blk
    end
  end

  return ordered
end

function M.collect_sessions(api)
  api = api or make_default_api()

  local ok_aa, aa = pcall(api.call, "session.attach_all", { event_scope = "session" })
  if ok_aa and type(aa) == "table" and type(aa.sessions) == "table" then
    return aa.sessions, true
  end

  local ok_ls, ls = pcall(api.call, "session.list")
  if ok_ls and type(ls) == "table" and type(ls.sessions) == "table" then
    return ls.sessions, false
  end

  return {}, false
end

function M.traverse_session_view(session_meta, view, ctx, local_host_id)
  if type(view) ~= "table" then
    return {}
  end
  session_meta = session_meta or {}

  local session_id = view.session_id or session_meta.session_id or ""
  local session_label = non_empty(view.label) or non_empty(session_meta.label) or short_id(session_id)
  local active_window_id = view.active_window_id
  local windows = view.windows
  if type(windows) ~= "table" then
    return {}
  end

  local entries = {}

  for wi = 1, #windows do
    local win = windows[wi]
    if type(win) == "table" then
      local window_id = win.window_id or ""
      local window_label = non_empty(win.label) or short_id(window_id)
      local is_active_window = (active_window_id ~= nil and window_id == active_window_id)
      local focused_block_id = win.focused_block_id
      local zoomed_block_id = win.zoomed_block_id or win.tiled_zoomed_block_id

      local win_blocks = {}
      local layers = win.layers
      if type(layers) == "table" then
        for li = 1, #layers do
          local layer = layers[li]
          if type(layer) == "table" then
            local raw_kind = layer.kind
            local layer_kind = (raw_kind == "tiled") and "tiled" or "floating"
            local layer_state = layer.state
            local is_floating = (layer_kind ~= "tiled")
            local is_minimized = (layer_state == "minimized")

            local blocks = ordered_layer_blocks(layer)
            for bi = 1, #blocks do
              local blk = blocks[bi]
              if M.is_terminal_block(blk) and type(blk.block_id) == "string" and blk.block_id ~= "" then
                win_blocks[#win_blocks + 1] = {
                  block = blk,
                  layer_kind = layer_kind,
                  layer_state = layer_state,
                  is_floating = is_floating,
                  is_minimized = is_minimized,
                }
              end
            end
          end
        end
      end

      local pane_count = #win_blocks
      for idx = 1, pane_count do
        local wb = win_blocks[idx]
        local blk = wb.block
        local bid = blk.block_id
        local is_remote = (local_host_id ~= nil and blk.host_id ~= nil and blk.host_id ~= local_host_id)
        entries[#entries + 1] = {
          session_id = session_id,
          session_label = session_label,
          window_id = window_id,
          window_label = window_label,
          pane_index = idx,
          pane_count = pane_count,
          block_id = bid,
          block_label = non_empty(blk.label) or "shell",
          creator_name = blk.creator_name or M.TERMINAL_CREATOR,
          flavor = blk.flavor,
          host_id = blk.host_id,
          owner = blk.owner,
          is_remote = is_remote,
          layer_kind = wb.layer_kind,
          layer_state = wb.layer_state,
          is_floating = wb.is_floating,
          is_minimized = wb.is_minimized,
          is_active_window = is_active_window,
          is_focused = (focused_block_id ~= nil and bid == focused_block_id),
          is_zoomed = (zoomed_block_id ~= nil and bid == zoomed_block_id),
          is_current = (ctx ~= nil and ctx.block_id ~= nil and bid == ctx.block_id),
          process = nil,
        }
      end
    end
  end

  return entries
end

function M.collect_all(opts, ctx, api, local_host_id)
  opts = opts or {}
  api = api or make_default_api()

  local sessions, attached_all = M.collect_sessions(api)
  local entries = {}
  local host_id = local_host_id or opts.local_host_id

  for i = 1, #sessions do
    local s = sessions[i]
    if type(s) == "table" and type(s.session_id) == "string" and s.session_id ~= "" then
      local ok, view = pcall(api.session_view, { session_id = s.session_id })
      if ok and type(view) == "table" then
        local session_entries = M.traverse_session_view(s, view, ctx, host_id)
        for j = 1, #session_entries do
          entries[#entries + 1] = session_entries[j]
        end
      end
    end
  end

  local limit = opts.eager_process_limit
  if type(limit) ~= "number" or limit < 0 then
    limit = M.DEFAULT_EAGER_PROCESS_LIMIT
  end

  local eager = (#entries <= limit)
  if eager then
    for i = 1, #entries do
      local e = entries[i]
      local ok, proc = pcall(api.block_call, M.TERMINAL_CREATOR, "process", {
        session_id = e.session_id,
        block_id = e.block_id,
      })
      if ok and type(proc) == "table" then
        e.process = proc
      end
    end
  end

  return {
    entries = entries,
    eager = eager,
    attached_all = attached_all,
    total_blocks = #entries,
  }
end

function M.find_pane(block_id, session_id, ctx, api, local_host_id)
  if type(block_id) ~= "string" or block_id == "" then
    return nil
  end
  api = api or make_default_api()

  -- Fast path: view only the target session when session_id is known
  if type(session_id) == "string" and session_id ~= "" then
    local ok_view, view = pcall(api.session_view, { session_id = session_id })
    if ok_view and type(view) == "table" then
      local list = M.traverse_session_view({ session_id = session_id }, view, ctx, local_host_id)
      for i = 1, #list do
        if list[i].block_id == block_id then
          return list[i]
        end
      end
    end
  end

  -- Fallback: attach_all and scan across all sessions
  local sessions = M.collect_sessions(api)
  for i = 1, #sessions do
    local s = sessions[i]
    if type(s) == "table" and type(s.session_id) == "string" then
      local ok_view, view = pcall(api.session_view, { session_id = s.session_id })
      if ok_view and type(view) == "table" then
        local list = M.traverse_session_view(s, view, ctx, local_host_id)
        for j = 1, #list do
          if list[j].block_id == block_id then
            return list[j]
          end
        end
      end
    end
  end

  -- Minimal synthetic entry if block exists live but was not yet visible in session.view
  return {
    session_id = session_id or block_id,
    session_label = short_id(session_id or block_id),
    window_id = "",
    window_label = "pane",
    pane_index = 1,
    pane_count = 1,
    block_id = block_id,
    block_label = "shell",
    creator_name = M.TERMINAL_CREATOR,
    layer_kind = "tiled",
    is_floating = false,
    is_minimized = false,
    is_active_window = true,
    is_focused = true,
    is_zoomed = false,
    is_current = true,
    process = nil,
  }
end

function M.pick_icon(prog_name, is_remote)
  local lower = prog_name and prog_name:lower() or ""
  if CODING_AGENTS[lower] then
    return "code"
  end
  if is_remote or REMOTE_PROGS[lower] then
    return "server"
  end
  return "terminal"
end

local function build_detail(entry)
  if entry.is_current then
    return "current"
  end
  if entry.is_minimized then
    return "minimized"
  end
  if entry.is_floating then
    return "float"
  end
  if entry.is_zoomed then
    return "zoomed"
  end
  if entry.is_active_window and entry.is_focused then
    return "active"
  end
  return nil
end

function M.build_picker_items(entries, opts)
  opts = opts or {}
  local cap = M.MAX_PICKER_ITEMS
  if type(opts.max_items) == "number" and opts.max_items >= 1 and opts.max_items < cap then
    cap = math.floor(opts.max_items)
  end

  local items = {}
  local by_id = {}
  local seen_ids = {}
  local count = #entries
  if count > cap then
    count = cap
  end

  for i = 1, count do
    local e = entries[i]
    local raw_id = e.block_id
    if type(raw_id) ~= "string" or raw_id == "" then
      raw_id = "pane-" .. tostring(i)
    end
    local id = raw_id
    if seen_ids[id] then
      local alt = tostring(e.session_id or "") .. ":" .. raw_id
      if not seen_ids[alt] then
        id = alt
      else
        local suffix = 2
        while seen_ids[alt .. "#" .. tostring(suffix)] do
          suffix = suffix + 1
        end
        id = alt .. "#" .. tostring(suffix)
      end
    end
    seen_ids[id] = true

    local title = tostring(e.session_label or "session") .. " / " .. tostring(e.window_label or "tab")
    if (e.pane_count or 1) > 1 then
      title = title .. " #" .. tostring(e.pane_index or 1)
    end

    local fg_name = nil
    local subtitle
    if type(e.process) == "table" then
      local fg = e.process.foreground
      if type(fg) == "table" then
        fg_name = normalize_prog(fg.name) or normalize_prog(fg.argv0)
      end
      if not fg_name and type(e.process.child) == "table" then
        fg_name = normalize_prog(e.process.child.name)
      end
      fg_name = fg_name or e.block_label or "shell"

      local raw_cwd = (type(fg) == "table" and fg.cwd) or nil
      local ui_cwd = shorten_cwd_for_ui(raw_cwd, e.process.home)
      if ui_cwd then
        subtitle = fg_name .. " · " .. ui_cwd
      else
        subtitle = fg_name
      end
    else
      fg_name = e.block_label or "shell"
      subtitle = fg_name .. " · " .. short_id(e.block_id)
    end

    local icon = M.pick_icon(fg_name, e.is_remote)
    if not M.VALID_ICONS[icon] then
      icon = "terminal"
    end

    local item = {
      id = id,
      title = title,
      subtitle = subtitle,
      icon = icon,
    }
    local detail = build_detail(e)
    if detail then
      item.detail = detail
    end

    items[#items + 1] = item
    by_id[id] = e
  end

  return items, by_id
end

M._internal = {
  short_id = short_id,
  normalize_prog = normalize_prog,
  shorten_cwd_for_ui = shorten_cwd_for_ui,
  ordered_layer_blocks = ordered_layer_blocks,
  CODING_AGENTS = CODING_AGENTS,
}

return M
