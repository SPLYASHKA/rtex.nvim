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

-- Prefer a space beside the source cursor. When the equation is wide, use
-- the larger of the areas above and below it without obscuring the cursor.
local function geometry(win, cursor, image, rows)
  local top, left = unpack(api.nvim_win_get_position(win))
  local width, height = api.nvim_win_get_width(win), api.nvim_win_get_height(win)
  local bottom, right = top + height, left + width
  local textoff = vim.fn.getwininfo(win)[1].textoff
  local pos = vim.fn.screenpos(win, cursor[1], cursor[2] + 1)
  if pos.row == 0 then
    return
  end
  local border = image.width + 2 <= width and height >= 3 and 1 or 0
  local total_width = image.width + 2 * border
  local max_rows = math.max(1, math.min(rows, image.height))
  local col, row, count
  local right_space, left_space = right - pos.col, pos.col - left - 1
  if right_space >= total_width + 1 or left_space >= total_width + 1 then
    count = math.min(max_rows, height - 2 * border)
    if right_space >= total_width + 1 then
      col = pos.col + 1
    else
      col = pos.col - total_width - 2
    end
    row = clamp(pos.row - 1 - math.floor(count / 2), top, bottom - count - 2 * border)
  else
    local above, below = pos.row - top - 1, bottom - pos.row
    local space = math.max(above, below)
    if space <= 2 * border then
      border = 0
      total_width = image.width
    end
    count = math.min(max_rows, space - 2 * border)
    col = clamp(left + textoff + math.floor((width - textoff - total_width) / 2), left, right - total_width)
    if below >= above then
      row = pos.row
    else
      row = pos.row - 1 - count - 2 * border
    end
  end
  if count < 1 or total_width > width then
    return
  end
  if not image.tiles and count < image.height then
    return
  end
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
      image = { data = image.tiles[tile] },
      screen = { row = row + i - 1, col = col, width = image.width, height = 1, zindex = 2 },
    }
  end
  return placements
end

return M
