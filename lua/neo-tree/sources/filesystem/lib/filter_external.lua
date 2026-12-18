local log = require("neo-tree.log")
local utils = require("neo-tree.utils")

local M = {}
local fd_supports_max_results = nil

local test_for_max_results = function(cmd)
  if fd_supports_max_results == nil then
    if cmd == "fd" or cmd == "fdfind" then
      --test if it supports the max-results option
      local test = vim.fn.system(cmd .. " this_is_only_a_test --max-depth=1 --max-results=1")
      if test:match("^error:") then
        fd_supports_max_results = false
        log.debug(cmd, "does NOT support max-results")
      else
        fd_supports_max_results = true
        log.debug(cmd, "supports max-results")
      end
    end
  end
end

local get_find_command = function(state)
  if state.find_command then
    test_for_max_results(state.find_command)
    return state.find_command
  end

  if 1 == vim.fn.executable("fdfind") then
    state.find_command = "fdfind"
  elseif 1 == vim.fn.executable("fd") then
    state.find_command = "fd"
  elseif 1 == vim.fn.executable("find") and vim.fn.has("win32") == 0 then
    state.find_command = "find"
  elseif 1 == vim.fn.executable("where") then
    state.find_command = "where"
  end

  test_for_max_results(state.find_command)
  return state.find_command
end

-- Searches in different trees can run concurrently. Direct callers without
-- a tree still share a single slot.
---@class neotree.SearchRequest
---@field job? integer
---@field timer? uv.uv_timer_t
---@field current fun(): boolean
---@field limited? boolean

local default_owner = {}

---@param state? neotree.sources.filesystem.State
M.cancel = function(state)
  local owner = state or default_owner
  local request = owner._search
  if not request then
    return
  end
  -- Invalidate first. Neovim may still deliver buffered output and on_exit.
  owner._search = nil
  if request.timer and not request.timer:is_closing() then
    request.timer:close()
  end
  if request.job and not request.limited then
    vim.fn.jobstop(request.job)
  end
end

-- A query can be replaced while waiting for input, reading results or
-- waiting for a scheduled render. Equal search strings need not be the same
-- request (for example, typing, deleting and retyping the last character).
---@param state? neotree.sources.filesystem.State
M.begin = function(state)
  M.cancel(state)
  local owner = state or default_owner
  local buf, win, path, term = owner.bufnr, owner.winid, owner.path, owner.search_pattern
  ---@type neotree.SearchRequest
  local request
  request = {
    current = function()
      return owner._search == request
        and not owner.disposed
        and owner.path == path
        and owner.search_pattern == term
        and owner.bufnr == buf
        and owner.winid == win
    end,
  }
  owner._search = request
  if buf and owner._search_buffer ~= buf then
    owner._search_buffer = buf
    vim.api.nvim_create_autocmd("BufWinLeave", {
      buffer = buf,
      once = true,
      callback = function()
        if owner._search_buffer == buf then
          owner._search_buffer = nil
          M.cancel(state)
        end
      end,
    })
  end
  return request
end

-- Reaching a result limit completes this search successfully. An insert
-- callback may have already started another search on the same tree.
local function finish(request)
  if request.current() and request.job and not request.limited then
    request.limited = true
    vim.fn.jobstop(request.job)
  end
end

