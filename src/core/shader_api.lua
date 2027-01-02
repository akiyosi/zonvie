-- zonvie.shader: define and switch post-process shader chains from Lua.
--
-- Sent to Neovim before nvim_ui_attach, so it runs ahead of init.lua and the
-- API exists while the user's config loads. The core reads the notifications
-- below and reports compile results back through zonvie.shader._result.
--
-- Running this again (a re-attach to the same server) keeps the tables that
-- hold the defined names and the callbacks, and only re-resolves the channel.
-- The window assignments (S._win) are reset: a re-attach meets a core whose
-- table is empty.

_G.zonvie = _G.zonvie or {}
local z = _G.zonvie
z.shader = z.shader or {}
local S = z.shader
-- Names this Neovim has defined; use() refuses any other name.
S._defined = S._defined or {}
-- name -> on_result callback.
S._on_result = S._on_result or {}
local defined = S._defined
local on_result = S._on_result
-- name -> whether the name was already defined when its latest define() ran.
-- A rejected redefine leaves the core's old chain in place.
S._redefine = S._redefine or {}
local redefine = S._redefine
-- winid -> chain name, mirroring the core's table of window assignments.
S._win = {}
local win_chain = S._win

-- zonvie's own channel: set_client_info was sent just before this chunk, on
-- the same pipe.
local ch
for _, c in ipairs(vim.api.nvim_list_chans()) do
  if c.client and c.client.name == 'zonvie' then
    ch = c.id
    break
  end
end
if ch then vim.g.zonvie_channel = ch end

-- The GUI can disconnect while Neovim keeps running, so a failed notify is
-- not an error.
local function notify(method, ...)
  if not ch then return end
  pcall(vim.rpcnotify, ch, method, ...)
end

local function fail(where, msg)
  error('zonvie.shader.' .. where .. ': ' .. msg, 0)
end

local function read_file(p)
  local abs = vim.fn.fnamemodify(vim.fn.expand(p), ':p')
  local f = io.open(abs, 'rb')
  local text = f and f:read('*a')
  if f then f:close() end
  if not text then fail('define', "cannot read '" .. p .. "'") end
  return text
end

function S.define(name, spec)
  if type(name) ~= 'string' then fail('define', 'name must be a string') end
  if type(spec) ~= 'table' then fail('define', 'spec must be a table') end
  if (spec.paths ~= nil) == (spec.sources ~= nil) then
    fail('define', "exactly one of 'paths' and 'sources' is required")
  end
  local list = spec.paths or spec.sources
  if type(list) ~= 'table' then fail('define', "'paths' and 'sources' must be lists of strings") end
  -- The core drops an empty chain, so the name would be defined here only.
  local n = 0
  for _ in pairs(list) do n = n + 1 end
  if n == 0 or n ~= #list then
    fail('define', (spec.paths and 'paths' or 'sources') .. ' must be a non-empty list of strings')
  end
  local sources = {}
  for i, item in ipairs(list) do
    if type(item) ~= 'string' then fail('define', 'entry ' .. i .. ' must be a string') end
    sources[i] = spec.paths and read_file(item) or item
  end
  if spec.on_result ~= nil and type(spec.on_result) ~= 'function' then
    fail('define', "'on_result' must be a function")
  end
  redefine[name] = defined[name] or false
  defined[name] = true
  on_result[name] = spec.on_result
  local payload = { name = name, sources = sources }
  if type(spec.preserve_alpha) == 'boolean' then payload.preserve_alpha = spec.preserve_alpha end
  notify('zonvie_shader_define', payload)
end

