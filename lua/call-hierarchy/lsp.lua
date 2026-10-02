--- call-hierarchy.nvim :: LSP layer
---
--- Thin, version-tolerant wrappers around the three protocol requests that make
--- up the call hierarchy feature:
---
---   textDocument/prepareCallHierarchy  -> CallHierarchyItem[]   (the "root")
---   callHierarchy/incomingCalls        -> CallHierarchyIncomingCall[]
---   callHierarchy/outgoingCalls        -> CallHierarchyOutgoingCall[]
---
--- NOTE on `vim.lsp.buf.incoming_calls()` / `vim.lsp.buf.outgoing_calls()`:
--- those helpers are one-shot — they run `prepareCallHierarchy`, then the call
--- request, and dump the flat result into the quickfix list. They give us no
--- handle on the resulting `CallHierarchyItem`s, so there is nothing to expand
--- lazily from. A VS Code-style *tree* needs to keep each item alive and issue a
--- new request per expanded node, so we talk to the client directly. The public
--- entrypoints in `init.lua` are named after (and behave like) the builtins.
---
--- Everything here is asynchronous and callback based. Every request returns a
--- `handle` ({ client_id, request_id }) so the UI can cancel in-flight work when
--- the window closes or the user flips direction mid-flight.

local M = {}

local api = vim.api

-- Neovim 0.11 moved `Client.request`/`Client.cancel_request` to method calls
-- (`client:request(...)`); on 0.10 and earlier they are plain closures stored on
-- the client table (`client.request(...)`). Resolve once, at load time.
local METHOD_STYLE_CLIENT = vim.fn.has('nvim-0.11') == 1

M.methods = {
  prepare = 'textDocument/prepareCallHierarchy',
  incoming = 'callHierarchy/incomingCalls',
  outgoing = 'callHierarchy/outgoingCalls',
}

---------------------------------------------------------------------------
-- Client discovery
---------------------------------------------------------------------------

---@param bufnr integer
---@return vim.lsp.Client[]
local function attached_clients(bufnr)
  if vim.lsp.get_clients then -- 0.10+
    return vim.lsp.get_clients({ bufnr = bufnr })
  end
  return vim.lsp.get_active_clients({ bufnr = bufnr }) ---@diagnostic disable-line: deprecated
end

--- Find the first attached client that advertises `callHierarchyProvider`.
---
--- We inspect `server_capabilities` directly rather than `client.supports_method`
--- because the latter changed calling convention between 0.10 and 0.11.
---@param bufnr integer
---@return vim.lsp.Client|nil client
---@return string|nil err  human readable reason when no client qualifies
function M.get_client(bufnr)
  local clients = attached_clients(bufnr)
  if #clients == 0 then
    return nil, 'No language server is attached to this buffer.'
  end
  for _, client in ipairs(clients) do
    if (client.server_capabilities or {}).callHierarchyProvider then
      return client, nil
    end
  end
  local names = vim.tbl_map(function(c)
    return c.name
  end, clients)
  return nil,
    ('No attached language server supports textDocument/prepareCallHierarchy (tried: %s).'):format(
      table.concat(names, ', ')
    )
end

---@param id integer
---@return vim.lsp.Client|nil
function M.get_client_by_id(id)
  return vim.lsp.get_client_by_id(id)
end

---------------------------------------------------------------------------
-- Low level request / cancel plumbing
---------------------------------------------------------------------------

--- `Client.request` returns `status, request_id`; a falsy status means the
--- handler will never fire, so we surface that as "no handle".
---@return table|nil handle  { client_id, request_id }
local function send(client, bufnr, method, params, handler)
  local ok, status, request_id
  if METHOD_STYLE_CLIENT then
    ok, status, request_id = pcall(client.request, client, method, params, handler, bufnr)
  else
    ok, status, request_id = pcall(client.request, method, params, handler, bufnr)
  end
  if not ok or status == false then
    return nil
  end
  return { client_id = client.id, request_id = request_id }
end

--- Cancel a request previously issued through this module. Safe to call with a
--- `nil` handle, a dead client, or an already-completed request.
---@param handle table|nil
function M.cancel(handle)
  if not handle or not handle.request_id then
    return
  end
  local client = vim.lsp.get_client_by_id(handle.client_id)
  if not client then
    return
  end
  if METHOD_STYLE_CLIENT then
    pcall(client.cancel_request, client, handle.request_id)
  else
    pcall(client.cancel_request, handle.request_id)
  end
end

--- Build a `TextDocumentPositionParams` for the cursor in `winid`, encoded with
--- the *client's* offset encoding (utf-8/utf-16/utf-32).
local function position_params(winid, client)
  local encoding = client.offset_encoding or 'utf-16'
  -- 0.10+ takes the encoding explicitly and warns loudly without it.
  local ok, params = pcall(vim.lsp.util.make_position_params, winid, encoding)
  if ok and params then
    return params
  end
  return vim.lsp.util.make_position_params(winid) ---@diagnostic disable-line: missing-parameter
