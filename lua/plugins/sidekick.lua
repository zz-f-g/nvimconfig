local tool = "opencode"
local panel_filter = { external = false, cwd = true, terminal = true }

local function warn(message)
  vim.notify(message, vim.log.levels.WARN, { title = "OpenCode" })
end

local function panel()
  if vim.fn.executable(tool) ~= 1 then
    warn("OpenCode CLI is not installed.")
    return
  end

  -- Start a Sidekick terminal explicitly so it cannot select the legacy
  -- external OpenCode backend, even when the shared service is already running.
  local state = require("sidekick.cli.state")
  local existing = state.get(vim.tbl_extend("force", panel_filter, { name = tool }))[1]
  if existing then
    return existing.terminal, false
  end
  local attached = state.attach({ tool = require("sidekick.config").get_tool(tool) })
  return attached.terminal, true
end

local function range_operator(reference)
  _G.sidekick_opencode_range = function(kind)
    local text
    if reference then
      local location = require("sidekick.cli.context.location")
      local buf = vim.api.nvim_get_current_buf()
      if not location.is_file(buf) then
        warn("Save the buffer before adding a file reference.")
        return
      end
      text = location.get({
        buf = buf,
        range = { from = vim.api.nvim_buf_get_mark(buf, "["), to = vim.api.nvim_buf_get_mark(buf, "]"), kind = kind },
      }, { kind = "line" })
    else
      local types = { char = "v", line = "V", block = "\22" }
      local lines = vim.fn.getregion(vim.fn.getpos("'["), vim.fn.getpos("']"), { type = types[kind] })
      text = require("sidekick.text").to_text(lines)
    end

    if #text > 0 and panel() then
      require("sidekick.cli").send({
        name = tool,
        filter = panel_filter,
        text = text,
        focus = false,
        submit = false,
      })
    end
  end
  vim.go.operatorfunc = "v:lua.sidekick_opencode_range"
  return "g@"
end

local function api_get(cwd, path, callback)
  vim.system({ tool, "api", "get", path }, { cwd = cwd, text = true, timeout = 15000 }, vim.schedule_wrap(function(result)
    if result.code ~= 0 then
      local detail = vim.trim(result.stderr or "")
      callback(nil, detail ~= "" and detail or ("OpenCode API request failed (exit %d)."):format(result.code))
      return
    end
    local ok, body = pcall(vim.json.decode, result.stdout or "")
    if not ok or type(body) ~= "table" or type(body.data) ~= "table" then
      callback(nil, "Unexpected response from the OpenCode API.")
      return
    end
    callback(body)
  end))
end

