local M = {}
local api = vim.api
local parser = require('rtex.parser')
local namespace = api.nvim_create_namespace('rtex-diagnostics')
local location_namespace = api.nvim_create_namespace('rtex-diagnostic-locations')
local handler_name = 'rtex/virtual_lines'
local records = {}
local request_refresh

local severity_names = { 'Error', 'Warn', 'Info', 'Hint' }
local function severity_group(diagnostic)
  return 'DiagnosticVirtualLines' .. (severity_names[diagnostic.severity or 1] or 'Error')
end

local function foreground(group, fallback)
  local hl = api.nvim_get_hl(0, { name = group, link = false })
  return hl.fg and ('%06X'):format(hl.fg) or fallback
end

local function all_diagnostics(buf)
  local result = {}
  for _, diagnostics in pairs(records[buf] or {}) do
    for _, item in ipairs(diagnostics) do
      local pos = api.nvim_buf_get_extmark_by_id(buf, location_namespace, item.mark, {})
      if #pos > 0 then
        local diagnostic = item.diagnostic
        diagnostic.lnum, diagnostic.col = pos[1], pos[2]
        result[#result + 1] = diagnostic
      end
    end
  end
  table.sort(result, function(a, b)
    if a.lnum ~= b.lnum then
      return a.lnum < b.lnum
    end
    if a.col ~= b.col then
      return a.col < b.col
    end
    if a.severity ~= b.severity then
      return (a.severity or 1) < (b.severity or 1)
    end
    return a.message < b.message
  end)
  return result
end

-- The handler owns its virtual lines. Text and math reservations are laid out
-- together so wrapping cannot shift a subsequently placed image.
local function message_layout(diagnostic, width, get_image, fallback, visible)
  local hl = severity_group(diagnostic)
  local prefix = '  │ '
  local indent = vim.fn.strdisplaywidth(prefix)
  if width <= indent then
    prefix, indent = '', 0
  end
  local capacity = math.max(1, width - indent)
  local lines, images = {}, {}
  local chunks, used
  local function new_line()
    chunks = { { prefix, hl } }
    lines[#lines + 1] = chunks
    used = 0
  end
  local function append(chunk, cells)
    if used + cells > capacity and used > 0 then
      new_line()
    end
    chunks[#chunks + 1] = { chunk, hl }
    used = used + cells
  end
  local function text(value)
    for token in value:gmatch('%s*%S+%s*') do
      local cells = vim.fn.strdisplaywidth(token, indent + used)
      if cells <= capacity then
        if used > 0 and used + cells > capacity then
          new_line()
          token = token:gsub('^%s+', '')
          cells = vim.fn.strdisplaywidth(token, indent)
        end
        append(token, cells)
      else
        for _, char in ipairs(vim.fn.split(token, '\\zs')) do
          append(char, vim.fn.strdisplaywidth(char, indent + used))
        end
      end
    end
    if value:match('^%s+$') then
      append(value, vim.fn.strdisplaywidth(value, indent + used))
    end
  end
  local function inline(image, id)
    if used + image.width > capacity and used > 0 then
      new_line()
    end
    images[#images + 1] = { id = id, row = #lines - 1, col = indent + used, image = image }
    append(string.rep(' ', image.width), image.width)
  end
  local function block(image, id)
    if used > 0 then
      new_line()
    end
    local padding = math.max(0, math.floor((capacity - image.width) / 2))
    for i = 1, image.height do
      if i > 1 then
        new_line()
      end
      if image.tiles then
        images[#images + 1] = {
          id = id .. ':' .. i,
          row = #lines - 1,
          col = indent + padding,
          image = { data = image.tiles[i], width = image.width, height = 1 },
        }
      elseif i == 1 then
        images[#images + 1] = { id = id, row = #lines - 1, col = indent + padding, image = image }
      end
      append(string.rep(' ', padding + image.width), padding + image.width)
    end
  end
  local source = vim.split(diagnostic.message, '\n', { plain = true })
  local equations = parser.parse(source)
  local color = foreground(hl, fallback)
  local row, col = 0, 0
  new_line()
  for _, eq in ipairs(equations) do
    while row < eq.row do
      text(source[row + 1]:sub(col + 1))
      new_line()
      row, col = row + 1, 0
    end
    text(source[row + 1]:sub(col + 1, eq.col))
    local rendered, id = get_image(eq, color, capacity, visible)
    local image = rendered and (eq.block and rendered.full or rendered.inline)
    if image and image.width <= capacity then
      if eq.block then
        block(image, id)
      else
        inline(image, id)
      end
    else
      for r = eq.row, eq.end_row do
        if r > eq.row then
          new_line()
        end
        local from = r == eq.row and eq.col + 1 or 1
        local to = r == eq.end_row and eq.end_col or #source[r + 1]
        text(source[r + 1]:sub(from, to))
      end
    end
    row, col = eq.end_row, eq.end_col
  end
  while row < #source do
    text(source[row + 1]:sub(col + 1))
    row, col = row + 1, 0
    if row < #source then
      new_line()
    end
  end
  return lines, images
end

local function target_row(buf, diagnostic, equations, current, rendered_blocks)
  local last = api.nvim_buf_line_count(buf) - 1
  local row = math.max(0, math.min(last, diagnostic.lnum))
  for _, eq in ipairs(equations) do
    if eq.block and eq ~= current and row >= eq.row and row <= eq.end_row then
      if eq.end_row < last then
        return eq.end_row + 1, true
      end
      return rendered_blocks[eq] or eq.end_row, false
    end
  end
  return math.min(row + 1, last), row < last
end

function M.layout(buf, win, equations, current, rendered_blocks, get_image, fallback)
  if not api.nvim_buf_is_valid(buf) or not records[buf] then
    return {}
  end
  api.nvim_buf_clear_namespace(buf, namespace, 0, -1)
  local info = vim.fn.getwininfo(win)[1]
  local width = math.max(1, api.nvim_win_get_width(win) - info.textoff - 1)
  local groups, order = {}, {}
  for _, diagnostic in ipairs(all_diagnostics(buf)) do
    local row, above = target_row(buf, diagnostic, equations, current, rendered_blocks)
    local id = row .. ':' .. tostring(above)
    if not groups[id] then
      groups[id] = { row = row, above = above, id = id, lines = {}, images = {} }
      order[#order + 1] = groups[id]
    end
    local group = groups[id]
    local visible = row >= info.topline - 2 and row <= info.botline
    local lines, images = message_layout(diagnostic, width, get_image, fallback, visible)
    for _, image in ipairs(images) do
      image.row = image.row + #group.lines
      group.images[#group.images + 1] = image
    end
    vim.list_extend(group.lines, lines)
  end
  for _, group in ipairs(order) do
    api.nvim_buf_set_extmark(buf, namespace, group.row, 0, {
      virt_lines = group.lines,
      virt_lines_above = group.above,
      virt_lines_overflow = 'trunc',
      priority = 1000,
    })
  end
  return order
end

function M.positions(win, groups)
  local placements = {}
  local top, left = unpack(api.nvim_win_get_position(win))
  local bottom = top + api.nvim_win_get_height(win)
  local info = vim.fn.getwininfo(win)[1]
  local view = vim.fn.winsaveview()
  for _, group in ipairs(groups) do
    local pos = vim.fn.screenpos(win, group.row + 1, 1)
    local anchor = pos.row
    if anchor == 0 and group.row == view.topline - 1 then
      anchor = top + 1 + view.topfill
    elseif anchor == 0 and group.row > view.topline - 1 then
      -- The anchor can be below the viewport while its virtual lines are
      -- already visible. Text height includes the virtual lines above it.
      local height = api.nvim_win_text_height(win, {
        start_row = view.topline - 1,
        start_vcol = view.skipcol,
        end_row = group.row,
        end_vcol = 0,
      }).all
      anchor = top + 1 + view.topfill + height
    end
    if anchor > 0 then
      local first = anchor - #group.lines
      if not group.above then
        local height = api.nvim_win_text_height(win, { start_row = group.row, start_vcol = 0 }).all
        first = anchor + height - #group.lines
      end
      for _, item in ipairs(group.images) do
        local row, image = first + item.row, item.image
        if row > top and row + image.height - 1 <= bottom then
          placements[#placements + 1] = {
            id = 'diagnostic:' .. group.id .. ':' .. item.row .. ':' .. item.col .. ':' .. item.id,
            image = image,
            screen = {
              row = row,
              col = left + info.textoff + 1 + item.col,
              width = image.width,
              height = image.height,
              zindex = 1,
            },
          }
        end
      end
    end
  end
  return placements
end

function M.plain(buf)
  if not api.nvim_buf_is_valid(buf) then
    return
  end
  api.nvim_buf_clear_namespace(buf, namespace, 0, -1)
  local groups = {}
  local last = api.nvim_buf_line_count(buf) - 1
  for _, diagnostic in ipairs(all_diagnostics(buf)) do
    local row = math.max(0, math.min(last, diagnostic.lnum))
    local hl = severity_group(diagnostic)
    groups[row] = groups[row] or {}
    for _, line in ipairs(vim.split(diagnostic.message, '\n', { plain = true })) do
      groups[row][#groups[row] + 1] = { { '  │ ' .. line, hl } }
    end
  end
  for row, lines in pairs(groups) do
    api.nvim_buf_set_extmark(buf, namespace, row, 0, { virt_lines = lines, priority = 1000 })
  end
end

local function remove_records(buf, ns)
  if not records[buf] then
    return
  end
  for _, item in ipairs(records[buf][ns] or {}) do
    if api.nvim_buf_is_valid(buf) then
      api.nvim_buf_del_extmark(buf, location_namespace, item.mark)
    end
  end
  records[buf][ns] = nil
end

function M.setup(refresh)
  request_refresh = refresh
  if vim.diagnostic.handlers[handler_name] then
    return
  end
  vim.diagnostic.handlers[handler_name] = {
    show = function(ns, buf, diagnostics)
      buf = buf == 0 and api.nvim_get_current_buf() or buf
      if not api.nvim_buf_is_loaded(buf) then
        return
      end
      remove_records(buf, ns)
      records[buf] = records[buf] or {}
      records[buf][ns] = {}
      local last = api.nvim_buf_line_count(buf) - 1
      for _, diagnostic in ipairs(diagnostics) do
        local row = math.max(0, math.min(last, diagnostic.lnum))
        local line = api.nvim_buf_get_lines(buf, row, row + 1, false)[1]
        local col = math.max(0, math.min(#line, diagnostic.col or 0))
        local mark = api.nvim_buf_set_extmark(buf, location_namespace, row, col, { right_gravity = true })
        records[buf][ns][#records[buf][ns] + 1] = { diagnostic = vim.deepcopy(diagnostic), mark = mark }
      end
      M.plain(buf)
      request_refresh()
    end,
    hide = function(ns, buf)
      buf = buf == 0 and api.nvim_get_current_buf() or buf
      remove_records(buf, ns)
      M.plain(buf)
      request_refresh()
    end,
  }
  -- Opt in per diagnostic namespace; leave other LSP diagnostics alone.
  vim.diagnostic.config({ [handler_name] = false })
  api.nvim_create_autocmd('BufWipeout', {
    group = api.nvim_create_augroup('RtexDiagnostics', { clear = true }),
    callback = function(event)
      records[event.buf] = nil
    end,
  })
end

return M