-- Channel callbacks may split a filename between chunks. Each stream has
-- its own partial line, including a possible unterminated final line at EOF.
local function read_lines(consume)
  local partial = ""
  return function(_, data)
    local eof = #data == 1 and data[1] == ""
    data[1] = partial .. data[1]
    partial = eof and "" or data[#data]
    for i = 1, eof and 1 or #data - 1 do
      local line = data[i]:gsub("\r$", "")
      if line ~= "" and consume(line) == false then
        break
      end
    end
  end
end

---@class neotree.FileKind
---@field file boolean?
---@field directory boolean?
---@field symlink boolean?
---@field socket boolean?
---@field pipe boolean?
---@field executable boolean?
---@field empty boolean?
---@field block boolean? Only for `find`
---@field character boolean? Only for `find`

---@class neotree.SearchIgnore
---@field dotfiles? boolean
---@field gitignore? boolean
---@field keep_dotfile? fun(path: string, name: string): boolean

local function get_search_ignore(filters, directory_only)
  ---@type neotree.SearchIgnore
  local ignore = {
    dotfiles = not filters.visible and filters.hide_dotfiles,
    gitignore = not filters.visible and filters.hide_gitignored,
  }
  if not ignore.dotfiles or directory_only then
    return ignore
  end

  local always = filters.always_show or {}
  local patterns = filters.always_show_by_pattern or {}
  local has_exceptions = next(patterns) ~= nil
  for name, enabled in pairs(always) do
    if enabled and type(name) == "string" and name:sub(1, 1) == "." then
      has_exceptions = true
      break
    end
  end
  if has_exceptions then
    local never = filters.never_show or {}
    ignore.keep_dotfile = function(path, name)
      if never[name] or utils.is_filtered_by_pattern(filters.never_show_by_pattern, path, name) then
        return false
      end
      return always[name] or utils.is_filtered_by_pattern(patterns, path, name)
    end
  end
  return ignore
end

---filter_files_external
-- Spawns a filter command based on `cmd`
---@param cmd string Command to execute. Use `get_find_command` most times.
---@param path string Base directory to start the search.
---@param glob string | nil If not nil, do glob search. Take precedence on `regex`
---@param regex string | nil If not nil, do regex search if command supports. if glob ~= nil, ignored
---@param full_path boolean If true, search agaist the absolute path
---@param kind neotree.FileKind | nil Return only true filetypes. If nil, all are returned.
---@param ignore neotree.SearchIgnore If true, ignored from result. Default: false
---@param limit? integer Maximum number of results. nil will return everything.
---@param find_args? string[] | table<string, string[]> Any additional options passed to command if any.
---@param on_insert? fun(err: string?, line: string): any Executed for each line of stdout and stderr.
---@param on_exit? fun(return_val: number): any Runs only for the current search.
---@param request? neotree.SearchRequest
M.filter_files_external = function(
  cmd,
  path,
  glob,
  regex,
  full_path,
  kind,
  ignore,
  limit,
  find_args,
  on_insert,
  on_exit,
  request
)
  request = request or M.begin()
  if glob and regex then
    log.at.warn.format(
      "both glob and regex are set. glob will take precedence. glob: %s, regex: %s",
      glob,
      regex
    )
  end
  ignore = ignore or {}
  kind = kind or {}
  limit = limit or math.huge -- math.huge == no limit
  local file_kind_map = {
    file = "f",
    directory = "d",
    symlink = "l",
    socket = "s",
    pipe = "p",
    executable = "x", -- only for `fd`
    empty = "e", -- only for `fd`
    block = "b", -- only for `find`
    character = "c", -- only for `find`
  }

  local args = {}
  local function append(...)
    for _, v in pairs({ ... }) do
      if v ~= nil then
        args[#args + 1] = v
      end
    end
  end

  local function append_find_args()
    if find_args then
      if type(find_args) == "string" then
        append(find_args)
      elseif type(find_args) == "table" then
        if find_args[1] then
          append(unpack(find_args))
        elseif find_args[cmd] then
          append(unpack(find_args[cmd])) ---@diagnostic disable-line
        end
      elseif type(find_args) == "function" then
        args = find_args(cmd, path, glob, args)
      end
    end
  end

  if cmd == "fd" or cmd == "fdfind" then
    if ignore.keep_dotfile then
      -- Let individual dotfiles reach the filter without descending into hidden trees.
      append("--hidden", "--exclude", ".*/")
    elseif not ignore.dotfiles then
      append("--hidden")
    end
    if not ignore.gitignore then
      append("--no-ignore")
    end
    append("--color", "never")
    -- Rejected dotfiles must not consume the result limit.
    if fd_supports_max_results and not ignore.keep_dotfile then
      if 0 < limit and limit < math.huge then
        append("--max-results", limit)
      end
      limit = math.huge
    end
    for k, v in pairs(kind) do
      if v and file_kind_map[k] ~= nil then
        append("--type", k)
      end
    end
    if full_path then
      append("--full-path")
      if glob ~= nil then
        local words = utils.split(glob, " ")
        regex = ".*" .. table.concat(words, ".*") .. ".*"
        glob = nil
      end
    end
    if glob ~= nil then
      append("--glob")
    end
    append_find_args()
    append("--", glob or regex or "")
    append(path)
  elseif cmd == "find" then
    append(path)
    local file_kinds = {}
    for k, v in pairs(kind) do
      if v and file_kind_map[k] ~= nil then
        file_kinds[#file_kinds + 1] = file_kind_map[k]
      end
    end
    if ignore.dotfiles then
      if ignore.keep_dotfile then
        append("-type", "d")
      end
      append("-name", ".*", "-prune", "-o")
    end
    if #file_kinds > 0 then
      append("-type", table.concat(file_kinds, ","))
    end
    if kind.empty then
      append("-empty")
    end
    if kind.executable then
      append("-executable")
    end
    if glob ~= nil and not full_path then
      append("-iname", glob)
    elseif glob ~= nil and full_path then
      local words = utils.split(glob, " ")
      regex = ".*" .. table.concat(words, ".*") .. ".*"
      append("-regextype", "sed", "-regex", regex)
    elseif regex ~= nil then
      append("-regextype", "sed", "-regex", regex)
    end
    append("-print")
    append_find_args()
  elseif cmd == "fzf" then
    -- This does not work yet, there's some kind of issue with how fzf uses stdout
    error("fzf is not a supported find_command")
    append_find_args()
    append("--no-sort", "--no-expect", "--filter", glob or regex) -- using the raw term without glob patterns
  elseif cmd == "where" then
    append_find_args()
    append("/r", path, glob or regex)
  else
    return { "No search command found!" }
  end

  -- A Neovim job ID refers to this invocation, even after its OS PID is
  -- reused. Never signal a cached PID or cancel whichever search runs next.
  if not request.current() then
    return
  end
  local item_count = 0
  local function consume(line, err)
    if not request.current() or request.limited then
      return false
    end
    if not on_insert or item_count >= limit then
      return
    end
    if not err and ignore.keep_dotfile then
      local _, name = utils.split_path(line)
      if name and name:sub(1, 1) == "." and not ignore.keep_dotfile(line, name) then
        return
      end
    end
    on_insert(err, line)
    if not err then
      item_count = item_count + 1
      if item_count == limit then
        finish(request)
      end
    end
  end

  local ok, id = pcall(vim.fn.jobstart, vim.list_extend({ cmd }, args), {
    cwd = path,
    on_stdout = read_lines(consume),
    on_stderr = read_lines(function(line)
      return consume(line, line)
    end),
    on_exit = function(_, code)
      request.job = nil
      if request.current() and on_exit then
        on_exit(request.limited and 0 or code)
      end
    end,
  })
  if ok and id > 0 then
    request.job = id
  else
    -- A missing executable can raise E475 instead of returning -1.
    local err = "Could not start filesystem search: " .. cmd .. " (" .. tostring(id) .. ")"
    consume(err, err)
    if request.current() and on_exit then
      on_exit(-1)
    end
  end
end

local function fzy_sort_get_total_score(terms, path)
  local fzy = require("neo-tree.sources.common.filters.filter_fzy")
  local total_score = 0
  for _, term in ipairs(terms) do -- spaces in `opts.term` are treated as `and`
    local score = fzy.score(term, path)
    if score == fzy.get_score_min() then -- if any not found, end searching
      return 0
    end
    total_score = total_score + score
  end
  return total_score
end

local function modify_parent_scores(result_scores, path, score)
  local parent, _ = utils.split_path(path)
  while parent ~= nil do -- back propagate the score to its ancesters
    if score > (result_scores[parent] or 0) then
      result_scores[parent] = score
      parent, _ = utils.split_path(parent)
    else
      break
    end
  end
end

---@param state neotree.State
M.fzy_sort_files = function(opts, state)
  local request = opts.request or M.begin()
  state = state or {}
  local filters = opts.filtered_items
  local limit = opts.limit or 100
  local full_path_words = opts.find_by_full_path_words
  local fuzzy_finder_mode = opts.fuzzy_finder_mode
  local pwd = opts.path
  if pwd:sub(-1) ~= "/" then
    pwd = pwd .. "/"
  end
  local pwd_length = #pwd
  local terms = {}
  for term in string.gmatch(opts.term, "[^%s]+") do -- space split opts.term
    terms[#terms + 1] = term
  end

  -- The base search is anything that contains the characters in the term
  -- The fzy score is then used to sort the results
  local chars = {}
  local regex = ".*"
  local chars_to_escape =
    { "%", "+", "-", "?", "[", "^", "$", "(", ")", "{", "}", "=", "!", "<", ">", "|", ":", "#" }
  for _, term in ipairs(terms) do
    for c in term:gmatch(".") do
      if not chars[c] then
        chars[c] = true
        if chars_to_escape[c] then
          c = [[\]] .. c
        end
        regex = regex .. c .. ".*"
      end
    end
  end

  local result_counter = 0
  local scores = {}
  state.fzy_sort_result_scores = scores
  local function on_insert(err, path)
    if not err then
      local relative_path = path
      if not full_path_words and #path > pwd_length and path:sub(1, pwd_length) == pwd then
        relative_path = "./" .. path:sub(pwd_length + 1)
      end
      scores[path] = 0
      local score = fzy_sort_get_total_score(terms, relative_path)
      if score > 0 then
        scores[path] = score
        result_counter = result_counter + 1
        modify_parent_scores(scores, path, score)
        opts.on_insert(nil, path)
        if result_counter >= limit then
          finish(request)
        end
      end
    end
  end

  M.filter_files_external(
    get_find_command(state),
    pwd,
    nil,
    regex,
    true,
    { directory = fuzzy_finder_mode == "directory", file = fuzzy_finder_mode ~= "directory" },
    get_search_ignore(filters, fuzzy_finder_mode == "directory"),
    nil,
    opts.find_args,
    on_insert,
    opts.on_exit,
    request
  )
end

M.find_files = function(opts)
  local request = opts.request or M.begin()
  local filters = opts.filtered_items
  local full_path_words = opts.find_by_full_path_words
  local regex, glob = nil, nil
  local fuzzy_finder_mode = opts.fuzzy_finder_mode
  local find_command = get_find_command(opts)

  if
    (find_command == "fd" or find_command == "fdfind")
    and not full_path_words
    and not opts.term:find("[*?%[%]{}\\]")
  then
    -- fd's glob mode only folds ASCII case; regex mode supports Unicode.
    regex = opts.term:gsub("([\\.^$|?*+(){}%[%]])", "\\%1")
  else
    glob = opts.term
    if glob:sub(1) ~= "*" then
      glob = "*" .. glob
    end
    if glob:sub(-1) ~= "*" then
      glob = glob .. "*"
    end
  end

  M.filter_files_external(
    find_command,
    opts.path,
    glob,
    regex,
    full_path_words,
    { directory = fuzzy_finder_mode == "directory" },
    get_search_ignore(filters, fuzzy_finder_mode == "directory"),
    opts.limit or 200,
    opts.find_args,
    opts.on_insert,
    opts.on_exit,
    request
  )
end

return M