local function response_items(messages)
  local items = {}
  for _, message in ipairs(messages) do
    if message.type == "assistant" and message.time and type(message.time.completed) == "number" then
      local parts = {}
      for _, part in ipairs(message.content or {}) do
        if part.type == "text" and type(part.text) == "string" and part.text:match("%S") then
          parts[#parts + 1] = part.text
        end
      end
      if #parts > 0 then
        local body = table.concat(parts, "\n\n")
        local summary = vim.trim(body):match("[^\r\n]+")
        items[#items + 1] = {
          id = message.id,
          text = body:gsub("%s+", " "),
          label = os.date("%Y-%m-%d %H:%M", math.floor(message.time.completed / 1000)) .. "  " .. summary,
          preview = { text = body, ft = "markdown", loc = false },
        }
      end
    end
  end
  return items
end

local function response_page(cwd, session_id, cursor, seen, callback)
  local path = "/api/session/" .. vim.uri_encode(session_id) .. "/message?type=assistant&limit=50"
  path = path .. (cursor and ("&cursor=" .. vim.uri_encode(cursor)) or "&order=desc")
  api_get(cwd, path, function(body, err)
    if err then
      callback(nil, nil, err)
      return
    end

    local items = response_items(body.data)
    local next_cursor = type(body.cursor) == "table" and body.cursor.next
    if type(next_cursor) ~= "string" or next_cursor == "" or seen[next_cursor] then
      callback(items)
      return
    end
    seen[next_cursor] = true
    if #items == 0 then
      response_page(cwd, session_id, next_cursor, seen, callback)
    else
      callback(items, next_cursor)
    end
  end)
end

local function history_picker(cwd, session_id, items, cursor, seen, insert)
  local ids, loading = {}, false
  for _, item in ipairs(items) do
    ids[item.id] = true
  end
  local load_key = { "load_older", mode = { "n", "i" }, desc = "Load older responses" }
  require("snacks.picker")({
    title = "OpenCode Responses (loaded only; Ctrl-l: older)",
    cwd = cwd,
    finder = function() return items end,
    format = function(item) return { { item.label } } end,
    preview = "preview",
    sort = { fields = { "score:desc", "idx" } },
    matcher = { sort_empty = false, file_pos = false },
    layout = { preset = "default", preview = true },
    win = {
      input = { keys = { ["<C-l>"] = load_key, ["<Esc>"] = { "cancel", mode = { "n", "i" } } } },
      list = { keys = { ["<C-l>"] = "load_older", ["<Esc>"] = "cancel" } },
    },
    actions = {
      load_older = function(picker)
        if loading then
          return
        end
        if not cursor then
          vim.notify("All OpenCode responses loaded.", vim.log.levels.INFO)
          return
        end

        loading = true
        local next_seen = vim.deepcopy(seen)
        response_page(cwd, session_id, cursor, next_seen, function(older, next_cursor, err)
          loading = false
          if picker.closed then
            return
          end
          if err then
            warn(err)
            return
          end
          seen, cursor = next_seen, next_cursor
          for _, item in ipairs(older) do
            if not ids[item.id] then
              ids[item.id] = true
              items[#items + 1] = item
            end
          end
          picker:find()
        end)
      end,
    },
    confirm = function(picker, item)
      if item then
        picker:close()
        insert(item.preview.text)
      end
    end,
  })
end

local function responses(history)
  if vim.fn.executable(tool) ~= 1 then
    warn("OpenCode CLI is not installed.")
    return
  end

  local cwd = vim.fn.getcwd()
  local buf = vim.api.nvim_get_current_buf()
  local line = vim.api.nvim_win_get_cursor(0)[1]
  local tick = vim.api.nvim_buf_get_changedtick(buf)
  local function insert(text)
    if not vim.api.nvim_buf_is_loaded(buf) or not vim.bo[buf].modifiable then
      warn("The original buffer is closed or not modifiable; response was not inserted.")
    elseif vim.api.nvim_buf_get_changedtick(buf) ~= tick then
      warn("The original buffer changed; invoke the shortcut again to choose a new insertion point.")
    else
      vim.api.nvim_buf_set_lines(buf, line, line, true, vim.split(text, "\n", { plain = true }))
    end
  end

  local path = "/api/session?directory=" .. vim.uri_encode(cwd) .. "&order=desc&parentID=null&archived=false&limit=1"
  api_get(cwd, path, function(body, err)
    if err then
      warn(err)
      return
    end
    local session = body.data[1]
    if not session then
      warn("No OpenCode session found for `" .. cwd .. "`.")
      return
    end
    local seen = {}
    response_page(cwd, session.id, nil, seen, function(items, cursor, page_err)
      if page_err then
        warn(page_err)
      elseif not items[1] then
        warn("No completed OpenCode response with text found in this session.")
      elseif history then
        history_picker(cwd, session.id, items, cursor, seen, insert)
      else
        insert(items[1].preview.text)
      end
    end)
  end)
end

return {
  {
    "folke/sidekick.nvim",
    dependencies = { "folke/snacks.nvim" },
    opts = {
      nes = { enabled = false },
      copilot = { status = { enabled = false } },
      cli = { mux = { enabled = false } },
    },
    keys = {
      {
        "<leader>at",
        function()
          local terminal, created = panel()
          if terminal and not created then terminal:toggle() end
        end,
        desc = "Toggle OpenCode",
      },
      { "<leader>al", function() responses(false) end, desc = "OpenCode Last Response" },
      { "<leader>ah", function() responses(true) end, desc = "OpenCode Response History" },
      {
        "<leader>ac",
        function() return range_operator(false) end,
        mode = { "n", "x" },
        expr = true,
        desc = "Paste Range into OpenCode Draft",
      },
      {
        "<leader>acc",
        function() return range_operator(false) .. "_" end,
        expr = true,
        desc = "Paste Line into OpenCode Draft",
      },
      {
        "<leader>ar",
        function() return range_operator(true) end,
        mode = { "n", "x" },
        expr = true,
        desc = "Reference Range in OpenCode Draft",
      },
      {
        "<leader>arr",
        function() return range_operator(true) .. "_" end,
        expr = true,
        desc = "Reference Line in OpenCode Draft",
      },
    },
  },
  {
    "folke/which-key.nvim",
    opts = { spec = { { "<leader>a", group = "OpenCode", mode = { "n", "x" } } } },
  },
}
