-- Auto-loaded when the plugin is on 'runtimepath'. No auto-open: the user
-- opens the panel with :MuseToggle (or <leader>m in their own config).
if vim.g.loaded_muse_nvim then return end
vim.g.loaded_muse_nvim = true
require("muse").setup()
