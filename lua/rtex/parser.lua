local M = {}

local function escaped(line, col)
  local n = 0
  while col > 1 and line:sub(col - 1, col - 1) == '\\' do
    n = n + 1
    col = col - 1
  end
  return n % 2 == 1
end

local function find_delimiter(line, delimiter, start)
  while true do
    local col = line:find(delimiter, start, true)
    if not col then
      return nil
    end
    if
      not escaped(line, col)
      and (delimiter ~= '$' or (line:sub(col - 1, col - 1) ~= '$' and line:sub(col + 1, col + 1) ~= '$'))
    then
      return col
    end
    start = col + #delimiter
  end
end

local function equation(row, col, end_row, end_col, text, display, block, delimiter_length)
  return {
    row = row - 1,
    col = col - 1,
    end_row = end_row - 1,
    end_col = end_col - 1,
    text = vim.trim(text),
    raw_text = text,
    content_col = col - 1 + delimiter_length,
    leading = (text:find('%S') or 1) - 1,
    display = display,
    block = block,
  }
end

function M.parse(lines)
  local result = {}
  local fence, block, frontmatter
  for row, line in ipairs(lines) do
    local trimmed = vim.trim(line)
    local marker = trimmed:match('^(```+)') or trimmed:match('^(~~~+)')
    if row == 1 and trimmed == '---' then
      frontmatter = true
    elseif frontmatter then
      if trimmed == '---' or trimmed == '...' then
        frontmatter = false
      end
    elseif fence then
      if
        marker
        and marker:sub(1, 1) == fence:sub(1, 1)
        and #marker >= #fence
        and trimmed:sub(#marker + 1):match('^%s*$')
      then
        fence = nil
      end
    elseif marker then
      fence, block = marker, nil
    elseif block then
      local close = find_delimiter(line, block.close, 1)
      if close and line:sub(close + #block.close):match('^%s*$') then
        block.parts[#block.parts + 1] = line:sub(1, close - 1)
        local text = table.concat(block.parts, '\n')
        if vim.trim(text) ~= '' then
          result[#result + 1] =
            equation(block.row, block.col, row, close + #block.close, text, true, true, #block.close)
        end
        block = nil
      else
        block.parts[#block.parts + 1] = line
      end
    elseif not line:match('^    ') and not line:match('^\t') then
      local col = 1
      while col <= #line do
        local char, pair = line:sub(col, col), line:sub(col, col + 1)
        if char == '`' and not escaped(line, col) then
          local run = line:sub(col):match('^`+')
          local close = col + #run
          while true do
            close = line:find(run, close, true)
            if not close or (line:sub(close - 1, close - 1) ~= '`' and line:sub(close + #run, close + #run) ~= '`') then
              break
            end
            close = close + #run
          end
          col = close and close + #run or col + #run
        else
          local open, close_delim
          if not escaped(line, col) then
            if pair == '$$' then
              open, close_delim = '$$', '$$'
            elseif pair == '\\[' then
              open, close_delim = '\\[', '\\]'
            elseif pair == '\\(' then
              open, close_delim = '\\(', '\\)'
            elseif char == '$' and line:sub(col + 1, col + 1):match('%S') then
              open, close_delim = '$', '$'
            end
          end
          if open then
            local display = open == '$$' or open == '\\['
            local standalone = line:sub(1, col - 1):match('^%s*$') ~= nil
            local close = find_delimiter(line, close_delim, col + #open)
            if close then
              local text = line:sub(col + #open, close - 1)
              local valid = vim.trim(text) ~= ''
                and (open ~= '$' or (not text:match('%s$') and not line:sub(close + 1, close + 1):match('%d')))
              if valid then
                local is_block = display and standalone and line:sub(close + #close_delim):match('^%s*$') ~= nil
                result[#result + 1] = equation(row, col, row, close + #close_delim, text, display, is_block, #open)
                col = close + #close_delim
              else
                col = col + #open
              end
            elseif display and standalone then
              block = { row = row, col = col, close = close_delim, parts = { line:sub(col + #open) } }
              break
            else
              col = col + #open
            end
          else
            col = col + 1
          end
        end
      end
    end
  end
  return result
end

return M
