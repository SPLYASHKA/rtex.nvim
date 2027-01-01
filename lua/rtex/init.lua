local M = {}
local api = vim.api
local parser = require('rtex.parser')
local renderer = require('rtex.renderer')
local preview = require('rtex.preview')
local diagnostic = require('rtex.diagnostic')
local namespace = api.nvim_create_namespace('rtex')
local diagnostic_namespace = api.nvim_create_namespace('rtex-diagnostics')
local edit_namespace = api.nvim_create_namespace('rtex-edit')
local edit_modes = { 'insert', 'cursor', 'manual' }
local defaults = {
  filetypes = { 'markdown' },
  debounce_ms = 30,
  timeout_ms = 5000,
  node = 'node',
  font_size = 24,
  raster_scale = 3,
  cell_width = 10,
  cell_height = 20,
  max_height = 0,
  block_spacing = 1,
  center_display = true,
  max_jobs = 2,
  cache_size = 128,
  edit_mode = 'insert',
  live_preview = true,
  floating_preview = true,
  preview_rows = 8,
  cursor_highlight = true,
  keep_last_valid = true,
  cursor_highlight_group = 'RtexCursor',
}
local config = vim.deepcopy(defaults)
local browsing_mode = defaults.edit_mode
local enabled = true
local state, cache, pending = nil, {}, {}
local running, revision, request = 0, 0, 0
local supported
local manual_edit
local last_valid
local refresh

local function color()
  local normal = api.nvim_get_hl(0, { name = 'Normal', link = false })
  return ('%06X'):format(normal.fg or (vim.o.background == 'dark' and 0xffffff or 0))
end

local function key(eq, foreground, available)
  return vim.fn.sha256(table.concat({ eq.text, tostring(eq.display), foreground, tostring(available) }, '\n'))
end

local function delete_image(image)
  pcall(vim.ui.img.del, image.id)
end

local function layout_changed(current)
  api.nvim_exec_autocmds('User', {
    pattern = 'InlineImageLayoutChanged',
    modeline = false,
    data = { source = 'rtex', buf = current.buf, win = current.win },
  })
end

local function publish_layout(current)
  -- Extmark IDs change on each refresh. Compare only the decorations that can move other images.
  local shape = {}
  for _, ns in ipairs({ namespace, diagnostic_namespace }) do
    for _, mark in ipairs(api.nvim_buf_get_extmarks(current.buf, ns, 0, -1, { details = true })) do
      local opts = mark[4]
      local inline = opts.virt_text_pos == 'inline' and opts.virt_text or false
      local rows = opts.virt_lines and #opts.virt_lines or 0
      if rows > 0 or inline or opts.conceal ~= nil or opts.conceal_lines ~= nil then
        shape[#shape + 1] = {
          mark[2],
          mark[3],
          opts.end_row or false,
          opts.end_col or false,
          rows,
          opts.virt_lines_above or false,
          inline,
          opts.conceal or false,
          opts.conceal_lines or false,
        }
      end
    end
  end
  if not vim.deep_equal(current.layout, shape) then
    local previous = current.layout
    current.layout = shape
    if previous or #shape > 0 then
      layout_changed(current)
    end
  end
end

local function clear()
  if not state then
    return
  end
  for _, image in pairs(state.images) do
    delete_image(image)
  end
  preview.close()
  if api.nvim_buf_is_valid(state.buf) then
    api.nvim_buf_clear_namespace(state.buf, namespace, 0, -1)
    diagnostic.plain(state.buf)
  end
  if api.nvim_win_is_valid(state.win) then
    vim.wo[state.win].conceallevel = state.conceallevel
    vim.wo[state.win].concealcursor = state.concealcursor
  end
  local previous = state
  state = nil
  if
    previous.layout
    and #previous.layout > 0
    and api.nvim_win_is_valid(previous.win)
    and api.nvim_buf_is_valid(previous.buf)
  then
    layout_changed(previous)
  end
end

local function schedule(delay)
  request = request + 1
  local ticket = request
  vim.defer_fn(function()
    if ticket == request then
      refresh()
    end
  end, delay or 0)
