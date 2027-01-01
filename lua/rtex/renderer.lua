local M = {}
local script = vim.fs.joinpath(
  vim.fs.dirname(vim.fs.dirname(vim.fs.dirname(debug.getinfo(1, 'S').source:sub(2)))),
  'worker',
  'render.cjs'
)
local job, buffer, next_id = nil, '', 0
local pending = {}

local function fail_all(message)
  local requests = pending
  pending = {}
  for _, callback in pairs(requests) do
    callback(nil, message)
  end
end

local function decode(image)
  local tiles
  if image.tiles then
    tiles = {}
    for i, tile in ipairs(image.tiles) do
      tiles[i + (image.firstTile or 0)] = vim.base64.decode(tile)
    end
  end
  return {
    data = image.png and vim.base64.decode(image.png),
    tiles = tiles,
    width = image.width,
    height = image.height,
    focus = image.focus,
    complete = not image.tiles or ((image.firstTile or 0) == 0 and #image.tiles == image.height),
  }
end

local function receive(line)
  local ok, response = pcall(vim.json.decode, line)
  if not ok or not response.id then
    return
  end
  local callback = pending[response.id]
  if not callback then
    return
  end
  pending[response.id] = nil
  if response.error then
    callback(nil, response.error)
    return
  end
  local full = decode(response.full)
  callback({ full = full, inline = response.inline and decode(response.inline) or full }, response.warning)
end

function M.available(config)
  return vim.fn.executable(config.node) == 1
    and vim.uv.fs_stat(vim.fs.joinpath(vim.fs.dirname(script), 'node_modules', 'mathjax-full')) ~= nil
    and vim.uv.fs_stat(vim.fs.joinpath(vim.fs.dirname(script), 'node_modules', '@resvg', 'resvg-wasm')) ~= nil
end

function M.warmup(config)
  if job then
    return true
  end
  local stderr = ''
  local channel = vim.fn.jobstart({ config.node, script }, {
    on_stdout = function(id, lines)
      if id ~= job or #lines == 0 then
        return
      end
      buffer = buffer .. lines[1]
      for i = 2, #lines do
        if buffer ~= '' then
          receive(buffer)
        end
        buffer = lines[i]
      end
    end,
    on_stderr = function(_, lines)
      stderr = (stderr .. table.concat(lines, '\n')):sub(-2048)
    end,
    on_exit = function(id)
      if id ~= job then
        return
      end
      job, buffer = nil, ''
      fail_all(stderr ~= '' and stderr or 'Math worker exited')
    end,
  })
  if channel <= 0 then
    return false
  end
  job = channel
  return true
end

function M.stop()
  if not job then
    return
  end
  local channel = job
  job, buffer = nil, ''
  vim.fn.jobstop(channel)
  fail_all('Math worker stopped')
end

function M.render(text, display, config, color, max_width, callback, cursor)
  if not M.warmup(config) then
    callback(nil, 'Cannot start math worker')
    return
  end
  next_id = next_id + 1
  local id = next_id
  pending[id] = callback
  local request = vim.json.encode({
    id = id,
    text = text,
    display = display,
    color = color,
    cellWidth = config.cell_width,
    cellHeight = config.cell_height,
    fontSize = config.font_size,
    scale = config.raster_scale,
    maxHeight = config.max_height,
    maxWidth = max_width,
    previewRows = config.preview_rows,
    floatingPreview = config.floating_preview and not (cursor and cursor.full),
    cursor = cursor and cursor.offset or nil,
    cursorColor = cursor and cursor.color or nil,
  })
  if vim.fn.chansend(job, request .. '\n') == 0 then
    M.stop()
    return
  end
  vim.defer_fn(function()
    if pending[id] then
      M.stop()
    end
  end, config.timeout_ms)
end

return M
