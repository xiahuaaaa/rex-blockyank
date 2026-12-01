-- Post-select lazy enrichment for rex-blockyank.
--
-- Runs ONLY on the selected block(s):
--   1. Reuse cached `process` RPC or fetch it once (~0.15ms).
--   2. Query `program_resume_records` (OSC 7577) first (~0.12ms).
--   3. If no live resume session ID was found and foreground is a known coding agent:
--        * `agy`: prefer `/usr/sbin/lsof -n -P -F n -p <pid>` first so `/new` live
--          `presence/<uuid>.lock` & `brain/<uuid>/` (with child->root mapping) override
--          stale startup argv, falling back to `/bin/ps -o args= -p <pid>`.
--        * `claude`/`kimi`/`codex`/`opencode`/`pi`: prefer `/bin/ps` first (~1.3ms),
--          falling back to `/usr/sbin/lsof`.
--   4. Verify transcript path on disk via `io.open` and count lines in pure Lua
--      chunked `string.find` (~2-4ms for 2-6MB files).
--   5. Never trust stale `program_status` unless `owner.pid == foreground.pid`.
--   6. Use absolute POSIX paths (`/bin/ps`, `/usr/sbin/lsof`, `/usr/bin/find`) with
--      PATH fallback so minimal macOS launchd PATH works reliably.

local M = {}

local TERMINAL_CREATOR = "com.superlogical.terminal"

local UUID_PATTERN = "([0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]%-[0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]%-[0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]%-[0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]%-[0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F])"