end

local function store(id, image, err)
  revision = revision + 1
  cache[id] = { image = image, error = err, used = revision }
  if vim.tbl_count(cache) > config.cache_size then
    local oldest, age
    for k, item in pairs(cache) do
      if not age or item.used < age then
        oldest, age = k, item.used
      end
    end
    cache[oldest] = nil
  end
end

local function start(eq, id, foreground, available, highlight)
  if pending[id] or running >= config.max_jobs then
    return
  end
  pending[id] = true
  running = running + 1
  renderer.render(eq.text, eq.display, config, foreground, available, function(image, err)
    running = running - 1
    pending[id] = nil
    store(id, image, err)
    if state then
      schedule()
    end
  end, highlight)
end

local function inside(eq, cursor)
  local row, col = cursor[1] - 1, cursor[2]
  return row >= eq.row
    and row <= eq.end_row
    and (row ~= eq.row or col >= eq.col)
    and (row ~= eq.end_row or col < eq.end_col)
end

local function formula_at(equations, cursor)
  for _, eq in ipairs(equations) do
    if inside(eq, cursor) then
      return eq
    end
  end
end

local function clear_manual()
  if manual_edit and api.nvim_buf_is_valid(manual_edit.buf) then
    api.nvim_buf_del_extmark(manual_edit.buf, edit_namespace, manual_edit.mark)
  end
  manual_edit = nil
end

-- Keep an explicit edit selection separate from display decorations so it
-- survives typing, command-line transitions and completion popup activity.
local function manual_active(win, buf, cursor)
  if not manual_edit then
    return false
  end
  if manual_edit.win ~= win or manual_edit.buf ~= buf then
    clear_manual()
    return false
  end
  local mark = api.nvim_buf_get_extmark_by_id(buf, edit_namespace, manual_edit.mark, { details = true })
  if
    #mark == 0
    or not inside({ row = mark[1], col = mark[2], end_row = mark[3].end_row, end_col = mark[3].end_col }, cursor)
  then
    clear_manual()
    return false
  end
  return true
end

local function insert_mode()
  return api.nvim_get_mode().mode:match('^[iR]') ~= nil
end

-- Convert Neovim's byte column into an offset in the trimmed formula sent
-- to the worker. In insert mode the cursor is between characters.
local function cursor_offset(eq, cursor)
  local lines = vim.split(eq.raw_text, '\n', { plain = true })
  local row = cursor[1] - eq.row
  local column = cursor[2] - (row == 1 and eq.content_col or 0)
  local line = lines[row]
  if not line or column < 0 or column > #line then
    return nil
  end
  if insert_mode() and column > 0 then
    column = column - 1
    while column > 0 do
      local byte = line:byte(column + 1)
      if byte < 128 or byte >= 192 then
        break
      end
      column = column - 1
    end
  end
  if column >= #line or line:sub(column + 1, column + 1):match('%s') then
    return nil
  end
  local offset = column - eq.leading
  for i = 1, row - 1 do
    offset = offset + #lines[i] + 1
  end
  if offset < 0 or offset >= #eq.text then
    return nil
  end

  -- A control word is a single mathematical token. Reuse its cached image
  -- while moving the cursor through the letters of the command.
  local command = eq.text:sub(1, offset + 1):match('()\\%a+$')
  if command then
    local slash = command - 1
    while slash > 0 and eq.text:sub(slash, slash) == '\\' do
      slash = slash - 1
    end
    if (command - 1 - slash) % 2 == 0 then
      offset = command - 1
    end
  end
  return offset
end

local function highlight_color()
  local hl = api.nvim_get_hl(0, { name = config.cursor_highlight_group, link = false })
  return ('%06X'):format(hl.fg or 0xf38ba8)
end

local function blank_lines(width, height)
  local lines = {}
  for i = 1, height do
    lines[i] = { { string.rep(' ', width), 'Normal' } }
  end
  return lines
end

