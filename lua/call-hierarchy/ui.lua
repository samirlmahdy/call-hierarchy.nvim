--- call-hierarchy.nvim :: UI layer
---
--- Owns everything the user sees:
---   * two floating windows (tree + live preview) laid out side by side or stacked
---   * the tree model (lazy, expand-on-demand) and its rendering
---   * the spinner timer driving the "loading" affordance
---   * buffer-local keymaps and the autocmds that keep the panes in sync
---   * deterministic teardown (timers stopped, requests cancelled, autocmds gone)
---
--- There is exactly one hierarchy window at a time; its state lives in `S`.

local lsp = require('call-hierarchy.lsp')

local M = {}

local api = vim.api
local uv = vim.uv or vim.loop

local NS_TREE = api.nvim_create_namespace('call_hierarchy/tree')
local NS_PREVIEW = api.nvim_create_namespace('call_hierarchy/preview')

local HAS_FOOTER = vim.fn.has('nvim-0.10') == 1

---@type table configuration injected by init.lua
local cfg

---------------------------------------------------------------------------
-- State
---------------------------------------------------------------------------

---@class CHNode
---@field item table                 CallHierarchyItem (the symbol itself)
---@field call_uri string            file physically containing the call sites
---@field call_ranges table[]        LSP Ranges of the call sites inside call_uri
---@field children CHNode[]|nil      nil = not fetched yet, {} = fetched, none
---@field expanded boolean
---@field loading boolean
---@field parent CHNode|nil
---@field client_id integer

local S = {
  session = 0, -- bumped on open/close/direction flip; stale replies are dropped
  direction = 'incoming',
  root = nil, ---@type CHNode|nil
  root_item = nil, -- the prepareCallHierarchy item, kept so we can flip direction
  client_id = nil,
  status = nil, -- text shown while the root is still resolving
  error = nil, -- terminal error text rendered in place of the tree

  rows = {}, -- 1:1 with buffer lines: { kind, node?, depth, text? }
  pending = 0, -- number of in-flight LSP requests
  requests = {}, -- handles to cancel on teardown

  win = { tree = nil, preview = nil },
  buf = { tree = nil, preview = nil },
  wincfg = { tree = nil, preview = nil }, -- last full config, re-applied on title updates
  origin = { win = nil, buf = nil },

  spinner = { timer = nil, idx = 1 },
  preview = { timer = nil, enabled = true, cache = {}, last_key = nil },
  augroup = nil,
  help_win = nil,
  help_buf = nil,
}

---------------------------------------------------------------------------
-- Small helpers
---------------------------------------------------------------------------

local function valid_win(w)
  return w ~= nil and api.nvim_win_is_valid(w)
end

--- Set window-local options. `nvim_set_option_value` is used rather than
--- `vim.wo[win]` because indexing `vim.wo` by window id only works on 0.10+.
local function set_win_options(win, options)
  for name, value in pairs(options) do
    pcall(api.nvim_set_option_value, name, value, { win = win, scope = 'local' })
  end
end

local function valid_buf(b)
  return b ~= nil and api.nvim_buf_is_valid(b)
end

local function notify(msg, level)
  (cfg.notify or vim.notify)(msg, level or vim.log.levels.INFO, { title = 'Call Hierarchy' })
end

