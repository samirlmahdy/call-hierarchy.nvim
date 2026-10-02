# call-hierarchy.nvim

A VS Code–style **Call Hierarchy** for Neovim. Opens a floating tree of
incoming/outgoing calls for the symbol under the cursor, with a live source
preview beside it, lazy expansion of each node, and a spinner while the language
server is thinking.

```
╭─ ⇠ Incoming Calls • parse_config ───────────────╮╭─ Preview ───────────────────╮
│ 󰅀 󰊕 parse_config    lua/config/init.lua:12:10   ││  41   local function setup() │
│   󰅀 󰆧 Config:load   lua/config/loader.lua:44:7  ││  42     local cfg =          │
│     󰅂 󰊕 setup ×2    lua/init.lua:41:3           ││  43       parse_config(path) │
│   󰅂 󰊕 reload        lua/config/watch.lua:88:12  ││  44   end                    │
╰──── ? help  <Tab> direction  <CR> expand  q close ╯╰─────────────────────────────╯
```

## Requirements

- Neovim **0.9+** (0.10+ recommended — enables the window footer hint)
- A language server that advertises `callHierarchyProvider`
  (`clangd`, `gopls`, `rust-analyzer`, `pyright`, `lua_ls`, `tsserver`/`vtsls`,
  `jdtls`, …)
