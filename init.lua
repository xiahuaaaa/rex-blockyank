-- Root shim for manual `git clone ... ~/.config/rex/rex-blockyank` installation.
-- Prepends `<plugin_dir>/lua/?.lua;<plugin_dir>/lua/?/init.lua` to `package.path`
-- (idempotently, with zero side effects) and returns `require("rex_blockyank")`.
-- Amber and lazy.rex load `lua/rex_blockyank/init.lua` directly without needing this shim.

local function ensure_lua_path()
  if not debug or type(debug.getinfo) ~= "function" then
    return
  end
  local info = debug.getinfo(1, "S")
  local src = info and info.source
  if type(src) ~= "string" or src == "" then
    return
  end
  local path = src
  if path:sub(1, 1) == "@" then
    path = path:sub(2)
  elseif path:sub(1, 1) == "=" then
    return
  end
  local sep = (package.config and package.config:sub(1, 1)) or "/"
  local dir = path:match("^(.*)[/\\][^/\\]+$")
  if not dir or dir == "" then
    return
  end

  local lua_dir = dir .. sep .. "lua"
  local pattern_mod = lua_dir .. sep .. "?.lua"
  local pattern_init = lua_dir .. sep .. "?" .. sep .. "init.lua"
  local cur = package.path or ""

  if not cur:find(pattern_mod, 1, true) then
    if cur == "" then
      package.path = pattern_mod .. ";" .. pattern_init
    else
      package.path = pattern_mod .. ";" .. pattern_init .. ";" .. cur
    end
  end
end

ensure_lua_path()

return require("rex_blockyank")