-- Keep a minimum visual gap between consecutive display equations, counting
-- blank Markdown lines that already exist between their source ranges.
local function block_spacing(buf, eq, next_eq)
  if not eq.block or not next_eq or not next_eq.block then
    return 0
  end
  local gap = api.nvim_buf_get_lines(buf, eq.end_row + 1, next_eq.row, false)
  for _, line in ipairs(gap) do
    if line:match('%S') then
      return 0
    end
  end
  return math.max(0, config.block_spacing - #gap)
end

local function options_equal(a, b)
  return a.row == b.row and a.col == b.col and a.width == b.width and a.height == b.height
end

local function show_images(placements, win, info, diagnostic_groups)
  local next_images = {}
  local top, left = unpack(api.nvim_win_get_position(win))
  local bottom, right = top + api.nvim_win_get_height(win), left + api.nvim_win_get_width(win)
  -- With 'nowrap', Nvim's screenpos() counts concealed source characters in
  -- the column of subsequent extmarks (and can report them as off-screen).
  -- Track both the reported and actual rendered prefix per inline equation.
  local inline_columns = {}
  local function measure_inline_columns()
    inline_columns = {}
    if vim.wo[win].wrap then
      return
    end
    local row, line, previous_end, raw, rendered
    for _, placement in ipairs(placements) do
      if placement.inline then
        if row ~= placement.row then
          row = placement.row
          line = api.nvim_buf_get_lines(state.buf, row, row + 1, false)[1]
          previous_end, raw, rendered = 0, '', ''
        end
        local between = line:sub(previous_end + 1, placement.col)
        raw, rendered = raw .. between, rendered .. between
        local visible_width = vim.fn.strdisplaywidth(rendered)
        inline_columns[placement.id] = {
          width = visible_width,
          correction = vim.fn.strdisplaywidth(raw) - visible_width,
        }
        local reservation = string.rep(' ', placement.width)
        raw = raw .. reservation .. line:sub(placement.col + 1, placement.end_col)
        rendered = rendered .. reservation
        previous_end = placement.end_col
      end
    end
  end
  measure_inline_columns()
  local function position(placement)
    if placement.screen then
      return placement.screen
    end
    local pos = vim.fn.screenpos(win, placement.row + 1, placement.col + 1)
    local row = pos.row + (placement.offset or (placement.below and 1 or 0))
    local inline = inline_columns[placement.id]
    if inline then
      local col = pos.col - inline.correction
      if pos.row == 0 then
        local view = vim.fn.winsaveview()
        local byte_col = vim.fn.virtcol2col(win, placement.row + 1, view.leftcol + 1)
        local anchor = vim.fn.screenpos(win, placement.row + 1, math.max(1, byte_col))
        row = anchor.row
        col = left + info.textoff + 1 + inline.width - view.leftcol
      end
      if row > top and row <= bottom and col > left + info.textoff and col + placement.width - 1 <= right then
        return { row = row, col = col, width = placement.width, height = 1, zindex = 1 }
      end
      return nil
    end
    if pos.row == 0 and placement.tile then
      -- Virtual lines can remain visible above the first buffer line after a
      -- scroll. Recover their position from the window's top filler count.
      local view = vim.fn.winsaveview()
      if
        placement.row < view.topline - 1
        and view.topline - 1 <= placement.next_row
        and view.topfill > 0
        and view.topfill < placement.group_height
      then
        row = top + 1 - (placement.group_height - view.topfill) + placement.offset
      else
        return nil
      end
    elseif pos.row == 0 then
      return nil
    end
    local col = (placement.below or placement.tile) and (left + info.textoff + 1) or pos.col
    if placement.centered then
      local text_width = right - left - info.textoff
      col = left + info.textoff + 1 + math.floor((text_width - placement.width) / 2)
    end
    if
      row > top
      and col > left + info.textoff
      and row + placement.height - 1 <= bottom
      and col + placement.width - 1 <= right
      and (placement.tile or placement.below or pos.endcol - pos.col + 1 >= placement.width)
    then
      return { row = row, col = col, width = placement.width, height = placement.height, zindex = 1 }
    end
  end

  -- A clipped small image must not leave the original equation invisible.
  -- Tall equations keep their layout and display only the visible cell rows.
  local changed = true
  while changed do
    changed = false
    for i = #placements, 1, -1 do
      local placement = placements[i]
      if not placement.tile and not position(placement) then
        for _, mark in ipairs(placement.marks) do
          api.nvim_buf_del_extmark(state.buf, namespace, mark)
        end
        table.remove(placements, i)
        changed = true
      end
    end
    if changed then
      measure_inline_columns()
      vim.cmd.redraw()
    end
  end

  vim.list_extend(placements, diagnostic.positions(win, diagnostic_groups or {}))
  local float_bounds = preview.bounds()
  local function covered(opts)
    return float_bounds
      and opts.row < float_bounds.row + float_bounds.height
      and float_bounds.row < opts.row + opts.height
      and opts.col < float_bounds.col + float_bounds.width
      and float_bounds.col < opts.col + opts.width
  end
  for _, placement in ipairs(placements) do
    local opts = position(placement)
    if opts and (placement.floating or not covered(opts)) then
      local previous = state.images[placement.id]
      local ok, id
      if previous then
        id = previous.id
        ok = options_equal(previous.opts, opts) or pcall(vim.ui.img.set, id, opts)
      else
        ok, id = pcall(vim.ui.img.set, placement.image.data, opts)
      end
      if not ok then
        for _, image in pairs(next_images) do
          delete_image(image)
        end
        clear()
        supported = false
        return
      end
      state.images[placement.id] = nil
      next_images[placement.id] = { id = id, opts = opts }
    end
  end
  for _, image in pairs(state.images) do
    delete_image(image)
  end
  state.images = next_images
end

-- Distribute a tall raster across source rows so ordinary buffer scrolling
-- can travel through it. Each row is a separately placeable PNG tile.
local function place_tiles(buf, eq, image, id, active, spacing, placements)
  local width, height = image.width, image.height
  local function append_group(row, col, first, count, offset, next_row, gap)
    for i = 1, count do
      local tile = first + i - 1
      placements[#placements + 1] = {
        id = id .. ':' .. tile,
        image = { data = image.tiles[tile] },
        width = width,
        height = 1,
        row = row,
        col = col,
        offset = offset + i - 1,
        next_row = next_row,
        group_height = count + offset + gap,
        tile = true,
        centered = config.center_display,
      }
    end
  end
  if active then
    if not config.live_preview then
      return
    end
    local row = eq.end_row
    local line = api.nvim_buf_get_lines(buf, row, row + 1, false)[1]
    api.nvim_buf_set_extmark(buf, namespace, row, 0, {
      virt_lines = blank_lines(width, height + spacing),
      priority = 200,
    })
    append_group(row, math.max(0, #line - 1), 1, height, 1, row + 1, spacing)
    return
  end
  local source_rows = eq.end_row - eq.row + 1
  local groups = math.min(height, source_rows)
  local function anchor(index)
    return index == groups and eq.end_row + 1 or eq.row + math.floor(index * source_rows / groups)
  end
  for index = 0, groups - 1 do
    local row, next_row = anchor(index), anchor(index + 1)
    local first = math.floor(index * height / groups) + 1
    local count = math.floor((index + 1) * height / groups) - first + 1
    local gap = index == groups - 1 and spacing or 0
    local line = api.nvim_buf_get_lines(buf, row, row + 1, false)[1]
    -- An empty source row still needs a text cell for the image anchor.
    api.nvim_buf_set_extmark(buf, namespace, row, 0, {
      end_col = #line,
      conceal = '',
      priority = 200,
      virt_text = { { string.rep(' ', width), 'Normal' } },
      virt_text_pos = 'inline',
      virt_lines = blank_lines(width, count - 1 + gap),
    })
    if next_row > row + 1 then
      api.nvim_buf_set_extmark(buf, namespace, row + 1, 0, {
        end_row = next_row - 1,
        end_col = 0,
        conceal_lines = '',
        priority = 200,
      })
    end
    append_group(row, 0, first, count, 0, next_row, gap)
  end
end

refresh = function()
  local win, buf = api.nvim_get_current_win(), api.nvim_get_current_buf()
  if
    not enabled
    or not vim.tbl_contains(config.filetypes, vim.bo[buf].filetype)
    or not vim.ui.img
    or #api.nvim_list_uis() == 0
    or vim.fn.pumvisible() == 1
    or vim.fn.getcmdtype() ~= ''
    or not renderer.available(config)
  then
    clear()
    return
  end
  if state and (state.win ~= win or state.buf ~= buf) then
    clear()
  end
  if not state then
    if supported == nil then
      local ok, result = pcall(vim.ui.img._supported, { timeout = 250 })
      supported = ok and result or false
    end
    if not supported then
      return
    end
    renderer.warmup(config)
    state = {
      win = win,
      buf = buf,
      conceallevel = vim.wo[win].conceallevel,
      concealcursor = vim.wo[win].concealcursor,
      images = {},
    }
    vim.wo[win].conceallevel = 2
    vim.wo[win].concealcursor = 'nvic'
  end
  local changedtick = api.nvim_buf_get_changedtick(buf)
  local previous_equations = state.equations
  if state.tick ~= changedtick then
    state.equations = parser.parse(api.nvim_buf_get_lines(buf, 0, -1, false))
    state.tick = changedtick
  end
  local cursor = api.nvim_win_get_cursor(win)
  local info = vim.fn.getwininfo(win)[1]
  local available = math.max(1, api.nvim_win_get_width(win) - info.textoff - 1)
  local foreground = color()
  local placements = {}
  local rendered_blocks = {}
  local float_request, adaptive_preview
  -- Normal-mode movement and scrolling do not enter edit mode. An explicit
  -- selection or an insert/replace session activates the source preview.
  local hovered = formula_at(state.equations, cursor)
  local manual = manual_active(win, buf, cursor)
  local editing = manual or config.edit_mode == 'cursor' or (config.edit_mode == 'insert' and insert_mode())
  local current = editing and hovered or nil
  local current_id, highlighted_id
  if current then
    current_id = key(current, foreground, available)
    local offset = config.cursor_highlight and config.live_preview and cursor_offset(current, cursor)
    if offset then
      local accent = highlight_color()
      local previous_inline = state.inline_preview
      local full = config.floating_preview
        and previous_inline
        and previous_inline.row == current.row
        and previous_inline.col == current.col
        and previous_inline.height > config.preview_rows
      highlighted_id = current_id .. ':' .. offset .. ':' .. accent .. (full and ':full' or '')
      if not cache[highlighted_id] then
        start(current, highlighted_id, foreground, available, { offset = offset, color = accent, full = full })
      end
    end
    if not cache[current_id] then
      start(current, current_id, foreground, available)
    end
  end
  if not current or not config.keep_last_valid then
    last_valid = nil
  else
    if
      not last_valid
      or last_valid.buf ~= buf
      or last_valid.win ~= win
      or last_valid.row ~= current.row
      or last_valid.col ~= current.col
    then
      last_valid = { buf = buf, win = win, row = current.row, col = current.col }
    end
    local valid = cache[current_id]
    if valid and valid.image and not valid.error then
      last_valid.entry, last_valid.id = valid, current_id
    elseif not last_valid.entry and previous_equations then
      -- The first keystroke can arrive before the first edit-mode refresh.
      -- Recover the image that was visible immediately before that edit.
      for _, previous in ipairs(previous_equations) do
        if previous.row == current.row and previous.col == current.col then
          local previous_id = key(previous, foreground, available)
          local previous_entry = cache[previous_id]
          if previous_entry and previous_entry.image and not previous_entry.error then
            last_valid.entry, last_valid.id = previous_entry, previous_id
          end
          break
        end
      end
    end
  end
  if not highlighted_id or (state.preview and state.preview.base ~= current_id) then
    state.preview = nil
  end
  local view = vim.fn.winsaveview()
  api.nvim_buf_clear_namespace(buf, namespace, 0, -1)
  for index, eq in ipairs(state.equations) do
    local id = key(eq, foreground, available)
    local entry = cache[id]
    local tall = entry and entry.image and entry.image.full.tiles and eq.block
    if tall or (eq.end_row >= info.topline - 1 and eq.row <= info.botline - 1) then
      if not entry then
        start(eq, id, foreground, available)
      end
      local active = eq == current
      local render_id = id
      local error_message = entry and entry.error
      local stale = false
      if active and highlighted_id then
        local variant = cache[highlighted_id]
        if variant and variant.image then
          entry, render_id = variant, highlighted_id
          error_message = variant.error or error_message
          state.preview = { base = id, id = render_id, entry = entry }
        elseif not variant and state.preview then
          entry, render_id = state.preview.entry, state.preview.id
        elseif variant and variant.error and not (entry and entry.image) then
          error_message = error_message or variant.error
        end
      end
      if active and config.live_preview and last_valid and last_valid.entry and not (entry and entry.image) then
        entry, render_id = last_valid.entry, last_valid.id
        stale = true
      end
      -- Recovered commands are colored in the rendered equation. For a
      -- structural error keep the source visible and identify stale preview.
      if error_message and (active or not (entry and entry.image)) then
        local message = vim.fn.strcharpart(tostring(error_message):gsub('[\r\n]+', ' '), 0, 100)
        local label = stale and '  LaTeX (last valid): ' or '  LaTeX: '
        api.nvim_buf_set_extmark(buf, namespace, active and (cursor[1] - 1) or eq.row, 0, {
          virt_text = { { label .. message, 'DiagnosticError' } },
          virt_text_pos = 'eol',
          priority = 200,
        })
      end
      if entry and entry.image then
        revision = revision + 1
        entry.used = revision
        local image = (eq.block or active) and entry.image.full or entry.image.inline
        local width, height = image.width, image.height
        if eq.block and not active then
          local source_rows = eq.end_row - eq.row + 1
          local groups = image.tiles and math.min(height, source_rows) or 1
          rendered_blocks[eq] = eq.row + math.floor((groups - 1) * source_rows / groups)
        end
        local spacing = block_spacing(buf, eq, state.equations[index + 1])
        local request_id = render_id .. ':' .. eq.row .. ':' .. eq.col .. ':' .. tostring(active)
        local adaptive = active and config.live_preview and config.floating_preview
        if adaptive then
          -- Decide after drawing the source layout. The number of rendered
          -- rows determines whether the preview fits, independent of the
          -- floating window's crop height.
          local full_image, full_id = image, request_id
          if not image.complete then
            local base = cache[id]
            local base_image = base and base.image and base.image.full
            if base_image and base_image.complete and base_image.width == width and base_image.height == height then
              full_image, full_id = base_image, id .. ':' .. eq.row .. ':' .. eq.col .. ':true'
            else
              full_image = nil
            end
          end
          adaptive_preview = {
            eq = eq,
            spacing = spacing,
            full_image = full_image,
            full_id = full_id,
            request = {
              id = request_id,
              image = image,
              error = error_message,
              stale = stale,
              focus = math.floor((cursor[1] - 1 - eq.row) / math.max(1, eq.end_row - eq.row) * (height - 1)),
            },
          }
        elseif image.tiles then
          place_tiles(buf, eq, image, request_id, active, spacing, placements)
        else
          local mark_row, mark_col = eq.row, eq.col
          local below = active
          local marks = {}
          if active then
            if config.live_preview then
              mark_row = eq.end_row
              local line = api.nvim_buf_get_lines(buf, mark_row, mark_row + 1, false)[1]
              mark_col = math.max(0, #line - 1)
              marks[#marks + 1] = api.nvim_buf_set_extmark(buf, namespace, mark_row, 0, {
                virt_lines = blank_lines(width, height + spacing),
                priority = 200,
              })
            end
          else
            local first_line = api.nvim_buf_get_lines(buf, eq.row, eq.row + 1, false)[1]
            local end_col = eq.end_row == eq.row and eq.end_col or #first_line
            if eq.block and config.center_display then
              mark_col = 0
              end_col = #first_line
            end
            marks[#marks + 1] = api.nvim_buf_set_extmark(buf, namespace, eq.row, mark_col, {
              end_col = end_col,
              conceal = '',
              priority = 200,
              virt_text = { { string.rep(' ', width), 'Normal' } },
              virt_text_pos = 'inline',
              virt_lines = blank_lines(width, height - 1 + spacing),
            })
            if eq.end_row > eq.row then
              marks[#marks + 1] = api.nvim_buf_set_extmark(buf, namespace, eq.row + 1, 0, {
                end_row = eq.end_row,
                end_col = eq.end_col,
                conceal_lines = '',
                priority = 200,
              })
            end
          end
          if not active or config.live_preview then
            placements[#placements + 1] = {
              id = request_id,
              image = image,
              width = width,
              height = height,
              row = mark_row,
              col = mark_col,
              below = below,
              inline = not eq.block and not active,
              end_col = eq.end_col,
              centered = config.center_display and (eq.block or active),
              marks = marks,
            }
          end
        end
      end
    end
  end
  local diagnostic_groups = diagnostic.layout(
    buf,
    win,
    state.equations,
    current,
    rendered_blocks,
    function(eq, fg, max_width, visible)
      local id = key(eq, fg, max_width)
      local entry = cache[id]
      if not entry and visible then
        start(eq, id, fg, max_width)
      end
      if entry and entry.image then
        revision = revision + 1
        entry.used = revision
        return entry.image, id
      end
    end,
    foreground
  )
  vim.fn.winrestview(view)
  vim.cmd.redraw()
  state.inline_preview = nil
  if adaptive_preview then
    local eq = adaptive_preview.eq
    local image = adaptive_preview.full_image
    local last_line = api.nvim_buf_get_lines(buf, eq.end_row, eq.end_row + 1, false)[1]
    local mark_col = math.max(0, #last_line - 1)
    local pos = vim.fn.screenpos(win, eq.end_row + 1, mark_col + 1)
    local top = api.nvim_win_get_position(win)[1]
    if image and pos.row > 0 and pos.row + image.height <= top + api.nvim_win_get_height(win) then
      state.inline_preview = { row = eq.row, col = eq.col, height = image.height }
      if image.tiles then
        place_tiles(buf, eq, image, adaptive_preview.full_id, true, adaptive_preview.spacing, placements)
      else
        local mark = api.nvim_buf_set_extmark(buf, namespace, eq.end_row, 0, {
          virt_lines = blank_lines(image.width, image.height + adaptive_preview.spacing),
          priority = 200,
        })
        placements[#placements + 1] = {
          id = adaptive_preview.full_id,
          image = image,
          width = image.width,
          height = image.height,
          row = eq.end_row,
          col = mark_col,
          below = true,
          centered = config.center_display,
          marks = { mark },
        }
      end
      vim.fn.winrestview(view)
      vim.cmd.redraw()
      -- If the current highlight was cropped for a float, request the complete
      -- highlight now; meanwhile the uncropped base image remains visible.
      if not adaptive_preview.request.image.complete and highlighted_id and not highlighted_id:match(':full$') then
        schedule()
      end
    else
      float_request = adaptive_preview.request
    end
  end
  if float_request then
    vim.list_extend(placements, preview.place(win, cursor, float_request, config.preview_rows))
  else
    preview.close()
  end
  vim.cmd.redraw()
  show_images(placements, win, info, diagnostic_groups)
  if state then
    publish_layout(state)
  end
end

function M.enable()
  enabled = true
  schedule()
end

function M.disable()
  last_valid = nil
  clear_manual()
  enabled = false
  request = request + 1
  clear()
end

function M.toggle()
  if enabled then
    M.disable()
  else
    M.enable()
  end
end

function M.edit()
  local win, buf = api.nvim_get_current_win(), api.nvim_get_current_buf()
  if not enabled or not vim.tbl_contains(config.filetypes, vim.bo[buf].filetype) then
    return
  end
  local cursor = api.nvim_win_get_cursor(win)
  if manual_active(win, buf, cursor) then
    clear_manual()
  else
    local eq = formula_at(parser.parse(api.nvim_buf_get_lines(buf, 0, -1, false)), cursor)
    if not eq then
      return
    end
    local mark = api.nvim_buf_set_extmark(buf, edit_namespace, eq.row, eq.col, {
      end_row = eq.end_row,
      end_col = eq.end_col,
      right_gravity = false,
      end_right_gravity = true,
    })
    manual_edit = { win = win, buf = buf, mark = mark }
  end
  schedule()
end

function M.set_edit_mode(mode)
  assert(vim.tbl_contains(edit_modes, mode), 'rtex: invalid edit_mode')
  if mode ~= 'cursor' then
    browsing_mode = mode
  end
  if config.edit_mode ~= mode then
    clear_manual()
    config.edit_mode = mode
    schedule()
  end
  return config.edit_mode
end

function M.toggle_edit_mode()
  return M.set_edit_mode(config.edit_mode == 'cursor' and browsing_mode or 'cursor')
end

function M.toggle_preview()
  config.live_preview = not config.live_preview
  schedule()
end

function M.refresh()
  cache = {}
  supported = nil
  schedule()
end

function M.setup(opts)
  last_valid = nil
  clear_manual()
  clear()
  renderer.stop()
  cache = {}
  config = vim.tbl_deep_extend('force', vim.deepcopy(defaults), opts or {})
  assert(vim.tbl_contains(edit_modes, config.edit_mode), 'rtex: invalid edit_mode')
  browsing_mode = config.edit_mode ~= 'cursor' and config.edit_mode or defaults.edit_mode
  enabled = true
  supported = nil
  api.nvim_set_hl(0, 'RtexCursor', { default = true, link = 'DiagnosticError' })
  diagnostic.setup(schedule)
  local group = api.nvim_create_augroup('Rtex', { clear = true })
  api.nvim_create_autocmd({
    'BufEnter',
    'WinEnter',
    'FileType',
    'CursorMoved',
    'CursorMovedI',
    'WinScrolled',
    'WinResized',
    'VimResized',
    'ColorScheme',
    'InsertEnter',
    'InsertLeave',
    'ModeChanged',
    'CompleteChanged',
    'CompleteDone',
    'CmdlineLeave',
  }, {
    group = group,
    callback = function()
      local changed = state
        and state.buf == api.nvim_get_current_buf()
        and state.tick ~= api.nvim_buf_get_changedtick(state.buf)
      schedule(changed and config.debounce_ms or 0)
    end,
  })
  api.nvim_create_autocmd('User', {
    group = group,
    pattern = 'InlineImageLayoutChanged',
    callback = function(event)
      local data = event.data
      if state and data and data.source ~= 'rtex' and data.win == state.win and data.buf == state.buf then
        schedule()
      end
    end,
  })
  api.nvim_create_autocmd({ 'TextChanged', 'TextChangedI', 'TextChangedP' }, {
    group = group,
    callback = function()
      schedule(config.debounce_ms)
    end,
  })
  api.nvim_create_autocmd({ 'WinLeave', 'BufLeave', 'CmdlineEnter' }, {
    group = group,
    callback = function(event)
      if event.event ~= 'CmdlineEnter' then
        clear_manual()
        last_valid = nil
      end
      request = request + 1
      clear()
    end,
  })
  api.nvim_create_autocmd('VimLeavePre', {
    group = group,
    callback = function()
      M.disable()
      renderer.stop()
    end,
  })
  for name, fn in pairs({
    RtexEnable = M.enable,
    RtexDisable = M.disable,
    RtexToggle = M.toggle,
    RtexRefresh = M.refresh,
    RtexEdit = M.edit,
    RtexTogglePreview = M.toggle_preview,
    RtexToggleEditMode = function()
      M.toggle_edit_mode()
    end,
  }) do
    api.nvim_create_user_command(name, fn, { force = true })
  end
  api.nvim_create_user_command('RtexEditMode', function(command)
    if command.args == '' then
      vim.api.nvim_echo({ { 'rtex: ' .. config.edit_mode, 'Normal' } }, false, {})
    else
      M.set_edit_mode(command.args)
    end
  end, {
    nargs = '?',
    force = true,
    complete = function(lead)
      return vim.tbl_filter(function(mode)
        return vim.startswith(mode, lead)
      end, edit_modes)
    end,
  })
  schedule()
end

return M
