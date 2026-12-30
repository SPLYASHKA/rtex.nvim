if vim.g.loaded_rtex then
  return
end
vim.g.loaded_rtex = true
require('rtex').setup()