local function use_window(name, win)
  if type(win) ~= 'number' or win % 1 ~= 0 then fail('use', 'win must be a window id') end
  if win == 0 then win = vim.api.nvim_get_current_win() end
  if not vim.api.nvim_win_is_valid(win) then fail('use', 'window ' .. win .. ' is not valid') end
  if name ~= nil and name ~= false then
    if type(name) ~= 'string' then fail('use', 'name must be a string, nil or false') end
    if not defined[name] then fail('use', "'" .. name .. "' is not defined") end
  end
  -- A WinClosed that never fired (:noautocmd close, a window closed while the
  -- GUI was detached) leaves a dead entry that would eat a slot.
  for w in pairs(win_chain) do
    if not vim.api.nvim_win_is_valid(w) then
      win_chain[w] = nil
      notify('zonvie_shader_use', vim.NIL, w)
    end
  end
  if name == nil or name == false then
    if win_chain[win] ~= nil then
      win_chain[win] = nil
      notify('zonvie_shader_use', vim.NIL, win)
    end
    return
  end
  if win_chain[win] == name then return end
  if win_chain[win] == nil then
    local n = 0
    for _ in pairs(win_chain) do n = n + 1 end
    if n >= 16 then fail('use', 'at most 16 windows can have a shader chain') end
  end
  win_chain[win] = name
  notify('zonvie_shader_use', name, win)
end

function S.use(name, opts)
  if opts ~= nil then
    if type(opts) ~= 'table' then fail('use', 'opts must be a table') end
    -- A window id that turned out nil must not become a whole-surface use.
    if opts.win == nil then fail('use', "opts needs 'win', a window id") end
    return use_window(name, opts.win)
  end
  if name == nil then
    notify('zonvie_shader_use', vim.NIL)
  elseif name == false then
    notify('zonvie_shader_use', false)
  elseif type(name) == 'string' then
    if not defined[name] then fail('use', "'" .. name .. "' is not defined") end
    notify('zonvie_shader_use', name)
  else
    fail('use', 'name must be a string, nil or false')
  end
end

function S.undefine(name)
  if type(name) ~= 'string' then fail('undefine', 'name must be a string') end
  defined[name] = nil
  on_result[name] = nil
  redefine[name] = nil
  -- The core drops these on its side too; no notification per window.
  for w, n in pairs(win_chain) do
    if n == name then win_chain[w] = nil end
  end
  notify('zonvie_shader_undefine', name)
end

vim.api.nvim_create_autocmd('WinClosed', {
  group = vim.api.nvim_create_augroup('ZonvieShaderWin', { clear = true }),
  callback = function(ev)
    local win = tonumber(ev.match)
    if win and win_chain[win] ~= nil then
      win_chain[win] = nil
      notify('zonvie_shader_use', vim.NIL, win)
    end
  end,
})

-- Run a user's on_result; an error it raises is shown, not swallowed.
function S._call(name, cb, ok, msg)
  local cb_ok, err = pcall(cb, ok, msg)
  if not cb_ok then
    local text = tostring(err)
    vim.schedule(function()
      vim.notify("zonvie: on_result for shader '" .. name .. "' raised: " .. text, vim.log.levels.ERROR)
    end)
  end
end

-- Called by the core. An empty name is a message about the config-file chain.
-- Generation 0 is a define the core rejected, or a use of a name it does not
-- know; only the first can name a chain this side thinks is defined, and it
-- leaves no chain behind only when the name was new to the core.
-- `rep` marks a known result sent again for an identical define: it reaches
-- on_result only, so a broken chain redefined from an autocmd does not warn
-- on every call.
function S._result(name, generation, ok, msg, rep)
  local cb = on_result[name]
  if rep then
    if cb then S._call(name, cb, ok, msg) end
    return
  end
  if generation == 0 and not ok and not redefine[name] then
    defined[name] = nil
    on_result[name] = nil
    -- The core has no chain of this name, so no window of its table has it.
    for w, n in pairs(win_chain) do
      if n == name then win_chain[w] = nil end
    end
  end
  if cb then
    S._call(name, cb, ok, msg)
  elseif not ok then
    local text = tostring(msg)
    vim.schedule(function()
      if name == '' then
        vim.notify('zonvie: ' .. text, vim.log.levels.WARN)
      else
        vim.notify("zonvie: shader '" .. name .. "': " .. text, vim.log.levels.WARN)
      end
    end)
  end
end