end

---------------------------------------------------------------------------
-- prepareCallHierarchy
---------------------------------------------------------------------------

--- Resolve the symbol under the cursor into a `CallHierarchyItem`.
---
---@param bufnr integer
---@param winid integer
---@param callback fun(err: string|nil, items: table[]|nil, client: table|nil)
---@return table|nil handle
function M.prepare(bufnr, winid, callback)
  local client, err = M.get_client(bufnr)
  if not client then
    vim.schedule(function()
      callback(err, nil, nil)
    end)
    return nil
  end

  local params = position_params(winid, client)

  local handle = send(client, bufnr, M.methods.prepare, params, function(lsp_err, result)
    if lsp_err then
      callback(lsp_err.message or tostring(lsp_err), nil, client)
      return
    end
    if not result or vim.tbl_isempty(result) then
      callback('No symbol under the cursor that supports a call hierarchy.', nil, client)
      return
    end
    callback(nil, result, client)
  end)

  if not handle then
    vim.schedule(function()
      callback(('Failed to send %s to %s.'):format(M.methods.prepare, client.name), nil, client)
    end)
  end
  return handle
end

---------------------------------------------------------------------------
-- incomingCalls / outgoingCalls
---------------------------------------------------------------------------

--- Normalise a raw protocol response into a direction-agnostic shape the UI can
--- render without caring which request produced it.
---
--- The asymmetry worth remembering:
---   * incoming: `entry.from` is the *caller*; `fromRanges` are call sites
---     located **inside the caller's own file** (`entry.from.uri`).
---   * outgoing: `entry.to` is the *callee*; `fromRanges` are call sites located
---     **inside the parent item's file** (`parent_uri`), not inside the callee.
---
--- So `call_uri` below always points at the file that physically contains the
--- call sites, which is what the preview pane and `jump to call site` need.
---@return table[] entries  { item = CallHierarchyItem, call_uri = string, from_ranges = Range[] }
local function normalise(result, direction, parent_uri)
  local entries = {}
  for _, entry in ipairs(result or {}) do
    local item = direction == 'outgoing' and entry.to or entry.from
    if item then
      entries[#entries + 1] = {
        item = item,
        call_uri = direction == 'outgoing' and parent_uri or item.uri,
        from_ranges = entry.fromRanges or {},
      }
    end
  end
  return entries
end

--- Fetch the children of a hierarchy item.
---
---@param opts { client_id: integer, bufnr: integer, direction: 'incoming'|'outgoing', item: table, parent_uri: string }
---@param callback fun(err: string|nil, entries: table[]|nil)
---@return table|nil handle
function M.calls(opts, callback)
  local client = vim.lsp.get_client_by_id(opts.client_id)
  if not client then
    vim.schedule(function()
      callback('The language server that produced this hierarchy has stopped.', nil)
    end)
    return nil
  end

  local method = opts.direction == 'outgoing' and M.methods.outgoing or M.methods.incoming
  local bufnr = api.nvim_buf_is_valid(opts.bufnr or -1) and opts.bufnr or 0

  local handle = send(client, bufnr, method, { item = opts.item }, function(lsp_err, result)
    if lsp_err then
      callback(lsp_err.message or tostring(lsp_err), nil)
      return
    end
    callback(nil, normalise(result, opts.direction, opts.parent_uri))
  end)

  if not handle then
    vim.schedule(function()
      callback(('Failed to send %s to %s.'):format(method, client.name), nil)
    end)
  end
  return handle
end

---------------------------------------------------------------------------
-- Position helpers (offset encoding aware)
---------------------------------------------------------------------------

--- Convert an LSP character offset into a 0-based byte offset within `line`.
--- Tolerates both the pre-0.11 and post-0.11 `vim.str_byteindex` signatures.
---@param line string
---@param character integer
---@param encoding string
---@return integer
function M.byte_offset(line, character, encoding)
  if not line or character == nil or character <= 0 then
    return 0
  end
  encoding = encoding or 'utf-16'
  if encoding == 'utf-8' then
    return math.min(character, #line)
  end
  -- 0.11 signature: (s, encoding, index, strict_indexing)
  local ok, result = pcall(vim.str_byteindex, line, encoding, character, false)
  if ok and type(result) == 'number' then
    return result
  end
  -- <=0.10 signature: (s, index, use_utf16)
  ok, result = pcall(vim.str_byteindex, line, character, encoding == 'utf-16')
  if ok and type(result) == 'number' then
    return result
  end
  return math.min(character, #line)
end

return M