local function spinner_frame()
  local frames = cfg.spinner.frames
  return frames[(S.spinner.idx - 1) % #frames + 1]
end

local function direction_label()
  return S.direction == 'outgoing' and 'Outgoing Calls' or 'Incoming Calls'
end

local function direction_icon()
  return S.direction == 'outgoing' and cfg.icons.outgoing or cfg.icons.incoming
end

local function kind_icon(kind)
  return cfg.icons.kinds[kind] or cfg.icons.kinds.default
end

--- Group symbol kinds into three colourable buckets, mirroring VS Code's
--- icon colouring (callables / types / everything else).
local CALLABLE = { [6] = true, [9] = true, [12] = true, [24] = true }
local TYPEISH = { [2] = true, [3] = true, [4] = true, [5] = true, [10] = true, [11] = true, [23] = true }

local function kind_hl(kind)
  if CALLABLE[kind] then
    return 'CallHierarchyIconFunction'
  elseif TYPEISH[kind] then
    return 'CallHierarchyIconType'
  end
  return 'CallHierarchyIcon'
end

--- Path shown next to a symbol: relative to cwd when possible, else basename.
local function display_path(uri)
  local ok, fname = pcall(vim.uri_to_fname, uri)
  if not ok then
    return uri
  end
  local rel = vim.fn.fnamemodify(fname, ':.')
  if #rel > cfg.window.max_path_len then
    rel = cfg.icons.ellipsis .. rel:sub(#rel - cfg.window.max_path_len + 1)
  end
  return rel
end

--- The location a node "is": its first call site when it has one, otherwise the
--- symbol's own selection range. Used for both the preview and `jump to call`.
---@param node CHNode
---@return string uri, table range
local function call_location(node)
  local range = node.call_ranges and node.call_ranges[1]
  if range then
    return node.call_uri, range
  end
  return node.item.uri, node.item.selectionRange or node.item.range
end

--- The location a node is *defined* at. Used by `jump to definition`.
---@param node CHNode
local function def_location(node)
  return node.item.uri, node.item.selectionRange or node.item.range
end

local function offset_encoding()
  local client = S.client_id and lsp.get_client_by_id(S.client_id)
  return (client and client.offset_encoding) or 'utf-16'
end

---------------------------------------------------------------------------
-- Request bookkeeping
---------------------------------------------------------------------------

local function track(handle)
  if handle then
    S.requests[#S.requests + 1] = handle
  end
end

local function cancel_all_requests()
  for _, handle in ipairs(S.requests) do
    lsp.cancel(handle)
  end
  S.requests = {}
  S.pending = 0
end

---------------------------------------------------------------------------
-- Spinner
---------------------------------------------------------------------------

local update_title, render -- forward declarations

local function stop_spinner()
  if S.spinner.timer then
    S.spinner.timer:stop()
    if not S.spinner.timer:is_closing() then
      S.spinner.timer:close()
    end
    S.spinner.timer = nil
  end
end

--- The spinner timer is only alive while requests are in flight; it repaints
--- the window title and any rows currently showing a loading indicator.
local function start_spinner()
  if S.spinner.timer then
    return
  end
  S.spinner.timer = uv.new_timer()
  S.spinner.timer:start(
    0,
    cfg.spinner.interval,
    vim.schedule_wrap(function()
      if not valid_win(S.win.tree) or S.pending == 0 then
        stop_spinner()
        update_title()
        render()
        return
      end
      S.spinner.idx = S.spinner.idx + 1
      update_title()
      render()
    end)
  )
end

---------------------------------------------------------------------------
-- Tree model
---------------------------------------------------------------------------

---@return CHNode
local function new_node(item, call_uri, from_ranges, parent, client_id)
  return {
    item = item,
    call_uri = call_uri,
    call_ranges = from_ranges or {},
    children = nil,
    expanded = false,
    loading = false,
    parent = parent,
    client_id = client_id or (parent and parent.client_id) or S.client_id,
  }
end

--- Guard against recursive hierarchies (`a -> b -> a`), which are extremely
--- common and would otherwise let the user expand forever.
---@param node CHNode
---@return boolean
local function is_recursive(node)
  local ancestor = node.parent
  while ancestor do
    if ancestor.item.uri == node.item.uri and ancestor.item.name == node.item.name then
      return true
    end
    ancestor = ancestor.parent
  end
  return false
end

--- Flatten the visible part of the tree into renderable rows.
local function flatten(node, out, depth)
  out[#out + 1] = { kind = 'node', node = node, depth = depth }
  if not node.expanded then
    return
  end
  if node.children == nil then
    if node.loading then
      out[#out + 1] = { kind = 'loading', depth = depth + 1 }
    end
    return
  end
  if #node.children == 0 then
    out[#out + 1] = {
      kind = 'empty',
      depth = depth + 1,
      text = S.direction == 'outgoing' and 'No outgoing calls' or 'No incoming calls',
    }
    return
  end
  for _, child in ipairs(node.children) do
    flatten(child, out, depth + 1)
  end
end

---------------------------------------------------------------------------
-- Rendering
---------------------------------------------------------------------------

--- Build one buffer line plus the byte-ranged highlight segments for it.
---@return string text, table[] segments
local function format_row(row)
  local text, segments = '', {}

  local function add(str, hl)
    if not str or str == '' then
      return
    end
    local from = #text
    text = text .. str
    if hl then
      segments[#segments + 1] = { from = from, to = #text, hl = hl }
    end
  end

  add(string.rep(cfg.icons.indent, row.depth))

  if row.kind == 'status' then
    add(spinner_frame() .. ' ', 'CallHierarchySpinner')
    add(row.text, 'CallHierarchyHint')
    return text, segments
  end

  if row.kind == 'error' then
    add(cfg.icons.error .. ' ', 'CallHierarchyError')
    add(row.text, 'CallHierarchyError')
    return text, segments
  end

  if row.kind == 'loading' then
    add('  ')
    add(spinner_frame() .. ' ', 'CallHierarchySpinner')
    add('Resolving…', 'CallHierarchyHint')
    return text, segments
  end

  if row.kind == 'empty' then
    add('  ')
    add(cfg.icons.empty .. ' ' .. row.text, 'CallHierarchyHint')
    return text, segments
  end

  local node = row.node

  -- Expander: spinner while fetching, leaf marker once we know there is nothing
  -- underneath, chevron otherwise.
  if node.loading then
    add(spinner_frame() .. ' ', 'CallHierarchySpinner')
  elseif node.children and #node.children == 0 then
    add(cfg.icons.chevron_leaf .. ' ', 'CallHierarchyChevron')
  elseif node.expanded then
    local from = #text
    add(cfg.icons.chevron_open .. ' ', 'CallHierarchyChevron')
    row.chevron = { from = from, to = from + #cfg.icons.chevron_open }
  else
    local from = #text
    add(cfg.icons.chevron_closed .. ' ', 'CallHierarchyChevron')
    row.chevron = { from = from, to = from + #cfg.icons.chevron_closed }
  end

  add(kind_icon(node.item.kind) .. ' ', kind_hl(node.item.kind))
  add(node.item.name or '<anonymous>', node.parent and 'CallHierarchyName' or 'CallHierarchyRootName')

  if node.item.detail and node.item.detail ~= '' then
    add(' ' .. node.item.detail, 'CallHierarchyDetail')
  end

  local sites = #(node.call_ranges or {})
  if sites > 1 then
    add((' %s%d'):format(cfg.icons.multiple, sites), 'CallHierarchyCount')
  end

  if is_recursive(node) then
    add(' ' .. cfg.icons.recursive, 'CallHierarchyHint')
  end

  local uri, range = call_location(node)
  add('  ' .. display_path(uri), 'CallHierarchyPath')
  add((':%d:%d'):format(range.start.line + 1, range.start.character + 1), 'CallHierarchyLineNr')

  return text, segments
end

--- Repaint the tree buffer. Keeps the cursor anchored to the same *node* across
--- re-renders (rather than the same line number) so expanding a node above the
--- cursor does not move the selection.
render = function()
  if not valid_buf(S.buf.tree) then
    return
  end

  -- Remember what was selected before we rebuild the rows.
  local anchor
  if valid_win(S.win.tree) then
    local lnum = api.nvim_win_get_cursor(S.win.tree)[1]
    anchor = S.rows[lnum] and S.rows[lnum].node
  end

  S.rows = {}
  if S.error then
    S.rows[1] = { kind = 'error', depth = 0, text = S.error }
  elseif S.root then
    flatten(S.root, S.rows, 0)
  else
    S.rows[1] = { kind = 'status', depth = 0, text = S.status or 'Fetching call hierarchy…' }
  end

  local lines, all_segments = {}, {}
  for i, row in ipairs(S.rows) do
    lines[i], all_segments[i] = format_row(row)
  end

  vim.bo[S.buf.tree].modifiable = true
  api.nvim_buf_set_lines(S.buf.tree, 0, -1, false, lines)
  vim.bo[S.buf.tree].modifiable = false

  api.nvim_buf_clear_namespace(S.buf.tree, NS_TREE, 0, -1)
  for lnum, segments in ipairs(all_segments) do
    for _, seg in ipairs(segments) do
      pcall(api.nvim_buf_set_extmark, S.buf.tree, NS_TREE, lnum - 1, seg.from, {
        end_col = seg.to,
        hl_group = seg.hl,
      })
    end
  end

  -- Restore the selection.
  if valid_win(S.win.tree) then
    local target = 1
    if anchor then
      for i, row in ipairs(S.rows) do
        if row.node == anchor then
          target = i
          break
        end
      end
    end
    target = math.min(math.max(target, 1), math.max(#lines, 1))
    pcall(api.nvim_win_set_cursor, S.win.tree, { target, 0 })
  end
end

---------------------------------------------------------------------------
-- Window chrome (title / footer)
---------------------------------------------------------------------------

local function title_chunks()
  local chunks = {}
  chunks[#chunks + 1] = { ' ', 'CallHierarchyTitle' }
  if S.pending > 0 then
    chunks[#chunks + 1] = { spinner_frame() .. ' ', 'CallHierarchySpinner' }
  else
    chunks[#chunks + 1] = { direction_icon() .. ' ', 'CallHierarchyTitleIcon' }
  end
  chunks[#chunks + 1] = { direction_label(), 'CallHierarchyTitle' }
  local name = S.root_item and S.root_item.name
  if name then
    chunks[#chunks + 1] = { ' • ' .. name, 'CallHierarchyTitleSymbol' }
  end
  if S.pending > 0 then
    chunks[#chunks + 1] = { '  (loading…)', 'CallHierarchyHint' }
  end
  chunks[#chunks + 1] = { ' ', 'CallHierarchyTitle' }
  return chunks
end

--- Re-apply the stored window config with a fresh title. We re-send the whole
--- config (rather than a partial one) because partial float reconfiguration is
--- not uniformly supported across the Neovim versions we target.
update_title = function()
  if not valid_win(S.win.tree) or not S.wincfg.tree then
    return
  end
  if cfg.window.border == 'none' then
    return -- titles require a border
  end
  local conf = vim.deepcopy(S.wincfg.tree)
  conf.title = title_chunks()
  conf.title_pos = 'left'
  if HAS_FOOTER and cfg.window.show_footer then
    conf.footer = { { ' ' .. cfg.window.footer_hint .. ' ', 'CallHierarchyHint' } }
    conf.footer_pos = 'right'
  end
  pcall(api.nvim_win_set_config, S.win.tree, conf)
end

---------------------------------------------------------------------------
-- Preview pane
---------------------------------------------------------------------------

--- Read a file's lines without touching (or creating) a user buffer. Results are
--- cached for the lifetime of the hierarchy window.
---@return string[] lines, string filetype
local function read_uri(uri)
  local cached = S.preview.cache[uri]
  if cached then
    return cached.lines, cached.filetype
  end

  local ok, fname = pcall(vim.uri_to_fname, uri)
  local lines, filetype = {}, ''
  if ok then
    local bufnr = vim.fn.bufnr(fname)
    if bufnr > 0 and api.nvim_buf_is_loaded(bufnr) then
      -- Prefer live buffer contents so unsaved edits are reflected.
      lines = api.nvim_buf_get_lines(bufnr, 0, -1, false)
      filetype = vim.bo[bufnr].filetype
    elseif vim.fn.filereadable(fname) == 1 then
      lines = vim.fn.readfile(fname)
      filetype = vim.filetype.match({ filename = fname }) or ''
    else
      lines = { '-- unreadable: ' .. fname }
    end
  else
    lines = { '-- unsupported uri: ' .. uri }
  end

  S.preview.cache[uri] = { lines = lines, filetype = filetype }
  return lines, filetype
end

--- Paint the preview window with the location of the currently selected node.
local function update_preview()
  if not S.preview.enabled or not valid_win(S.win.preview) or not valid_buf(S.buf.preview) then
    return
  end
  if not valid_win(S.win.tree) then
    return
  end

  local lnum = api.nvim_win_get_cursor(S.win.tree)[1]
  local row = S.rows[lnum]
  local node = row and row.node

  if not node then
    vim.bo[S.buf.preview].modifiable = true
    api.nvim_buf_set_lines(S.buf.preview, 0, -1, false, {})
    vim.bo[S.buf.preview].modifiable = false
    api.nvim_buf_clear_namespace(S.buf.preview, NS_PREVIEW, 0, -1)
    S.preview.last_key = nil
    return
  end

  local uri, range = call_location(node)
  local key = ('%s:%d:%d'):format(uri, range.start.line, range.start.character)
  local lines, filetype = read_uri(uri)

  -- Avoid redundant repaints while the spinner ticks.
  if S.preview.last_key ~= key then
    vim.bo[S.buf.preview].modifiable = true
    api.nvim_buf_set_lines(S.buf.preview, 0, -1, false, lines)
    vim.bo[S.buf.preview].modifiable = false
    if vim.bo[S.buf.preview].filetype ~= filetype then
      vim.bo[S.buf.preview].filetype = filetype
    end
    S.preview.last_key = key
  end

  -- Highlight every call site in this file that belongs to the node, and centre
  -- on the first one.
  api.nvim_buf_clear_namespace(S.buf.preview, NS_PREVIEW, 0, -1)
  local encoding = offset_encoding()
  local ranges = (#(node.call_ranges or {}) > 0 and node.call_uri == uri) and node.call_ranges or { range }
  for _, r in ipairs(ranges) do
    local start_line = lines[r.start.line + 1] or ''
    local end_line = lines[r['end'].line + 1] or ''
    pcall(api.nvim_buf_set_extmark, S.buf.preview, NS_PREVIEW, r.start.line, lsp.byte_offset(start_line, r.start.character, encoding), {
      end_row = r['end'].line,
      end_col = lsp.byte_offset(end_line, r['end'].character, encoding),
      hl_group = 'CallHierarchyCallSite',
      strict = false,
    })
    pcall(api.nvim_buf_set_extmark, S.buf.preview, NS_PREVIEW, r.start.line, 0, {
      line_hl_group = 'CallHierarchyPreviewLine',
      strict = false,
    })
  end

  local target = math.min(range.start.line + 1, math.max(#lines, 1))
  pcall(api.nvim_win_set_cursor, S.win.preview, { target, 0 })
  api.nvim_win_call(S.win.preview, function()
    vim.cmd('normal! zz')
  end)
end

--- Debounced entry point used by the CursorMoved autocmd.
local function schedule_preview()
  if not S.preview.enabled then
    return
  end
  if S.preview.timer then
    S.preview.timer:stop()
    if not S.preview.timer:is_closing() then
      S.preview.timer:close()
    end
    S.preview.timer = nil
  end
  S.preview.timer = uv.new_timer()
  S.preview.timer:start(
    cfg.preview.debounce,
    0,
    vim.schedule_wrap(function()
      update_preview()
    end)
  )
end

---------------------------------------------------------------------------
-- Lazy child resolution
---------------------------------------------------------------------------

--- Fetch a node's children, if we have not already. Returns immediately; the
--- tree repaints itself when the reply lands. Nothing here blocks, so deeply
--- nested expansions stay responsive.
---@param node CHNode
---@param on_done fun()|nil
local function fetch_children(node, on_done)
  if node.children ~= nil or node.loading then
    if on_done then
      on_done()
    end
    return
  end

  node.loading = true
  S.pending = S.pending + 1
  start_spinner()
  update_title()
  render()

  local session = S.session
  local handle
  handle = lsp.calls({
    client_id = node.client_id,
    bufnr = S.origin.buf,
    direction = S.direction,
    item = node.item,
    parent_uri = node.item.uri,
  }, function(err, entries)
    -- Drop replies that belong to a previous window/direction.
    if session ~= S.session then
      return
    end

    node.loading = false
    S.pending = math.max(0, S.pending - 1)
    for i, h in ipairs(S.requests) do
      if h == handle then
        table.remove(S.requests, i)
        break
      end
    end

    node.children = {}
    if err then
      notify(err, vim.log.levels.WARN)
    else
      for _, entry in ipairs(entries or {}) do
        node.children[#node.children + 1] =
          new_node(entry.item, entry.call_uri, entry.from_ranges, node, node.client_id)
      end
      if #node.children == 0 and node == S.root then
        notify(
          ('No %s calls for "%s".'):format(
            S.direction == 'outgoing' and 'outgoing' or 'incoming',
            node.item.name or '?'
          ),
          vim.log.levels.INFO
        )
      end
    end

    if S.pending == 0 then
      stop_spinner()
    end
    update_title()
    render()
    if on_done then
      on_done()
    end
  end)

  if handle then
    track(handle)
  else
    node.loading = false
    node.children = {}
    S.pending = math.max(0, S.pending - 1)
    if S.pending == 0 then
      stop_spinner()
    end
    update_title()
    render()
  end
end

---------------------------------------------------------------------------
-- Actions (bound to keys further down)
---------------------------------------------------------------------------

---@return CHNode|nil
local function current_node()
  if not valid_win(S.win.tree) then
    return nil
  end
  local lnum = api.nvim_win_get_cursor(S.win.tree)[1]
  local row = S.rows[lnum]
  return row and row.node or nil
end

local function expand(node)
  if not node then
    return
  end
  if is_recursive(node) and not node.expanded and node.children == nil then
    notify(('"%s" is already on this branch — expanding would recurse.'):format(node.item.name or '?'))
    return
  end
  node.expanded = true
  fetch_children(node, function()
    render()
    schedule_preview()
  end)
  render()
end

local function collapse(node)
  if not node then
    return
  end
  if node.expanded then
    node.expanded = false
  elseif node.parent then
    -- Already collapsed: hop to the parent, like a file tree would.
    for i, row in ipairs(S.rows) do
      if row.node == node.parent then
        pcall(api.nvim_win_set_cursor, S.win.tree, { i, 0 })
        break
      end
    end
  end
  render()
  schedule_preview()
end

local function toggle_expand(node)
  if not node then
    return
  end
  if node.expanded then
    collapse(node)
  else
    expand(node)
  end
end

--- Open a location in a real window, outside the floats.
---@param uri string
---@param range table
---@param open_cmd string|nil  'split' | 'vsplit' | 'tabedit' | nil (reuse origin)
local function open_location(uri, range, open_cmd)
  local target_win = valid_win(S.origin.win) and S.origin.win or nil
  local encoding = offset_encoding()

  if cfg.close_on_jump then
    M.close()
  end

  if target_win then
    pcall(api.nvim_set_current_win, target_win)
  end
  if open_cmd then
    vim.cmd(open_cmd)
  end

  local location = { uri = uri, range = range }
  if vim.lsp.util.show_document then -- 0.10+
    vim.lsp.util.show_document(location, encoding, { focus = true, reuse_win = false })
  else
    vim.lsp.util.jump_to_location(location, encoding, true) ---@diagnostic disable-line: deprecated
  end
  vim.cmd('normal! zz')
end

local function jump(node, what, open_cmd)
  if not node then
    return
  end
  local uri, range
  if what == 'definition' then
    uri, range = def_location(node)
  else
    uri, range = call_location(node)
  end
  open_location(uri, range, open_cmd)
end

---------------------------------------------------------------------------
-- Help popup
---------------------------------------------------------------------------

local function close_help()
  if valid_win(S.help_win) then
    pcall(api.nvim_win_close, S.help_win, true)
  end
  if valid_buf(S.help_buf) then
    pcall(api.nvim_buf_delete, S.help_buf, { force = true })
  end
  S.help_win, S.help_buf = nil, nil
end

local function toggle_help()
  if valid_win(S.help_win) then
    close_help()
    return
  end

  local order = {
    { 'toggle_expand', 'Expand / collapse node' },
    { 'expand', 'Expand node' },
    { 'collapse', 'Collapse node / go to parent' },
    { 'jump_call', 'Jump to the call site' },
    { 'jump_definition', 'Jump to the symbol definition' },
    { 'open_split', 'Open call site in a horizontal split' },
    { 'open_vsplit', 'Open call site in a vertical split' },
    { 'open_tab', 'Open call site in a new tab' },
    { 'toggle_direction', 'Switch incoming / outgoing' },
    { 'toggle_preview', 'Toggle the preview pane' },
    { 'refresh', 'Refetch the hierarchy' },
    { 'help', 'Toggle this help' },
    { 'close', 'Close' },
  }

  local lines = { '', '  Call Hierarchy — keymaps', '' }
  for _, entry in ipairs(order) do
    local keys = cfg.keymaps[entry[1]]
    if keys and #keys > 0 then
      lines[#lines + 1] = ('  %-18s %s'):format(table.concat(keys, ', '), entry[2])
    end
  end
  lines[#lines + 1] = ''

  local width = 0
  for _, l in ipairs(lines) do
    width = math.max(width, api.nvim_strwidth(l))
  end

  S.help_buf = api.nvim_create_buf(false, true)
  api.nvim_buf_set_lines(S.help_buf, 0, -1, false, lines)
  vim.bo[S.help_buf].modifiable = false
  vim.bo[S.help_buf].bufhidden = 'wipe'

  -- Opened unfocused, then entered: `WinEnter` must not fire before `S.help_win`
  -- is assigned, or the `close_on_focus_lost` guard would tear the UI down.
  S.help_win = api.nvim_open_win(S.help_buf, false, {
    relative = 'editor',
    width = width + 2,
    height = #lines,
    row = math.max(0, math.floor((vim.o.lines - #lines) / 2)),
    col = math.max(0, math.floor((vim.o.columns - width) / 2)),
    style = 'minimal',
    border = cfg.window.border,
    zindex = (cfg.window.zindex or 50) + 10,
  })
  set_win_options(S.help_win, {
    winhighlight = 'Normal:CallHierarchyNormal,FloatBorder:CallHierarchyBorder',
  })
  api.nvim_set_current_win(S.help_win)

  for _, key in ipairs({ 'q', '<Esc>', '?' }) do
    vim.keymap.set('n', key, function()
      close_help()
      if valid_win(S.win.tree) then
        api.nvim_set_current_win(S.win.tree)
      end
    end, { buffer = S.help_buf, nowait = true, silent = true })
  end
end

---------------------------------------------------------------------------
-- Window construction
---------------------------------------------------------------------------

--- Compute the geometry of both floats. Border cells count towards the overall
--- footprint, which is why each pane loses 2 columns / 2 rows.
local function geometry()
  local columns, rows = vim.o.columns, vim.o.lines
  local total_w = math.max(60, math.floor(columns * cfg.window.width_ratio))
  local total_h = math.max(12, math.floor((rows - 4) * cfg.window.height_ratio))
  local row = math.max(0, math.floor((rows - total_h) / 2) - 1)
  local col = math.max(0, math.floor((columns - total_w) / 2))

  local g = {}
  if not S.preview.enabled then
    g.tree = { row = row, col = col, width = total_w - 2, height = total_h - 2 }
    return g
  end

  if cfg.layout == 'vertical' then
    local tree_h = math.max(3, math.floor((total_h - 4) * cfg.window.tree_ratio))
    g.tree = { row = row, col = col, width = total_w - 2, height = tree_h }
    g.preview = {
      row = row + tree_h + 2,
      col = col,
      width = total_w - 2,
      height = math.max(3, total_h - 4 - tree_h),
    }
  else
    local tree_w = math.max(24, math.floor((total_w - 4) * cfg.window.tree_ratio))
    g.tree = { row = row, col = col, width = tree_w, height = total_h - 2 }
    g.preview = {
      row = row,
      col = col + tree_w + 2,
      width = math.max(20, total_w - 4 - tree_w),
      height = total_h - 2,
    }
  end
  return g
end

local function float_config(box, title)
  local conf = {
    relative = 'editor',
    row = box.row,
    col = box.col,
    width = box.width,
    height = box.height,
    style = 'minimal',
    border = cfg.window.border,
    zindex = cfg.window.zindex,
  }
  if title and cfg.window.border ~= 'none' then
    conf.title = title
    conf.title_pos = 'left'
  end
  return conf
end

--- Re-place existing windows after a `VimResized` or a preview toggle.
local function relayout()
  local g = geometry()

  if valid_win(S.win.tree) then
    S.wincfg.tree = float_config(g.tree)
    update_title()
  end

  if S.preview.enabled and g.preview then
    if valid_win(S.win.preview) then
      S.wincfg.preview = float_config(g.preview, { { ' Preview ', 'CallHierarchyTitle' } })
      pcall(api.nvim_win_set_config, S.win.preview, S.wincfg.preview)
    end
  elseif valid_win(S.win.preview) then
    pcall(api.nvim_win_close, S.win.preview, true)
    S.win.preview = nil
  end
end

local function set_keymaps()
  local buf = S.buf.tree
  local function map(action, fn)
    for _, key in ipairs(cfg.keymaps[action] or {}) do
      vim.keymap.set('n', key, fn, { buffer = buf, nowait = true, silent = true, desc = 'CallHierarchy: ' .. action })
    end
  end

  map('toggle_expand', function()
    toggle_expand(current_node())
  end)
  map('expand', function()
    expand(current_node())
  end)
  map('collapse', function()
    collapse(current_node())
  end)
  map('jump_call', function()
    jump(current_node(), 'call')
  end)
  map('jump_definition', function()
    jump(current_node(), 'definition')
  end)
  map('open_split', function()
    jump(current_node(), 'call', 'split')
  end)
  map('open_vsplit', function()
    jump(current_node(), 'call', 'vsplit')
  end)
  map('open_tab', function()
    jump(current_node(), 'call', 'tabedit')
  end)
  map('toggle_direction', function()
    M.toggle_direction()
  end)
  map('toggle_preview', function()
    M.toggle_preview()
  end)
  map('refresh', function()
    M.refresh()
  end)
  map('help', toggle_help)
  map('close', function()
    M.close()
  end)

  -- Clicking a chevron toggles expansion, like VS Code's twisty. Anywhere else
  -- the click falls through to Neovim's built-in mouse handling.
  vim.keymap.set('n', '<LeftMouse>', function()
    local pos = vim.fn.getmousepos()
    local row = S.rows[pos.line]
    local chevron = row and row.chevron
    local col = pos.column - 1
    if pos.winid == S.win.tree and chevron and col >= chevron.from and col < chevron.to then
      api.nvim_win_set_cursor(S.win.tree, { pos.line, 0 })
      toggle_expand(row.node)
      return
    end
    api.nvim_feedkeys(api.nvim_replace_termcodes('<LeftMouse>', true, false, true), 'n', false)
  end, { buffer = buf, nowait = true, silent = true, desc = 'CallHierarchy: click chevron to toggle expand' })
end

local function set_autocmds()
  S.augroup = api.nvim_create_augroup('CallHierarchyWindow', { clear = true })

  -- Live preview follows the cursor.
  api.nvim_create_autocmd({ 'CursorMoved' }, {
    group = S.augroup,
    buffer = S.buf.tree,
    callback = schedule_preview,
  })

  -- Closing the tree window (`:q`, `<C-w>c`, …) tears the whole thing down.
  api.nvim_create_autocmd('WinClosed', {
    group = S.augroup,
    pattern = tostring(S.win.tree),
    callback = function()
      vim.schedule(function()
        M.close()
      end)
    end,
  })

  -- Leaving the floats entirely is treated as dismissal, matching how most
  -- pickers behave. Guarded so moving between tree and preview is fine.
  if cfg.close_on_focus_lost then
    api.nvim_create_autocmd('WinEnter', {
      group = S.augroup,
      callback = function()
        local win = api.nvim_get_current_win()
        if win ~= S.win.tree and win ~= S.win.preview and win ~= S.help_win then
          M.close()
        end
      end,
    })
  end

  api.nvim_create_autocmd('VimResized', {
    group = S.augroup,
    callback = function()
      if M.is_open() then
        relayout()
      end
    end,
  })
end

local function create_windows()
  local g = geometry()

  S.buf.tree = api.nvim_create_buf(false, true)
  vim.bo[S.buf.tree].bufhidden = 'wipe'
  vim.bo[S.buf.tree].filetype = 'callhierarchy'
  vim.bo[S.buf.tree].modifiable = false
  api.nvim_buf_set_name(S.buf.tree, 'call-hierarchy://tree')

  S.wincfg.tree = float_config(g.tree)
  S.win.tree = api.nvim_open_win(S.buf.tree, true, S.wincfg.tree)
  set_win_options(S.win.tree, {
    winhighlight = 'Normal:CallHierarchyNormal,FloatBorder:CallHierarchyBorder,FloatTitle:CallHierarchyTitle,CursorLine:CallHierarchyCursorLine',
    cursorline = true,
    wrap = false,
    number = false,
    relativenumber = false,
    signcolumn = 'no',
    foldenable = false,
    scrolloff = 2,
  })

  if S.preview.enabled and g.preview then
    S.buf.preview = api.nvim_create_buf(false, true)
    vim.bo[S.buf.preview].bufhidden = 'wipe'
    vim.bo[S.buf.preview].modifiable = false
    api.nvim_buf_set_name(S.buf.preview, 'call-hierarchy://preview')

    S.wincfg.preview = float_config(g.preview, { { ' Preview ', 'CallHierarchyTitle' } })
    S.win.preview = api.nvim_open_win(S.buf.preview, false, S.wincfg.preview)
    set_win_options(S.win.preview, {
      winhighlight = 'Normal:CallHierarchyNormal,FloatBorder:CallHierarchyBorder,FloatTitle:CallHierarchyTitle',
      number = true,
      relativenumber = false,
      cursorline = true,
      wrap = false,
      signcolumn = 'no',
      foldenable = false,
    })
  end

  set_keymaps()
  set_autocmds()
  update_title()
end

---------------------------------------------------------------------------
-- Public API
---------------------------------------------------------------------------

---@param config table
function M.setup(config)
  cfg = config
  S.preview.enabled = cfg.preview.enabled
end

function M.is_open()
  return valid_win(S.win.tree)
end

--- Open the window immediately in a "loading" state, before the LSP has replied.
--- Showing the frame first is what makes the feature feel instant.
---@param opts { direction: 'incoming'|'outgoing', origin_win: integer, origin_buf: integer, status: string|nil }
function M.open_loading(opts)
  M.close()

  S.session = S.session + 1
  S.direction = opts.direction
  S.origin.win = opts.origin_win
  S.origin.buf = opts.origin_buf
  S.root, S.root_item, S.client_id = nil, nil, nil
  S.error = nil
  S.status = opts.status or 'Fetching call hierarchy…'
  S.pending = 1 -- the prepare request itself
  S.preview.cache = {}
  S.preview.last_key = nil

  create_windows()
  start_spinner()
  render()
end

--- Install the resolved root item and expand it.
---@param item table CallHierarchyItem
---@param client_id integer
function M.set_root(item, client_id)
  if not M.is_open() then
    return
  end
  S.pending = math.max(0, S.pending - 1)
  S.client_id = client_id
  S.root_item = item
  S.error = nil
  S.root = new_node(item, item.uri, { item.selectionRange or item.range }, nil, client_id)
  if cfg.auto_expand_root then
    S.root.expanded = true
    fetch_children(S.root, function()
      schedule_preview()
    end)
  end
  if S.pending == 0 then
    stop_spinner()
  end
  update_title()
  render()
  schedule_preview()
end

--- Terminal failure while resolving the root: either show it in place or close
--- the window and fall back to a plain notification.
---@param message string
function M.fail(message)
  S.pending = 0
  stop_spinner()
  if cfg.close_on_error then
    M.close()
    notify(message, vim.log.levels.WARN)
    return
  end
  S.error = message
  update_title()
  render()
  notify(message, vim.log.levels.WARN)
end

--- Flip between incoming and outgoing calls, rebuilding the tree from the same
--- root symbol. In-flight requests from the old direction are cancelled.
function M.toggle_direction()
  if not M.is_open() or not S.root_item then
    return
  end
  cancel_all_requests()
  S.session = S.session + 1
  S.direction = S.direction == 'incoming' and 'outgoing' or 'incoming'
  S.preview.last_key = nil
  M.set_root(S.root_item, S.client_id)
end

--- Discard every cached child and refetch from the root.
function M.refresh()
  if not M.is_open() or not S.root_item then
    return
  end
  cancel_all_requests()
  S.session = S.session + 1
  S.preview.cache = {}
  S.preview.last_key = nil
  M.set_root(S.root_item, S.client_id)
end

function M.toggle_preview()
  if not M.is_open() then
    return
  end
  S.preview.enabled = not S.preview.enabled

  if S.preview.enabled then
    local g = geometry()
    if g.preview then
      if not valid_buf(S.buf.preview) then
        S.buf.preview = api.nvim_create_buf(false, true)
        vim.bo[S.buf.preview].bufhidden = 'wipe'
        vim.bo[S.buf.preview].modifiable = false
      end
      S.wincfg.preview = float_config(g.preview, { { ' Preview ', 'CallHierarchyTitle' } })
      S.win.preview = api.nvim_open_win(S.buf.preview, false, S.wincfg.preview)
      set_win_options(S.win.preview, {
        winhighlight = 'Normal:CallHierarchyNormal,FloatBorder:CallHierarchyBorder,FloatTitle:CallHierarchyTitle',
        number = true,
        cursorline = true,
        wrap = false,
        signcolumn = 'no',
      })
    end
  elseif valid_win(S.win.preview) then
    pcall(api.nvim_win_close, S.win.preview, true)
    S.win.preview = nil
  end

  relayout()
  S.preview.last_key = nil
  update_preview()
end

--- Full teardown: timers stopped and closed, requests cancelled, autocmds
--- removed, buffers wiped, windows closed. Idempotent.
function M.close()
  if not S.augroup and not valid_win(S.win.tree) and not valid_buf(S.buf.tree) then
    return
  end

  S.session = S.session + 1 -- invalidate anything still in flight

  stop_spinner()
  if S.preview.timer then
    S.preview.timer:stop()
    if not S.preview.timer:is_closing() then
      S.preview.timer:close()
    end
    S.preview.timer = nil
  end

  cancel_all_requests()
  close_help()

  if S.augroup then
    pcall(api.nvim_del_augroup_by_id, S.augroup)
    S.augroup = nil
  end

  for _, win in ipairs({ S.win.preview, S.win.tree }) do
    if valid_win(win) then
      pcall(api.nvim_win_close, win, true)
    end
  end
  for _, buf in ipairs({ S.buf.preview, S.buf.tree }) do
    if valid_buf(buf) then
      pcall(api.nvim_buf_delete, buf, { force = true })
    end
  end

  S.win = { tree = nil, preview = nil }
  S.buf = { tree = nil, preview = nil }
  S.wincfg = { tree = nil, preview = nil }
  S.rows = {}
  S.root, S.root_item, S.client_id = nil, nil, nil
  S.error, S.status = nil, nil
  S.pending = 0
  S.preview.cache = {}
  S.preview.last_key = nil
  S.preview.enabled = cfg.preview.enabled

  if valid_win(S.origin.win) then
    pcall(api.nvim_set_current_win, S.origin.win)
  end
end

return M
