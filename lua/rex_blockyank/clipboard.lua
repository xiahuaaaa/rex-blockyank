-- Cross-platform clipboard writer for rex-blockyank via `rex.exec`.
-- Applies all empirically verified fixes:
--   * macOS launchd env lacks LANG/LC_CTYPE -> pbcopy silently wipes UTF-8 stdin
--     to 0 bytes while exiting 0 unless LC_ALL is unset and UTF-8 locale is set.
--   * Linux wl-copy / xclip / xsel fork a selection-holder child -> must pass
--     stdout = false, stderr = false to avoid ~1s pipe-EOF hang.
--   * Missing binaries return (nil, err) from rex.exec -> always guard `if r and r.ok`.

local M = {}

local cached_platform = nil

local POWERSHELL_UTF8_CMD = {
  "powershell.exe",
  "-NoProfile",
  "-NonInteractive",
  "-Command",
  "[Console]::InputEncoding = [Text.Encoding]::UTF8; Set-Clipboard -Value ([Console]::In.ReadToEnd())",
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

local function default_exec(argv, opts)
  if type(rex) ~= "table" or not is_callable(rex.exec) then
    return nil, "rex.exec is not available"
  end
  return rex.exec(argv, opts)
end

local function trim(s)
  if type(s) ~= "string" then
    return ""
  end
  local cleaned = s:gsub("^%s+", "")
  cleaned = cleaned:gsub("%s+$", "")
  return cleaned
end

local function file_readable(path, open_fn)
  local opener = open_fn or io.open
  local f = opener(path, "rb")
  if f then
    f:close()
    return true
  end
  return false
end

local function read_file_head(path, max_bytes, open_fn)
  local opener = open_fn or io.open
  local f = opener(path, "rb")
  if not f then
    return nil
  end
  local data = f:read(max_bytes or 512)
  f:close()
  return data
end

local function is_wsl(open_fn, getenv_fn)
  local getenv = getenv_fn or os.getenv
  local distro = getenv("WSL_DISTRO_NAME")
  if type(distro) == "string" and distro ~= "" then
    return true
  end
  local ver = read_file_head("/proc/version", 512, open_fn)
  if type(ver) == "string" and ver:match("[Mm]icrosoft") then
    return true
  end
  return false
end

function M.reset_cache()
  cached_platform = nil
end

function M.detect_platform(deps)
  deps = deps or {}
  if type(deps.platform) == "string" and deps.platform ~= "" then
    return deps.platform
  end

  local use_cache = (deps.exec == nil and deps.open == nil and deps.getenv == nil and deps.path_sep == nil)
  if use_cache and cached_platform then
    return cached_platform
  end

  local sep = deps.path_sep or (package.config and package.config:sub(1, 1)) or "/"
  local detected
  if sep == "\\" then
    detected = "windows"
  else
    local exec_fn = deps.exec or default_exec
    local r = exec_fn({ "/usr/bin/uname", "-s" }, { timeout = 2 })
    if not (r and r.ok and type(r.stdout) == "string") then
      r = exec_fn({ "uname", "-s" }, { timeout = 2 })
    end

    local uname_s = (r and r.ok and trim(r.stdout)) or ""
    if uname_s == "Darwin" then
      detected = "macos"
    elseif uname_s == "Linux" then
      if is_wsl(deps.open, deps.getenv) then
        detected = "wsl"
      else
        detected = "linux"
      end
    elseif uname_s ~= "" then
      detected = "unix"
    elseif file_readable("/usr/bin/pbcopy", deps.open) then
      detected = "macos"
    elseif is_wsl(deps.open, deps.getenv) then
      detected = "wsl"
    else
      detected = "linux"
    end
  end

  if use_cache then
    cached_platform = detected
  end
  return detected
end

local function build_linux_candidates(text, getenv_fn)
  local getenv = getenv_fn or os.getenv
  local opts = {
    stdin = text,
    stdout = false,
    stderr = false,
    timeout = 3,
  }
  local wayland = getenv("WAYLAND_DISPLAY")
  -- Always try wl-copy first when WAYLAND_DISPLAY is set; when unset (e.g. minimal
  -- systemd env), still try wl-copy -> xclip -> xsel in order.
  local _ = wayland
  return {
    { name = "wl-copy", argv = { "wl-copy" }, opts = opts },
    { name = "xclip", argv = { "xclip", "-selection", "clipboard" }, opts = opts },
    { name = "xsel", argv = { "xsel", "--clipboard", "--input" }, opts = opts },
  }
end

local function build_candidates(text, platform, opts, getenv_fn)
  opts = opts or {}

  if opts.clipboard_cmd ~= nil then
    local argv
    if type(opts.clipboard_cmd) == "string" and opts.clipboard_cmd ~= "" then
      argv = { opts.clipboard_cmd }
    elseif type(opts.clipboard_cmd) == "table" and #opts.clipboard_cmd > 0 then
      argv = opts.clipboard_cmd
    else
      return nil, "clipboard_cmd must be a non-empty string or argv table"
    end
    return {
      {
        name = tostring(argv[1]),
        argv = argv,
        opts = {
          stdin = text,
          stdout = false,
          stderr = false,
          timeout = 3,
        },
      },
    }
  end

  if platform == "macos" then
    return {
      {
        name = "pbcopy",
        argv = { "/usr/bin/pbcopy" },
        opts = {
          stdin = text,
          timeout = 3,
          env = {
            LC_ALL = false,
            LC_CTYPE = "UTF-8",
            LANG = "en_US.UTF-8",
          },
        },
      },
    }
  end

  if platform == "windows" then
    local win_opts = {
      stdin = text,
      stdout = false,
      stderr = false,
      timeout = 3,
    }
    return {
      { name = "powershell.exe", argv = POWERSHELL_UTF8_CMD, opts = win_opts },
      { name = "clip.exe", argv = { "clip.exe" }, opts = win_opts },
    }
  end

  if platform == "wsl" then
    local wsl_opts = {
      stdin = text,
      stdout = false,
      stderr = false,
      timeout = 3,
    }
    local list = {
      { name = "powershell.exe", argv = POWERSHELL_UTF8_CMD, opts = wsl_opts },
      { name = "clip.exe", argv = { "clip.exe" }, opts = wsl_opts },
    }
    local linux_fallbacks = build_linux_candidates(text, getenv_fn)
    for i = 1, #linux_fallbacks do
      list[#list + 1] = linux_fallbacks[i]
    end
    return list
  end

  -- Linux / FreeBSD / other POSIX
  return build_linux_candidates(text, getenv_fn)
end

function M.copy(text, opts, deps)
  if type(text) ~= "string" then
    return false, "clipboard payload must be a string"
  end

  deps = deps or {}
  local exec_fn = deps.exec or default_exec
  local getenv_fn = deps.getenv or os.getenv
  local platform = M.detect_platform(deps)

  local candidates, build_err = build_candidates(text, platform, opts, getenv_fn)
  if not candidates then
    return false, build_err
  end

  local errors = {}
  for i = 1, #candidates do
    local c = candidates[i]
    local r, err = exec_fn(c.argv, c.opts)
    if r and r.ok then
      return true, c.name
    end
    if r == nil then
      errors[#errors + 1] = c.name .. ": " .. tostring(err or "exec failed")
    else
      local detail = trim(r.stderr)
      if detail == "" then
        detail = "exit " .. tostring(r.code)
      end
      errors[#errors + 1] = c.name .. ": " .. detail
    end
  end

  return false, "clipboard write failed (" .. platform .. "): " .. table.concat(errors, "; ")
end

M._internal = {
  build_candidates = build_candidates,
  POWERSHELL_UTF8_CMD = POWERSHELL_UTF8_CMD,
}

return M
