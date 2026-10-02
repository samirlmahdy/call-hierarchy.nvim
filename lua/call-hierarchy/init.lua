--- call-hierarchy.nvim
---
--- A VS Code-style Call Hierarchy for Neovim: a lazily expanded tree of
--- incoming/outgoing calls in a floating window, with a live source preview.
---
--- Public API:
---   require('call-hierarchy').setup(opts)
---   require('call-hierarchy').incoming_calls()
---   require('call-hierarchy').outgoing_calls()
---   require('call-hierarchy').open('incoming'|'outgoing')
---   require('call-hierarchy').toggle()
---   require('call-hierarchy').close()
---
--- User commands (declared in plugin/call-hierarchy.lua):
---   :CallHierarchy [incoming|outgoing]
---   :CallHierarchyIncoming
---   :CallHierarchyOutgoing
---   :CallHierarchyClose

local M = {}

---------------------------------------------------------------------------
-- Defaults
---------------------------------------------------------------------------

---@class CallHierarchyConfig
M.defaults = {
  --- 'horizontal' -> tree left, preview right. 'vertical' -> tree top, preview bottom.
  layout = 'horizontal',

  window = {
    width_ratio = 0.85, -- fraction of the editor used by both panes together
    height_ratio = 0.80,
    tree_ratio = 0.45, -- share of that space given to the tree pane
    border = 'rounded', -- any nvim_open_win border; 'none' disables the title
    zindex = 50,
    max_path_len = 48, -- paths longer than this are left-truncated
    show_footer = true, -- requires Neovim 0.10+
    footer_hint = '? help  <Tab> direction  <CR> expand  q close',
  },

  preview = {
    enabled = true,
    debounce = 60, -- ms to wait after a cursor move before repainting
  },

  spinner = {
    frames = { '⠋', '⠙', '⠹', '⠸', '⠼', '⠴', '⠦', '⠧', '⠇', '⠏' },
    interval = 80, -- ms per frame
  },

  auto_expand_root = true, -- fetch the first level as soon as the window opens
  close_on_jump = true, -- close the hierarchy after jumping to a location
  close_on_error = false, -- false: render the error inside the window
  close_on_focus_lost = true, -- close when focus moves outside the floats

  --- Nerd Font icons, mirroring VS Code's symbol icon set.
  icons = {
    indent = '  ',
    chevron_open = '󰅀',
    chevron_closed = '󰅂',
    chevron_leaf = ' ',
    incoming = '⇠',
    outgoing = '⇢',
    multiple = '×',
    recursive = '󰑙',
    empty = '󰅖',
    error = '✖',
    ellipsis = '…',
    --- Keys are LSP SymbolKind values (1..26).
    kinds = {
      [1] = '󰈙', -- File
      [2] = '󰆧', -- Module
      [3] = '󰌗', -- Namespace
      [4] = '󰏖', -- Package
      [5] = '󰠱', -- Class
      [6] = '󰆧', -- Method
      [7] = '󰜢', -- Property
      [8] = '󰇽', -- Field
      [9] = '󰆧', -- Constructor
      [10] = '󰕘', -- Enum
      [11] = '󰜰', -- Interface
      [12] = '󰊕', -- Function
      [13] = '󰂡', -- Variable
      [14] = '󰏿', -- Constant
      [15] = '󰀬', -- String
      [16] = '󰎠', -- Number
      [17] = '◩', -- Boolean
      [18] = '󰅪', -- Array
      [19] = '󰅩', -- Object
      [20] = '󰌋', -- Key
      [21] = '󰟢', -- Null
      [22] = '󰕘', -- EnumMember
      [23] = '󰌗', -- Struct
      [24] = '󰉁', -- Event
      [25] = '󰆕', -- Operator
      [26] = '󰊄', -- TypeParameter
      default = '󰅩',
    },
  },

  --- Buffer-local keymaps inside the tree pane. Each entry is a list of lhs
  --- strings; set a key to `{}` to disable that action entirely.
  keymaps = {
    toggle_expand = { '<CR>', 'o' },
    expand = { 'gl' },
    collapse = { 'gh' },
    jump_call = { 'gc' },
    jump_definition = { 'gd', '<C-]>' },
    open_split = { '<C-x>' },
    open_vsplit = { '<C-v>' },
    open_tab = { '<C-t>' },
    toggle_direction = { '<Tab>', 't' },
    toggle_preview = { 'p' },
    refresh = { 'R' },
    help = { '?' },
    close = { 'q', '<Esc>' },
  },

  --- Highlight group -> default link. Override to restyle without touching code.
  highlights = {
    CallHierarchyNormal = 'NormalFloat',
    CallHierarchyBorder = 'FloatBorder',
    CallHierarchyCursorLine = 'Visual',
    CallHierarchyTitle = 'Title',
    CallHierarchyTitleIcon = 'Special',
    CallHierarchyTitleSymbol = 'Identifier',
    CallHierarchyRootName = 'Identifier',
    CallHierarchyName = 'Function',
    CallHierarchyDetail = 'Comment',
    CallHierarchyPath = 'Comment',
    CallHierarchyLineNr = 'LineNr',
    CallHierarchyChevron = 'Delimiter',
    CallHierarchyIcon = 'Identifier',
    CallHierarchyIconFunction = 'Function',
    CallHierarchyIconType = 'Type',
    CallHierarchySpinner = 'DiagnosticInfo',
    CallHierarchyHint = 'Comment',
    CallHierarchyCount = 'Number',
    CallHierarchyError = 'DiagnosticError',
    CallHierarchyCallSite = 'IncSearch',
    CallHierarchyPreviewLine = 'CursorLine',
  },

  --- Swap for your own notifier (nvim-notify, snacks, …).
  notify = vim.notify,
}

