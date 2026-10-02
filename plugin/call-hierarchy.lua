-- User commands for call-hierarchy.nvim.
--
-- Declared here (rather than inside `setup()`) so the commands exist even when
-- the user never calls `setup()`; every entrypoint applies defaults lazily.

if vim.g.loaded_call_hierarchy then
  return
end
vim.g.loaded_call_hierarchy = true

local function directions(arg_lead)
  return vim.tbl_filter(function(value)
    return value:find(arg_lead, 1, true) == 1
  end, { 'incoming', 'outgoing' })
end

vim.api.nvim_create_user_command('CallHierarchy', function(opts)
  require('call-hierarchy').open(opts.args ~= '' and opts.args or nil)
end, {
  nargs = '?',
  complete = function(arg_lead)
    return directions(arg_lead)
  end,
  desc = 'Call hierarchy for the symbol under the cursor',
})

vim.api.nvim_create_user_command('CallHierarchyIncoming', function()
  require('call-hierarchy').incoming_calls()
end, { desc = 'Incoming calls for the symbol under the cursor' })

vim.api.nvim_create_user_command('CallHierarchyOutgoing', function()
  require('call-hierarchy').outgoing_calls()
end, { desc = 'Outgoing calls for the symbol under the cursor' })

vim.api.nvim_create_user_command('CallHierarchyToggle', function(opts)
  require('call-hierarchy').toggle(opts.args ~= '' and opts.args or nil)
end, {
  nargs = '?',
  complete = function(arg_lead)
    return directions(arg_lead)
  end,
  desc = 'Toggle the call hierarchy window',
})

vim.api.nvim_create_user_command('CallHierarchyClose', function()
  require('call-hierarchy').close()
end, { desc = 'Close the call hierarchy window' })
