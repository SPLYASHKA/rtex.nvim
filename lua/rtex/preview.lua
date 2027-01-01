local M = {}
local api = vim.api
local floating

function M.close()
  if not floating then
    return
  end
  local previous = floating
  floating = nil
  if api.nvim_win_is_valid(previous.win) then
    api.nvim_win_close(previous.win, true)
  end
  if api.nvim_buf_is_valid(previous.buf) then
    api.nvim_buf_delete(previous.buf, { force = true })
  end
end

local function clamp(value, lower, upper)
  return math.max(lower, math.min(upper, value))
end

-- Use only the space above or below the entire source line. A preview
-- beside the cursor can still cover the rest of the expression being edited.
local function geometry(win, cursor, image, rows)
  local top, left = unpack(api.nvim_win_get_position(win))
  local width, height = api.nvim_win_get_width(win), api.nvim_win_get_height(win)
  local bottom, right = top + height, left + width
  local textoff = vim.fn.getwininfo(win)[1].textoff
  local pos = vim.fn.screenpos(win, cursor[1], cursor[2] + 1)
  if pos.row == 0 then
    return
  end
  local first, last = pos.row, pos.row
  if vim.wo[win].wrap then
    local line = api.nvim_buf_get_lines(api.nvim_win_get_buf(win), cursor[1] - 1, cursor[1], false)[1]
    local start_pos = vim.fn.screenpos(win, cursor[1], 1)
    local end_pos = vim.fn.screenpos(win, cursor[1], math.max(1, #line))
    first = start_pos.row > 0 and math.min(first, start_pos.row) or top + 1
    last = end_pos.row > 0 and math.max(last, end_pos.row) or bottom
  end
  local above, below = first - top - 1, bottom - last
  local space = math.max(above, below)
  local max_rows = math.max(1, math.min(rows, image.height))
  local border = image.width + 2 <= width and space >= 3 and 1 or 0
  -- Drop the frame if it would otherwise prevent a small, untiled image
  -- from fitting. Larger images can display a shorter window of rows.
  if not image.tiles and space - 2 * border < image.height then
    border = 0
  end
  local count = math.min(max_rows, space - 2 * border)
  local total_width = image.width + 2 * border
  if count < 1 or total_width > width then
    return
  end
  if not image.tiles and count < image.height then
    return
  end
  local col = clamp(left + textoff + math.floor((width - textoff - total_width) / 2), left, right - total_width)
  local row = below >= above and last or first - 1 - count - 2 * border
  return { row = row, col = col, width = image.width, height = count, border = border }
end

local function open(rect, title)
  local config = {
    relative = 'editor',
    row = rect.row,
    col = rect.col,
    width = rect.width,
    height = rect.height,
    focusable = false,
    style = 'minimal',
    zindex = 80,
    border = rect.border == 1 and 'rounded' or 'none',
  }
  if rect.border == 1 and rect.width >= 12 then
    config.title = title or ''
    config.title_pos = 'right'
  end
  if floating and not api.nvim_win_is_valid(floating.win) then
    M.close()
  end
  if not floating then
    local buf = api.nvim_create_buf(false, true)
    vim.bo[buf].bufhidden = 'wipe'
    local ok, win = pcall(api.nvim_open_win, buf, false, vim.tbl_extend('force', config, { noautocmd = true }))
    if not ok then
      api.nvim_buf_delete(buf, { force = true })
      return false
    end
    floating = { buf = buf, win = win }
    vim.wo[win].winblend = 0
    vim.wo[win].wrap = false
    vim.wo[win].winhighlight = 'Normal:NormalFloat,FloatBorder:FloatBorder'
  elseif not vim.deep_equal(config, floating.config) then
    if not pcall(api.nvim_win_set_config, floating.win, config) then
      M.close()
      return false
    end
  end
  if not floating.config or config.height ~= floating.config.height then
    local lines = {}
    for i = 1, config.height do
      lines[i] = ''
    end
    api.nvim_buf_set_lines(floating.buf, 0, -1, false, lines)
  end
  floating.config = config
  return true
end

function M.bounds()
  if not floating or not api.nvim_win_is_valid(floating.win) then
    return nil
  end
  local config = floating.config
  local border = config.border == 'none' and 0 or 1
  return {
    row = config.row + 1,
    col = config.col + 1,
    width = config.width + 2 * border,
    height = config.height + 2 * border,
  }
end

function M.place(win, cursor, request, rows)
  local image = request.image
  local rect = geometry(win, cursor, image, rows)
  if not rect then
    M.close()
    return {}
  end
  local focus = image.focus or request.focus or math.floor(image.height / 2)
  local start = clamp(focus - math.floor(rect.height / 2), 0, image.height - rect.height)
  local title = image.height > rect.height and (' %d–%d / %d '):format(start + 1, start + rect.height, image.height)
    or nil
  if request.error then
    local status = request.stale and ' Last valid ' or ' LaTeX error '
    title = title and #status + #title + 1 <= rect.width and status .. title or status
  end
  if not open(rect, title) then
    return {}
  end
  local row, col = rect.row + rect.border + 1, rect.col + rect.border + 1
  if not image.tiles then
    return {
      {
        id = request.id .. ':float',
        floating = true,
        image = image,
        screen = { row = row, col = col, width = image.width, height = image.height, zindex = 2 },
      },
    }
  end
  local placements = {}
  for i = 1, rect.height do
    local tile = start + i
    placements[i] = {
      id = request.id .. ':float:' .. tile,
      floating = true,
      image = { data = image.tiles[tile] },
      screen = { row = row + i - 1, col = col, width = image.width, height = 1, zindex = 2 },
    }
  end
  return placements
end

return M