---@type CallHierarchyConfig
M.config = vim.deepcopy(M.defaults)

local did_setup = false

---------------------------------------------------------------------------
-- Config merging
---------------------------------------------------------------------------

--- `tbl_deep_extend` merges list-like tables index by index, which would leave
--- stale entries behind when a user shortens a keymap list or a spinner
--- sequence. Those specific tables are therefore replaced wholesale.
local function merge(defaults, opts)
  local merged = vim.tbl_deep_extend('force', vim.deepcopy(defaults), opts or {})

  for action, keys in pairs((opts or {}).keymaps or {}) do
    merged.keymaps[action] = keys
  end
  if opts and opts.spinner and opts.spinner.frames then
    merged.spinner.frames = opts.spinner.frames
  end

  return merged
end

local function define_highlights()
  for group, link in pairs(M.config.highlights) do
    if type(link) == 'string' then
      vim.api.nvim_set_hl(0, group, { link = link, default = true })
    elseif type(link) == 'table' then
      vim.api.nvim_set_hl(0, group, vim.tbl_extend('keep', link, { default = true }))
    end
  end
end

---@param opts CallHierarchyConfig|nil
function M.setup(opts)
  M.config = merge(M.defaults, opts)
  require('call-hierarchy.ui').setup(M.config)

  define_highlights()
  vim.api.nvim_create_autocmd('ColorScheme', {
    group = vim.api.nvim_create_augroup('CallHierarchyHighlights', { clear = true }),
    callback = define_highlights,
  })

  did_setup = true
end

--- Entrypoints are usable without an explicit `setup()` call.
local function ensure_setup()
  if not did_setup then
    M.setup({})
  end
end

---------------------------------------------------------------------------
-- Entrypoints
---------------------------------------------------------------------------

--- Open the call hierarchy for the symbol under the cursor.
---
--- The window appears immediately with a spinner; the `prepareCallHierarchy`
--- round trip and the first level of calls resolve asynchronously behind it.
---@param direction 'incoming'|'outgoing'|nil  defaults to 'incoming'
function M.open(direction)
  ensure_setup()
  direction = direction == 'outgoing' and 'outgoing' or 'incoming'

  local ui = require('call-hierarchy.ui')
  local lsp = require('call-hierarchy.lsp')

  local bufnr = vim.api.nvim_get_current_buf()
  local winid = vim.api.nvim_get_current_win()

  -- Fail fast — and without flashing a window — when nothing can serve us.
  local client, err = lsp.get_client(bufnr)
  if not client then
    M.config.notify(err, vim.log.levels.WARN, { title = 'Call Hierarchy' })
    return
  end

  ui.open_loading({
    direction = direction,
    origin_win = winid,
    origin_buf = bufnr,
    status = ('Fetching call hierarchy from %s…'):format(client.name),
  })

  lsp.prepare(bufnr, winid, function(prepare_err, items, used_client)
    if not ui.is_open() then
      return -- user closed the window while we were waiting
    end
    if prepare_err or not items or not items[1] then
      ui.fail(prepare_err or 'No symbol under the cursor that supports a call hierarchy.')
      return
    end
    -- Servers may return several candidates (e.g. overloads); the first is the
    -- best match for the cursor position, which is what VS Code uses too.
    ui.set_root(items[1], used_client.id)
  end)
end

--- Equivalent to `vim.lsp.buf.incoming_calls()`, rendered as an interactive tree.
function M.incoming_calls()
  M.open('incoming')
end

--- Equivalent to `vim.lsp.buf.outgoing_calls()`, rendered as an interactive tree.
function M.outgoing_calls()
  M.open('outgoing')
end

--- Open the hierarchy, or close it if it is already open.
---@param direction 'incoming'|'outgoing'|nil
function M.toggle(direction)
  ensure_setup()
  local ui = require('call-hierarchy.ui')
  if ui.is_open() then
    ui.close()
  else
    M.open(direction)
  end
end

--- Flip the open window between incoming and outgoing calls.
function M.toggle_direction()
  ensure_setup()
  require('call-hierarchy.ui').toggle_direction()
end

function M.close()
  ensure_setup()
  require('call-hierarchy.ui').close()
end

function M.is_open()
  ensure_setup()
  return require('call-hierarchy.ui').is_open()
end

return M
