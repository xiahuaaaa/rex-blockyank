-- Pure-Lua reference & snapshot formatter for rex-blockyank (zero Rex globals).
--
-- Winning default format (empirically validated across cold-start agent blind tests):
--   [rex: <session>/<tab> #<idx> | <prog> | read screen: `rex capture -s <full_bid> -b <full_bid> --trim | tail -n 80` | transcript: <abs_path> (<N>L, read tail)]
--
-- Critical invariants:
--   1. Always emit BOTH `-s <full_bid> -b <full_bid>` so cross-session / inactive-tab
--      panes resolve unambiguously even if tabs move across sessions.
--   2. Always pipe `| tail -n <capture_lines>` (default 80) to avoid >1 MB scrollback
--      blowups and keep captures under 10 KB inline limits.
--   3. NEVER emit `~`-shortened paths for `transcript:` (agy read_file hard-fails on `~`).
--   4. Assign `:gsub()` results to a local variable first to avoid a gopher-lua panic
--      when concatenating gsub directly before gmatch.

local M = {}

M.DEFAULT_CAPTURE_LINES = 80
M.DEFAULT_SNAPSHOT_LINES = 60

local function sanitize_inline(s, fallback)
  if type(s) ~= "string" then
    return fallback or ""
  end
  local cleaned = s:gsub("[\r\n]+", " ")
  cleaned = cleaned:gsub("%s+", " ")
  cleaned = cleaned:gsub("^%s+", "")
  cleaned = cleaned:gsub("%s+$", "")
  if cleaned == "" then
    return fallback or ""
  end
  return cleaned
end

local function ensure_absolute_path(path, home)
  if type(path) ~= "string" or path == "" then
    return nil
  end
  if path:sub(1, 2) == "~/" then
    if type(home) == "string" and home ~= "" then
      local base = home:gsub("/+$", "")
      return base .. path:sub(2)
    end
    return nil
  end
  if path == "~" then
    if type(home) == "string" and home ~= "" then
      return home
    end
    return nil
  end
  -- Accept POSIX absolute paths (`/`) and Windows drive/UNC paths (`C:\`, `C:/`, `\\`)
  if path:sub(1, 1) == "/" or path:match("^%a:[/\\]") or path:sub(1, 2) == "\\\\" then
    return path
  end
  return nil
end

local function positive_int(val, default_val)
  if type(val) == "number" and val >= 1 then
    return math.floor(val)
  end
  return default_val
end

local function format_header(info)
  local session = sanitize_inline(info.session_label, info.session_id or "session")
  local tab = sanitize_inline(info.window_label, info.window_id or "tab")
  local idx = positive_int(info.pane_index, 1)
  return session .. "/" .. tab .. " #" .. tostring(idx)
end

local function format_prog(info)
  local prog = info.agent or info.program or info.block_label or "shell"
  return sanitize_inline(prog, "shell")
end

local function format_transcript_segment(info, opts)
  if opts.include_transcript == false then
    return nil
  end
  local abs_path = ensure_absolute_path(info.transcript_path, info.home)
  if not abs_path then
    return nil
  end
  if type(info.transcript_lines) == "number" and info.transcript_lines > 0 then
    return "transcript: " .. abs_path .. " (" .. tostring(math.floor(info.transcript_lines)) .. "L, read tail)"
  end
  return "transcript: " .. abs_path .. " (read tail)"
end

function M.tail_lines(text, max_lines)
  if type(text) ~= "string" or text == "" then
    return ""
  end
  local limit = positive_int(max_lines, M.DEFAULT_SNAPSHOT_LINES)
  -- Normalize CRLF safely via local assignment (gopher-lua safe)
  local norm = text:gsub("\r\n", "\n")
  norm = norm:gsub("\r", "\n")

  local lines = {}
  local start = 1
  local len = #norm
  local find = string.find
  while start <= len do
    local nl = find(norm, "\n", start, true)
    if nl then
      lines[#lines + 1] = norm:sub(start, nl - 1)
      start = nl + 1
    else
      lines[#lines + 1] = norm:sub(start, len)
      break
    end
  end

  -- Trim trailing blank lines
  local last = #lines
  while last > 0 and lines[last]:match("^%s*$") do
    last = last - 1
  end
  if last == 0 then
    return ""
  end

  local first = last - limit + 1
  if first < 1 then
    first = 1
  end

  local out = {}
  for i = first, last do
    out[#out + 1] = lines[i]
  end
  return table.concat(out, "\n")
end

function M.format_agent(info, opts)
  opts = opts or {}
  local bid = sanitize_inline(info.block_id, "")
  local capture_lines = positive_int(opts.capture_lines, M.DEFAULT_CAPTURE_LINES)

  local parts = {
    format_header(info),
    format_prog(info),
    "read screen: `rex capture -s " .. bid .. " -b " .. bid .. " --trim | tail -n " .. tostring(capture_lines) .. "`",
  }

  -- Optional cwd placed AFTER screen command so weaker models do not confuse cwd with binary path
  if opts.include_cwd == true then
    local abs_cwd = ensure_absolute_path(info.cwd, info.home)
    if abs_cwd then
      parts[#parts + 1] = "cwd: " .. abs_cwd
    end
  end

  local tr = format_transcript_segment(info, opts)
  if tr then
    parts[#parts + 1] = tr
  end

  return "[rex: " .. table.concat(parts, " | ") .. "]"
end

function M.format_compact(info, opts)
  opts = opts or {}
  local bid = sanitize_inline(info.block_id, "")
  local parts = {
    format_header(info),
    format_prog(info),
    bid,
  }
  if opts.include_cwd == true then
    local abs_cwd = ensure_absolute_path(info.cwd, info.home)
    if abs_cwd then
      parts[#parts + 1] = "cwd: " .. abs_cwd
    end
  end
  local tr = format_transcript_segment(info, opts)
  if tr then
    parts[#parts + 1] = tr
  end
  return "[rex: " .. table.concat(parts, " | ") .. "]"
end

function M.format_snapshot(info, screen_text, opts)
  opts = opts or {}
  local header = format_header(info)
  local prog = format_prog(info)
  local bid = sanitize_inline(info.block_id, "")
  local target_raw = header .. " | " .. prog .. " | " .. bid
  local target_safe = target_raw:gsub('"', "'")
  local body = M.tail_lines(screen_text or "", opts.snapshot_lines or M.DEFAULT_SNAPSHOT_LINES)
  if body == "" then
    return '<rex-screen target="' .. target_safe .. '"></rex-screen>'
  end
  return '<rex-screen target="' .. target_safe .. '">\n' .. body .. "\n</rex-screen>"
end

function M.format_ref(info, opts)
  opts = opts or {}
  local fmt = opts.format or "agent"

  if type(fmt) == "function" then
    local custom = fmt(info, opts)
    if type(custom) == "string" and custom ~= "" then
      return custom
    end
    return M.format_agent(info, opts)
  end

  if fmt == "compact" then
    return M.format_compact(info, opts)
  end

  if fmt == "snapshot" then
    return M.format_snapshot(info, info.screen_text or "", opts)
  end

  return M.format_agent(info, opts)
end

M._internal = {
  sanitize_inline = sanitize_inline,
  ensure_absolute_path = ensure_absolute_path,
  format_header = format_header,
}

return M
