# rtex.nvim

> **Vibe-coded project.**

Realtime rendering of LaTeX formulas inside Markdown buffers in Neovim.

- `$...$` and `\(...\)` render inline.
- `$$...$$` and `\[...\]` render as display equations, including multiline blocks.
- Normal-mode browsing keeps equations rendered. Entering Insert mode or using `:RtexEdit` reveals the source and highlights the current expression in a live image. The complete rendered image previews below the source whenever it fits in the window; otherwise, a floating preview near the cursor shows the focused portion.
- A persistent MathJax worker renders equations to SVG and rasterizes them with resvg. Images use a supersampled, cell-aligned transparent canvas to preserve glyph proportions.
- Markdown fenced code, inline code and YAML frontmatter are ignored.

## Requirements

- Neovim with the experimental `vim.ui.img` API (0.13 in development).
- A terminal supporting the Kitty graphics protocol.
- Node.js and npm.

## Installation

With lazy.nvim:

```lua
{
  'SPLYASHKA/rtex.nvim',
  ft = 'markdown',
  build = 'cd worker && npm ci --no-audit --no-fund',
  opts = {},
}
```

For an existing local checkout, install the worker dependencies once:

```sh
cd worker && npm ci --no-audit --no-fund
```

Disable other math conceal or image rendering for Markdown to avoid overlapping decorations.

## Configuration

```lua
require('rtex').setup({
  filetypes = { 'markdown' },
  debounce_ms = 30,
  font_size = 24,   -- logical font size, relative to cell_height
  raster_scale = 3, -- supersampling multiplier for sharp images
  cell_width = 10,  -- logical terminal cell width
  cell_height = 20, -- logical terminal cell height
  max_height = 0,   -- unlimited display height; positive values impose a cap
  block_spacing = 1, -- minimum blank rows between consecutive display equations
  center_display = true, -- center display equations and live preview
  edit_mode = 'insert', -- 'insert', 'cursor' or 'manual'
  live_preview = true,
  floating_preview = true, -- use a floating preview when the complete image does not fit below
  preview_rows = 8,       -- maximum height of the floating preview
  cursor_highlight = true,
  keep_last_valid = true, -- retain the last valid preview during structural errors
  cursor_highlight_group = 'RtexCursor', -- linked to DiagnosticError by default
})
```

Adjust `cell_width` and `cell_height` to match the aspect ratio of your terminal font. `font_size` determines the visual size of the formula. `raster_scale` changes PNG resolution without changing the displayed size. Inline images fit into one terminal row. Display equations and the editing preview retain their font size regardless of height by default. Tall images are split into terminal-cell rows so only the visible portion is displayed while scrolling. Equations wider than the text area are scaled to fit. Images are displayed in the active window. Unknown LaTeX commands are rendered as error-colored text while the rest of the equation remains visible. Structural errors keep the last valid image during editing, with an explicit error indicator. If there is no valid image yet, the source and error remain visible. Set `keep_last_valid = false` to disable the stale-image fallback. The cursor highlight follows TeX tokens, including commands, nested arguments, subscripts, superscripts and matrix entries. Set `cursor_highlight = false` to disable it, or customize `RtexCursor` with `vim.api.nvim_set_hl`.

### Editing modes

- `insert` (default): Normal mode stays rendered. Insert and Replace modes expand the formula at the cursor. Escape restores its rendered appearance.
- `cursor`: automatically expands the equation whenever the cursor is inside it, including in Normal mode.
- `manual`: expands only when explicitly selected with `:RtexEdit`.

`:RtexEdit` toggles an explicit edit selection for the formula under the cursor in `insert` and `manual` modes. This selection stays active until toggled again or until the cursor leaves that formula. Assign your own Normal-mode mapping, for example:

```lua
vim.keymap.set('n', '<leader>me', '<cmd>RtexEdit<CR>', { desc = 'Edit LaTeX formula' })
```

Use `:RtexToggleEditMode` to switch between cursor-driven editing and the last
browsing mode (`insert` or `manual`) without leaving the current buffer.
`:RtexEditMode insert`, `:RtexEditMode cursor`, and `:RtexEditMode manual` select
an exact mode. A Normal-mode mapping can toggle it at any time:

```lua
vim.keymap.set('n', '<leader>mt', '<cmd>RtexToggleEditMode<CR>', { desc = 'Toggle LaTeX edit mode' })
```

Use `:RtexTogglePreview` to temporarily hide or restore the live preview while keeping the formula editable. For example, map it in Normal and Insert mode:

```lua
vim.keymap.set({ 'n', 'i' }, '<M-p>', '<cmd>RtexTogglePreview<CR>', { desc = 'Toggle LaTeX preview' })
```

Commands `:RtexEnable`, `:RtexDisable`, `:RtexToggle`, and `:RtexRefresh` control the renderer.

## LaTeX in diagnostics

`rtex` registers an opt-in `vim.diagnostic` handler for plugins that want to
include rendered equations in diagnostic messages. Load `rtex` first, then
configure the handler for the plugin's diagnostic namespace:

```lua
local ns = vim.api.nvim_create_namespace('math-review')

vim.diagnostic.config({
  ['rtex/virtual_lines'] = true,
  virtual_lines = false,
  virtual_text = false,
}, ns)

vim.diagnostic.set(ns, 0, {
  {
    lnum = 12,
    col = 0,
    severity = vim.diagnostic.severity.WARN,
    message = [[The derivative should be $2x$, since $(x^2)' = 2x$.
$$
\frac{d}{dx}x^2 = 2x
$$]],
  },
})
```

The handler displays inline and block equations in virtual lines, using the
same worker and cache as the Markdown renderer. Diagnostics inside a collapsed
formula are placed after that formula. Standard diagnostic signs, severity,
filtering, and navigation remain available. When rendering is unavailable or
disabled, messages remain readable as plain virtual lines. Clearing a
diagnostic namespace also clears its rendered images.