- A [Nerd Font](https://www.nerdfonts.com/) for the symbol-kind icons

## Install

### lazy.nvim

```lua
{
  'call-hierarchy.nvim',
  dir = '~/Documents/Github/call-hierarchy.nvim', -- or your fork's repo URL
  cmd = { 'CallHierarchy', 'CallHierarchyIncoming', 'CallHierarchyOutgoing' },
  keys = {
    { '<leader>ci', function() require('call-hierarchy').incoming_calls() end, desc = 'Incoming calls' },
    { '<leader>co', function() require('call-hierarchy').outgoing_calls() end, desc = 'Outgoing calls' },
    { '<leader>ch', function() require('call-hierarchy').toggle() end,         desc = 'Call hierarchy' },
  },
  opts = {},
}
```

`opts = {}` is enough — every option has a default. `setup()` is optional: the
entrypoints apply defaults lazily if you never call it.

### packer.nvim

```lua
use({ 'you/call-hierarchy.nvim', config = function() require('call-hierarchy').setup({}) end })
```

### Recommended `LspAttach` keymaps

Bind only where a server is actually attached:

```lua
vim.api.nvim_create_autocmd('LspAttach', {
  callback = function(args)
    local ch = require('call-hierarchy')
    local opts = { buffer = args.buf, silent = true }
    vim.keymap.set('n', '<leader>ci', ch.incoming_calls, vim.tbl_extend('force', opts, { desc = 'Incoming calls' }))
    vim.keymap.set('n', '<leader>co', ch.outgoing_calls, vim.tbl_extend('force', opts, { desc = 'Outgoing calls' }))
  end,
})
```

## Commands

| Command                    | Description                                      |
| -------------------------- | ------------------------------------------------ |
| `:CallHierarchy [dir]`     | Open for the symbol under the cursor (`incoming` by default) |
| `:CallHierarchyIncoming`   | Calls **to** the symbol under the cursor         |
| `:CallHierarchyOutgoing`   | Calls **from** the symbol under the cursor       |
| `:CallHierarchyToggle`     | Open, or close if already open                   |
| `:CallHierarchyClose`      | Close the window                                 |

## Keymaps (inside the tree pane)

| Key            | Action                                  |
| -------------- | --------------------------------------- |
| `<CR>` / `o`   | Expand / collapse (fetches children lazily) |
| `gl`           | Expand                                  |
| `gh`           | Collapse, or jump to the parent node    |
| `j` / `k`      | Move (plain Neovim motions)             |
| `gc`           | Jump to the **call site**               |
| `gd` / `<C-]>` | Jump to the symbol **definition**       |
| `<C-x>` / `<C-v>` / `<C-t>` | Open the call site in a split / vsplit / tab |
| `<Tab>` / `t`  | Toggle Incoming ⇄ Outgoing              |
| `p`            | Toggle the preview pane                 |
| `R`            | Refetch the whole hierarchy             |
| `?`            | Keymap help                             |
| `q` / `<Esc>`  | Close                                   |

## Reading the tree

```
󰅀 󰆧 Config:load   lua/config/loader.lua:44:7
│  │  │             └─ file and `line:col` of the call site
│  │  └─ symbol name (plus the server's `detail`, dimmed, when present)
│  └─ Nerd Font icon for the LSP SymbolKind
└─ chevron: ▾ expanded · ▸ collapsed · blank = no calls underneath
```

- `×N` after a name means the symbol calls / is called **N times** in that file;
  all of those call sites are highlighted in the preview pane.
- `󰑙` marks a node that already appears higher on the same branch. Expanding it
  is blocked so recursive call graphs cannot be unfolded forever.
- The direction, the root symbol, and the loading spinner live in the window
  title: `⇠ Incoming Calls • parse_config  (loading…)`.

## Configuration

Defaults shown; pass only what you want to change.

```lua
require('call-hierarchy').setup({
  layout = 'horizontal',           -- 'horizontal' (tree | preview) or 'vertical' (tree / preview)

  window = {
    width_ratio = 0.85,            -- share of the editor used by both panes
    height_ratio = 0.80,
    tree_ratio = 0.45,             -- share of that space given to the tree
    border = 'rounded',            -- 'none' disables the title/footer
    zindex = 50,
    max_path_len = 48,             -- longer paths are left-truncated with '…'
    show_footer = true,            -- Neovim 0.10+
    footer_hint = '? help  <Tab> direction  <CR> expand  q close',
  },

  preview = {
    enabled = true,
    debounce = 60,                 -- ms after a cursor move before repainting
  },

  spinner = {
    frames = { '⠋', '⠙', '⠹', '⠸', '⠼', '⠴', '⠦', '⠧', '⠇', '⠏' },
    interval = 80,                 -- ms per frame
  },

  auto_expand_root = true,         -- fetch the first level as the window opens
  close_on_jump = true,            -- close after jumping to a location
  close_on_error = false,          -- false: render the error inside the window
  close_on_focus_lost = true,      -- close when focus leaves the floats

  icons = { --[[ chevrons, direction arrows, and kinds[1..26] — see init.lua ]] },
  keymaps = { --[[ see the table above; set an action to {} to disable it ]] },
  highlights = { --[[ group -> link; see init.lua ]] },

  notify = vim.notify,             -- swap for nvim-notify / snacks
})
```

### Disabling or remapping keys

Keymap lists are replaced wholesale (not merged), so this leaves only `<CR>`
bound for expansion and removes the tab-to-toggle binding entirely:

```lua
require('call-hierarchy').setup({
  keymaps = {
    toggle_expand = { '<CR>' },
    toggle_direction = {},
  },
})
```

### Highlight groups

All groups are defined with `default = true`, so a colorscheme that already
styles them wins. Override links through `setup({ highlights = { … } })` or set
them directly:

`CallHierarchyNormal`, `CallHierarchyBorder`, `CallHierarchyCursorLine`,
`CallHierarchyTitle`, `CallHierarchyTitleIcon`, `CallHierarchyTitleSymbol`,
`CallHierarchyRootName`, `CallHierarchyName`, `CallHierarchyDetail`,
`CallHierarchyPath`, `CallHierarchyLineNr`, `CallHierarchyChevron`,
`CallHierarchyIcon`, `CallHierarchyIconFunction`, `CallHierarchyIconType`,
`CallHierarchySpinner`, `CallHierarchyHint`, `CallHierarchyCount`,
`CallHierarchyError`, `CallHierarchyCallSite`, `CallHierarchyPreviewLine`.

## Lua API

```lua
local ch = require('call-hierarchy')

ch.setup(opts)          -- optional
ch.incoming_calls()     -- interactive equivalent of vim.lsp.buf.incoming_calls()
ch.outgoing_calls()     -- interactive equivalent of vim.lsp.buf.outgoing_calls()
ch.open('outgoing')     -- 'incoming' | 'outgoing'
ch.toggle(direction)
ch.toggle_direction()   -- flip the open window
ch.close()
ch.is_open()
```

## Architecture

| File                            | Responsibility |
| ------------------------------- | -------------- |
| `lua/call-hierarchy/init.lua`   | Defaults, config merge, highlight definitions, public entrypoints |
| `lua/call-hierarchy/lsp.lua`    | Version-tolerant wrappers for `prepareCallHierarchy` / `incomingCalls` / `outgoingCalls`, response normalisation, cancellation, offset-encoding conversion |
| `lua/call-hierarchy/ui.lua`     | Floating windows, tree model, rendering, spinner timer, preview pane, keymaps, autocmds, teardown |
| `plugin/call-hierarchy.lua`     | User commands |

### Why not `vim.lsp.buf.incoming_calls()`?

Those builtins run `prepareCallHierarchy`, then the call request, and dump a
*flat* result into the quickfix list. They hand back no `CallHierarchyItem`s, so
there is nothing to expand from. A tree needs to keep each item alive and issue a
fresh request per expanded node, so `lsp.lua` talks to the client directly. The
public entrypoints are named after — and behave like — the builtins.

### Asynchrony and correctness notes

- **Nothing blocks.** The window is created *before* the first request, with a
  spinner in the title; every expansion is a fresh async request whose reply
  repaints the tree in place.
- **Stale replies are dropped.** Each window (and each direction flip or refresh)
  carries a session counter; responses from a previous session are discarded
  instead of corrupting the tree.
- **In-flight requests are cancelled** on close, direction flip, and refresh.
- **Offset encodings are honoured.** Call-site columns are converted from the
  server's UTF-16/UTF-8/UTF-32 offsets to byte offsets before any cursor
  positioning or highlighting.
- **The preview never touches your buffers.** It reads from an already-loaded
  buffer when one exists (so unsaved edits show up) and falls back to
  `readfile()` otherwise, rendering into a scratch buffer with the filetype set
  so treesitter/syntax still applies.
- **Teardown is complete.** Closing stops and closes both `uv` timers, cancels
  requests, deletes the autocmd group, and wipes both buffers and windows —
  including when you close the float with `:q` rather than `q`.

### Edge cases handled

| Situation | Behaviour |
| --------- | --------- |
| No LSP client attached | Notification, no window is opened |
| Attached servers lack `callHierarchyProvider` | Notification naming the servers that were tried |
| Cursor is not on a symbol | Error rendered inside the window (or a toast, with `close_on_error = true`) |
| No callers / callees | `󰅖 No incoming calls` child row plus a notification for the root |
| Recursive call graphs | Marked `󰑙`; expansion is refused with an explanation |
| Server stops mid-session | Warning toast, node resolves to "no children" |
| Multiple `prepareCallHierarchy` candidates | First (best cursor match) is used, as in VS Code |
| Terminal resize | Both floats are re-laid out on `VimResized` |
```