local AGENT_ALIASES = {
  agy = "agy",
  antigravity = "agy",
  ["antigravity-cli"] = "agy",
  claude = "claude",
  ["claude-code"] = "claude",
  codex = "codex",
  kimi = "kimi",
  ["kimi-cli"] = "kimi",
  ["kimi-code"] = "kimi",
  opencode = "opencode",
  pi = "pi",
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

local function make_default_deps()
  return {
    block_call = function(creator, method, params)
      if type(rex) ~= "table" or type(rex.block) ~= "table" or not is_callable(rex.block.call) then
        return nil, "rex.block.call is not available"
      end
      return rex.block.call(creator, method, params)
    end,
    exec = function(argv, opts)
      if type(rex) ~= "table" or not is_callable(rex.exec) then
        return nil, "rex.exec is not available"
      end
      return rex.exec(argv, opts)
    end,
    open = io.open,
    getenv = os.getenv,
  }
end

local function normalize_prog(name)
  if type(name) ~= "string" or name == "" then
    return nil
  end
  local s = name:gsub("^%-+", "")
  s = s:match("([^/\\]+)$") or s
  if s == "" then
    return nil
  end
  return s
end

local function canonical_agent(name)
  local norm = normalize_prog(name)
  if not norm then
    return nil
  end
  return AGENT_ALIASES[norm:lower()]
end

local function exec_posix(abs_bin, fallback_bin, extra_args, timeout, deps)
  local argv = { abs_bin }
  for i = 1, #extra_args do
    argv[#argv + 1] = extra_args[i]
  end
  local r, err = deps.exec(argv, { timeout = timeout or 2 })
  if r == nil and fallback_bin and fallback_bin ~= abs_bin then
    local fb = { fallback_bin }
    for i = 1, #extra_args do
      fb[#fb + 1] = extra_args[i]
    end
    r, err = deps.exec(fb, { timeout = timeout or 2 })
  end
  return r, err
end

function M.file_exists(path, open_fn)
  if type(path) ~= "string" or path == "" then
    return false
  end
  local opener = open_fn or io.open
  local f = opener(path, "rb")
  if f then
    f:close()
    return true
  end
  return false
end

-- Pure Lua chunked line counter (~2ms for 2.5MB in gopher-lua).
function M.count_lines(path, open_fn)
  if type(path) ~= "string" or path == "" then
    return nil
  end
  local opener = open_fn or io.open
  local f = opener(path, "rb")
  if not f then
    return nil
  end

  local lines = 0
  local size = 0
  local last_byte = nil
  local find = string.find

  while true do
    local chunk = f:read(65536)
    if not chunk or #chunk == 0 then
      break
    end
    size = size + #chunk
    last_byte = chunk:byte(#chunk)
    local pos = 1
    while true do
      local i = find(chunk, "\n", pos, true)
      if not i then
        break
      end
      lines = lines + 1
      pos = i + 1
    end
  end

  f:close()
  if size > 0 and last_byte ~= 10 then
    lines = lines + 1
  end
  return lines
end

-- Strictly validate program_status records against current foreground PID.
-- Never trust stale program_status when owner.pid ~= foreground.pid.
function M.get_valid_program_status(status_res, fg_pid, fg_name)
  if type(status_res) ~= "table" or type(status_res.records) ~= "table" then
    return nil
  end
  if type(fg_pid) ~= "number" then
    return nil
  end

  local fg_lower = fg_name and fg_name:lower() or nil
  for i = #status_res.records, 1, -1 do
    local rec = status_res.records[i]
    if type(rec) == "table" and type(rec.owner) == "table" and rec.owner.pid == fg_pid then
      local owner_name = normalize_prog(rec.owner.name)
      if not fg_lower or not owner_name or owner_name:lower() == fg_lower then
        return rec
      end
    end
  end
  return nil
end

local function extract_flag_value(tokens, flag_set)
  for i = 1, #tokens do
    local tok = tokens[i]
    if type(tok) == "string" then
      if flag_set[tok] and type(tokens[i + 1]) == "string" and tokens[i + 1] ~= "" then
        return tokens[i + 1]
      end
      local k, v = tok:match("^([^=]+)=(.+)$")
      if k and flag_set[k] and v ~= "" then
        return v
      end
    end
  end
  return nil
end

function M.parse_agent_command(agent, tokens)
  if type(tokens) ~= "table" or #tokens == 0 then
    return nil
  end

  if agent == "agy" then
    local val = extract_flag_value(tokens, {
      ["--conversation"] = true,
      ["--resume"] = true,
      ["-r"] = true,
    })
    if val then
      return val:match(UUID_PATTERN) or val
    end
  elseif agent == "claude" then
    local val = extract_flag_value(tokens, {
      ["--resume"] = true,
      ["-r"] = true,
      ["--session-id"] = true,
    })
    if val then
      return val:match(UUID_PATTERN) or val
    end
  elseif agent == "codex" then
    local val = extract_flag_value(tokens, {
      ["--resume"] = true,
      ["-r"] = true,
      ["--session"] = true,
    })
    if val then
      return val:match(UUID_PATTERN) or val
    end
    for i = 1, #tokens - 1 do
      if tokens[i] == "resume" and type(tokens[i + 1]) == "string" then
        local id = tokens[i + 1]:match(UUID_PATTERN)
        if id then
          return id
        end
        if tokens[i + 1]:sub(1, 1) ~= "-" then
          return tokens[i + 1]
        end
      end
    end
  elseif agent == "kimi" then
    local val = extract_flag_value(tokens, {
      ["--session"] = true,
      ["-S"] = true,
      ["--resume"] = true,
      ["-r"] = true,
    })
    if val then
      return val:match(UUID_PATTERN) or val
    end
  elseif agent == "opencode" then
    local val = extract_flag_value(tokens, {
      ["--session"] = true,
      ["-s"] = true,
    })
    if val then
      return val
    end
  elseif agent == "pi" then
    local val = extract_flag_value(tokens, {
      ["--session"] = true,
      ["--resume"] = true,
      ["-r"] = true,
    })
    if val then
      return val:match(UUID_PATTERN) or val
    end
  end

  return nil
end

local function split_args_line(line)
  if type(line) ~= "string" then
    return {}
  end
  local cleaned = line:gsub("[\r\n]+", " ")
  local tokens = {}
  for tok in cleaned:gmatch("%S+") do
    tokens[#tokens + 1] = tok
  end
  return tokens
end

function M.extract_from_resume_records(resume_res, fg_pid, fg_agent)
  if type(resume_res) ~= "table" or type(resume_res.records) ~= "table" then
    return nil
  end

  local best = nil
  for i = 1, #resume_res.records do
    local rec = resume_res.records[i]
    if type(rec) == "table" then
      local rec_agent = canonical_agent(rec.rule) or canonical_agent(rec.program)
        or (type(rec.command) == "table" and canonical_agent(rec.command[1]))
      local owner_pid = type(rec.owner) == "table" and rec.owner.pid or nil

      local pid_match = (fg_pid ~= nil and owner_pid ~= nil and owner_pid == fg_pid)
      local agent_match = (fg_agent ~= nil and rec_agent == fg_agent)

      -- Reject stale records belonging to an exited process when current foreground differs
      if pid_match or (owner_pid == nil and agent_match) then
        local target_agent = rec_agent or fg_agent
        local sid = target_agent and M.parse_agent_command(target_agent, rec.command) or nil
        if sid then
          local score = (pid_match and 4 or 0) + (rec.chosen and 2 or 0) + (rec.trusted and 1 or 0)
          if not best or score > best.score then
            best = {
              agent = target_agent,
              session_id = sid,
              cwd = rec.cwd,
              source = "osc7577",
              score = score,
            }
          end
        end
      end
    end
  end

  return best
end

-- Check whether an agy brain UUID is a child conversation whose transcript header
-- references a root conversation UUID (`sender=<root_uuid>`), and map child -> root.
function M.map_agy_child_to_root(uuid, home, open_fn)
  if type(uuid) ~= "string" or type(home) ~= "string" or home == "" then
    return uuid
  end
  local opener = open_fn or io.open
  local base = home:gsub("/+$", "")
  local tr_path = base .. "/.gemini/antigravity-cli/brain/" .. uuid .. "/.system_generated/logs/transcript.jsonl"
  local f = opener(tr_path, "rb")
  if not f then
    return uuid
  end
  local head = f:read(2048)
  f:close()
  if type(head) ~= "string" then
    return uuid
  end
  local parent = head:match("sender=" .. UUID_PATTERN)
  if parent and parent ~= uuid then
    local parent_tr = base .. "/.gemini/antigravity-cli/brain/" .. parent .. "/.system_generated/logs/transcript.jsonl"
    if M.file_exists(parent_tr, opener) then
      return parent
    end
  end
  return uuid
end

function M.parse_agy_lsof(stdout, home, open_fn)
  if type(stdout) ~= "string" or stdout == "" then
    return nil
  end
  local opener = open_fn or io.open
  local presence_ids = {}
  local presence_seen = {}
  local brain_ids = {}
  local brain_seen = {}

  for line in stdout:gmatch("[^\r\n]+") do
    local p = line:sub(1, 1) == "n" and line:sub(2) or line
    local pres = p:match("antigravity%-cli/presence/" .. UUID_PATTERN .. "%.lock")
    if pres and not presence_seen[pres] then
      presence_seen[pres] = true
      presence_ids[#presence_ids + 1] = pres
    end
    local br = p:match("antigravity%-cli/brain/" .. UUID_PATTERN)
    if br and not brain_seen[br] then
      brain_seen[br] = true
      brain_ids[#brain_ids + 1] = br
    end
  end

  local base = type(home) == "string" and home:gsub("/+$", "") or nil
  local function agy_tr(id)
    if not base then
      return nil
    end
    return base .. "/.gemini/antigravity-cli/brain/" .. id .. "/.system_generated/logs/transcript.jsonl"
  end

  -- Priority 1: presence/<uuid>.lock (authoritative live root session even after /new)
  for i = 1, #presence_ids do
    local id = presence_ids[i]
    local tr = agy_tr(id)
    if not tr or M.file_exists(tr, opener) then
      return id, "lsof_presence"
    end
  end
  if #presence_ids > 0 then
    return presence_ids[1], "lsof_presence"
  end

  -- Priority 2: brain/<uuid>/ (map child -> root if needed)
  for i = 1, #brain_ids do
    local id = brain_ids[i]
    local tr = agy_tr(id)
    if tr and M.file_exists(tr, opener) then
      local root_id = M.map_agy_child_to_root(id, home, opener)
      return root_id, "lsof_brain"
    end
  end
  if #brain_ids > 0 then
    return M.map_agy_child_to_root(brain_ids[1], home, opener), "lsof_brain"
  end

  return nil
end

local function parse_generic_lsof(agent, stdout, open_fn)
  if type(stdout) ~= "string" or stdout == "" then
    return nil, nil
  end
  for line in stdout:gmatch("[^\r\n]+") do
    local p = line:sub(1, 1) == "n" and line:sub(2) or line
    if agent == "claude" then
      local id = p:match("%.claude/projects/[^/]+/" .. UUID_PATTERN .. "%.jsonl$")
      if id and M.file_exists(p, open_fn) then
        return id, p
      end
    elseif agent == "kimi" then
      local id = p:match("%.kimi[^/]*/sessions/.-/session_" .. UUID_PATTERN)
      if id then
        if p:match("/wire%.jsonl$") and M.file_exists(p, open_fn) then
          return id, p
        end
        return id, nil
      end
    elseif agent == "codex" then
      local id = p:match("%.codex/sessions/.-rollout%-[^/]-" .. UUID_PATTERN .. "%.jsonl$")
      if id and M.file_exists(p, open_fn) then
        return id, p
      end
    elseif agent == "pi" then
      local id = p:match("%.pi/agent/sessions/.-" .. UUID_PATTERN .. "%.jsonl$")
      if id and M.file_exists(p, open_fn) then
        return id, p
      end
    elseif agent == "opencode" then
      if p:match("opencode.-%.jsonl$") and M.file_exists(p, open_fn) then
        local id = p:match("([^/]+)%.jsonl$")
        return id, p
      end
    end
  end
  return nil, nil
end

local function probe_ps(agent, pid, deps)
  if type(pid) ~= "number" then
    return nil
  end
  local r = exec_posix("/bin/ps", "ps", { "-o", "args=", "-p", tostring(pid) }, 2, deps)
  if not (r and r.ok and type(r.stdout) == "string") then
    return nil
  end
  local tokens = split_args_line(r.stdout)
  return M.parse_agent_command(agent, tokens)
end

local function probe_lsof(agent, pid, home, deps)
  if type(pid) ~= "number" then
    return nil, nil
  end
  local r = exec_posix("/usr/sbin/lsof", "lsof", { "-n", "-P", "-F", "n", "-p", tostring(pid) }, 3, deps)
  if not (r and r.ok and type(r.stdout) == "string") then
    return nil, nil
  end
  if agent == "agy" then
    local id = M.parse_agy_lsof(r.stdout, home, deps.open)
    return id, nil
  end
  return parse_generic_lsof(agent, r.stdout, deps.open)
end

-- Claude Code encodes both `/` and `.` as `-` in `~/.claude/projects/<encoded>/`.
function M.encode_claude_cwd(cwd)
  if type(cwd) ~= "string" or cwd == "" then
    return nil
  end
  local cleaned = cwd:gsub("/+$", "")
  if cleaned == "" then
    cleaned = "/"
  end
  local encoded = cleaned:gsub("[/.]", "-")
  return encoded
end

local function claude_cwd_variants(cwds)
  local out = {}
  local seen = {}
  local function add(p)
    if type(p) ~= "string" or p == "" or seen[p] then
      return
    end
    seen[p] = true
    out[#out + 1] = p
  end

  for i = 1, #cwds do
    local p = cwds[i]
    if type(p) == "string" and p ~= "" then
      add(p)
      -- Handle macOS APFS `/volumes/...` <-> `/Volumes/...` case mismatch
      if p:sub(1, 9) == "/volumes/" then
        add("/Volumes/" .. p:sub(10))
      elseif p:sub(1, 9) == "/Volumes/" then
        add("/volumes/" .. p:sub(10))
      elseif p == "/volumes" then
        add("/Volumes")
      elseif p == "/Volumes" then
        add("/volumes")
      end
      -- Handle macOS `/tmp` <-> `/private/tmp` and `/var` <-> `/private/var`
      if p:sub(1, 5) == "/tmp/" or p == "/tmp" then
        add("/private" .. p)
      elseif p:sub(1, 13) == "/private/tmp/" or p == "/private/tmp" then
        add(p:sub(9))
      end
    end
  end
  return out
end

local function first_line(s)
  if type(s) ~= "string" then
    return nil
  end
  for line in s:gmatch("[^\r\n]+") do
    if line ~= "" then
      return line
    end
  end
  return nil
end

function M.resolve_transcript_path(agent, session_id, cwds, home, direct_path, deps)
  deps = deps or make_default_deps()
  local opener = deps.open or io.open

  if type(direct_path) == "string" and direct_path ~= "" and M.file_exists(direct_path, opener) then
    return direct_path
  end

  if type(agent) ~= "string" or type(session_id) ~= "string" or session_id == "" then
    return nil
  end
  if type(home) ~= "string" or home == "" then
    return nil
  end
  local base = home:gsub("/+$", "")

  if agent == "agy" then
    local p = base .. "/.gemini/antigravity-cli/brain/" .. session_id .. "/.system_generated/logs/transcript.jsonl"
    if M.file_exists(p, opener) then
      return p
    end
    return nil
  end

  if agent == "claude" then
    local projects_dir = base .. "/.claude/projects"
    local variants = claude_cwd_variants(cwds or {})
    for i = 1, #variants do
      local enc = M.encode_claude_cwd(variants[i])
      if enc then
        local candidate = projects_dir .. "/" .. enc .. "/" .. session_id .. ".jsonl"
        if M.file_exists(candidate, opener) then
          return candidate
        end
      end
    end
    -- Bounded depth-2 fallback inside ~/.claude/projects (avoids unbounded scans)
    local r = exec_posix("/usr/bin/find", "find", {
      projects_dir,
      "-maxdepth", "2",
      "-type", "f",
      "-name", session_id .. ".jsonl",
    }, 2, deps)
    if r and r.ok then
      local hit = first_line(r.stdout)
      if hit and M.file_exists(hit, opener) then
        return hit
      end
    end
    return nil
  end

  if agent == "kimi" then
    -- Strictly scope to `session_<uuid>` at maxdepth 2 so we NEVER scan thousands of state.json files.
    local roots = {
      base .. "/.kimi-code/sessions",
      base .. "/.kimi/sessions",
    }
    local dir_name = "session_" .. session_id
    for i = 1, #roots do
      local r = exec_posix("/usr/bin/find", "find", {
        roots[i],
        "-maxdepth", "2",
        "-type", "d",
        "-name", dir_name,
      }, 2, deps)
      if r and r.ok and type(r.stdout) == "string" then
        for sdir in r.stdout:gmatch("[^\r\n]+") do
          if sdir ~= "" then
            local wire_v2 = sdir .. "/agents/main/wire.jsonl"
            if M.file_exists(wire_v2, opener) then
              return wire_v2
            end
            local wire_v1 = sdir .. "/wire.jsonl"
            if M.file_exists(wire_v1, opener) then
              return wire_v1
            end
          end
        end
      end
    end
    return nil
  end

  if agent == "codex" then
    local codex_root = base .. "/.codex/sessions"
    local r = exec_posix("/usr/bin/find", "find", {
      codex_root,
      "-maxdepth", "4",
      "-type", "f",
      "-name", "rollout-*-" .. session_id .. ".jsonl",
    }, 2, deps)
    if r and r.ok then
      local hit = first_line(r.stdout)
      if hit and M.file_exists(hit, opener) then
        return hit
      end
    end
    return nil
  end

  if agent == "pi" then
    local pi_root = base .. "/.pi/agent/sessions"
    local r = exec_posix("/usr/bin/find", "find", {
      pi_root,
      "-maxdepth", "2",
      "-type", "f",
      "-name", "*" .. session_id .. ".jsonl",
    }, 2, deps)
    if r and r.ok then
      local hit = first_line(r.stdout)
      if hit and M.file_exists(hit, opener) then
        return hit
      end
    end
    return nil
  end

  -- opencode uses SQLite (`opencode.db`) by default; only emit if direct_path was verified above.
  return nil
end

function M.enrich_pane(entry, opts, deps)
  opts = opts or {}
  deps = deps or make_default_deps()

  local proc = entry.process
  if type(proc) ~= "table" then
    local ok_p, res_p = pcall(deps.block_call, TERMINAL_CREATOR, "process", {
      session_id = entry.session_id,
      block_id = entry.block_id,
    })
    if ok_p and type(res_p) == "table" then
      proc = res_p
    end
  end

  local fg = (type(proc) == "table" and type(proc.foreground) == "table") and proc.foreground or {}
  local fg_pid = fg.pid
  local fg_name = normalize_prog(fg.name)
    or normalize_prog(fg.argv0)
    or normalize_prog(fg.invoked_path)
    or normalize_prog(fg.path)
    or (type(proc) == "table" and type(proc.child) == "table" and normalize_prog(proc.child.name))
    or entry.block_label
    or "shell"
  local fg_cwd = fg.cwd
  local home = (type(proc) == "table" and type(proc.home) == "string" and proc.home ~= "" and proc.home)
    or (deps.getenv and deps.getenv("HOME"))
    or nil

  local agent = canonical_agent(fg_name)

  -- If an external caller or test supplied program_status, validate owner.pid strictly.
  local valid_status = M.get_valid_program_status(entry.program_status, fg_pid, fg_name)
  if not agent and valid_status then
    agent = canonical_agent(valid_status.effective_app or valid_status.app)
  end

  local agent_session_id = nil
  local resume_cwd = nil
  local direct_transcript = nil
  local source = nil

  -- Step 1: OSC 7577 program_resume_records
  local ok_r, resume_res = pcall(deps.block_call, TERMINAL_CREATOR, "program_resume_records", {
    session_id = entry.session_id,
    block_id = entry.block_id,
  })
  if ok_r and type(resume_res) == "table" then
    local hit = M.extract_from_resume_records(resume_res, fg_pid, agent)
    if hit then
      agent = hit.agent or agent
      agent_session_id = hit.session_id
      resume_cwd = hit.cwd
      source = hit.source
    end
  end

  -- Step 2: Process-inspection fallback for local coding agent panes without OSC 7577
  if agent and not agent_session_id and not entry.is_remote and type(fg_pid) == "number" then
    if agent == "agy" then
      -- For agy, prefer lsof first so `/new` live presence/<uuid>.lock overrides stale startup argv.
      local lsof_id, lsof_path = probe_lsof("agy", fg_pid, home, deps)
      if lsof_id then
        agent_session_id = lsof_id
        direct_transcript = lsof_path
        source = "lsof"
      else
        local ps_id = probe_ps("agy", fg_pid, deps)
        if ps_id then
          agent_session_id = ps_id
          source = "ps"
        end
      end
    else
      -- For claude / kimi / codex / opencode / pi, try fast ps first (~1.3ms), then lsof.
      local ps_id = probe_ps(agent, fg_pid, deps)
      if ps_id then
        agent_session_id = ps_id
        source = "ps"
      else
        local lsof_id, lsof_path = probe_lsof(agent, fg_pid, home, deps)
        if lsof_id then
          agent_session_id = lsof_id
          direct_transcript = lsof_path
          source = "lsof"
        end
      end
    end
  end

  -- Step 3: Verify transcript path on disk & count lines in pure Lua
  local transcript_path = nil
  local transcript_lines = nil
  if opts.include_transcript ~= false and not entry.is_remote and (agent_session_id or direct_transcript) then
    local cwds = {}
    if type(resume_cwd) == "string" and resume_cwd ~= "" then
      cwds[#cwds + 1] = resume_cwd
    end
    if type(fg_cwd) == "string" and fg_cwd ~= "" then
      cwds[#cwds + 1] = fg_cwd
    end
    transcript_path = M.resolve_transcript_path(agent, agent_session_id, cwds, home, direct_transcript, deps)
    if transcript_path then
      transcript_lines = M.count_lines(transcript_path, deps.open)
    end
  end

  return {
    session_id = entry.session_id,
    session_label = entry.session_label,
    window_id = entry.window_id,
    window_label = entry.window_label,
    pane_index = entry.pane_index,
    pane_count = entry.pane_count,
    block_id = entry.block_id,
    block_label = entry.block_label,
    program = fg_name,
    pid = fg_pid,
    agent = agent,
    agent_session_id = agent_session_id,
    source = source,
    cwd = resume_cwd or fg_cwd,
    home = home,
    is_remote = entry.is_remote == true,
    program_status = valid_status,
    transcript_path = transcript_path,
    transcript_lines = transcript_lines,
  }
end

M._internal = {
  UUID_PATTERN = UUID_PATTERN,
  AGENT_ALIASES = AGENT_ALIASES,
  normalize_prog = normalize_prog,
  canonical_agent = canonical_agent,
  split_args_line = split_args_line,
  claude_cwd_variants = claude_cwd_variants,
  exec_posix = exec_posix,
}

return M
