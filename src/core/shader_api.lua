-- zonvie.shader: define and switch post-process shader chains from Lua.
--
-- Sent to Neovim before nvim_ui_attach, so it runs ahead of init.lua and the
-- API exists while the user's config loads. The core reads the notifications
-- below and reports compile results back through zonvie.shader._result.
--
-- Running this again (a re-attach to the same server) keeps the tables that
-- hold the defined names and the callbacks, and only re-resolves the channel.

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
  if not f then fail('define', "cannot read '" .. p .. "'") end
  local text = f:read('*a')
  f:close()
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

function S.use(name, opts)
  if type(opts) == 'table' and opts.win ~= nil then
    fail('use', 'per-window shaders are not supported yet')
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
  notify('zonvie_shader_undefine', name)
end

-- Called by the core. An empty name is a message about the config-file chain.
-- Generation 0 is a define the core rejected, or a use of a name it does not
-- know; only the first can name a chain this side thinks is defined, and it
-- leaves no chain behind only when the name was new to the core.
function S._result(name, generation, ok, msg)
  local cb = on_result[name]
  if generation == 0 and not ok and not redefine[name] then
    defined[name] = nil
    on_result[name] = nil
  end
  if cb then
    pcall(cb, ok, msg)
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
