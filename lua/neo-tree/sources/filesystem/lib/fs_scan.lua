-- This files holds code for scanning the filesystem to build the tree.
local uv = vim.uv or vim.loop

local renderer = require("neo-tree.ui.renderer")
local utils = require("neo-tree.utils")
local filter_external = require("neo-tree.sources.filesystem.lib.filter_external")
local file_items = require("neo-tree.sources.common.file-items")
local file_nesting = require("neo-tree.sources.common.file-nesting")
local log = require("neo-tree.log")
local fs_watch = require("neo-tree.sources.filesystem.lib.fs_watch")
local git = require("neo-tree.git")
local git_utils = require("neo-tree.git.utils")
local events = require("neo-tree.events")
local nt = require("neo-tree")
local async = require("plenary.async")
local ignored = require("neo-tree.sources.filesystem.lib.ignored")

local M = {}

--- how many entries to load per readdir
local ENTRIES_BATCH_SIZE = 1000

---@param cwd string Filters what worktrees to view. Should be an ancestor of all the items.
---@param items neotree.FileItem[]
---@param possible_worktree_roots string[] Roots of newly-discovered nested repositories found while scanning.
local mark_gitignored = function(cwd, items, possible_worktree_roots)
  if vim.in_fast_event() then
    log.warn("mark_gitignored cannot be called in a fast event", debug.traceback())
    return
  end
  local upward_status_found = false
  ---@type [string, neotree.git.Status?][]
  local roots_and_statuses = {}

  -- Filter for visible worktrees
  for worktree_root, worktree in pairs(git.worktrees) do
    local is_upward = utils.is_subpath(worktree_root, cwd, true)
    if is_upward or utils.is_subpath(cwd, worktree_root, true) then
      roots_and_statuses[#roots_and_statuses + 1] =
        { worktree_root, worktree.status_progress.ignored and worktree.status or nil }
    end
    if is_upward then
      upward_status_found = true
    end
  end

  -- Verify statuses for new worktrees
  if not upward_status_found then
    local maybe_worktree_root = git_utils.might_be_in_git_repo(cwd)
    if maybe_worktree_root then
      possible_worktree_roots[#possible_worktree_roots + 1] = maybe_worktree_root
    end
  end

  for _, worktree_root in ipairs(possible_worktree_roots) do
    local worktree = git.worktrees[worktree_root]
    if not worktree or not worktree.status then
      local real_root = git.find_worktree_info(worktree_root)
      if real_root == worktree_root then
        roots_and_statuses[#roots_and_statuses + 1] = { worktree_root }
      end
    end
  end

  -- Sort by descending key length since we want to ensure that the most specific worktrees are matched first
  table.sort(roots_and_statuses, function(a, b)
    local root_a, root_b = a[1], b[1]
    return #root_a > #root_b
  end)

  -- 1. Sort items into per-worktree-root lists
  local worktree_data = {}
  for _, root_and_status in ipairs(roots_and_statuses) do
    local worktree_root, status = unpack(root_and_status)
    -- Second is list of items within the worktree root
    worktree_data[worktree_root] = { status, {} }
  end

  -- Populate the items within the worktree root
  for _, item in ipairs(items) do
    for _, root_and_status in ipairs(roots_and_statuses) do
      local worktree_root = root_and_status[1]
      local path = item.path
      if worktree_root ~= path and utils.is_subpath(worktree_root, path, true) then
        local items_within_root = worktree_data[worktree_root][2]
        items_within_root[#items_within_root + 1] = item
        break
      end
    end
  end

  -- 2. Process each root group
  for worktree_root, data in pairs(worktree_data) do
    local git_status, items_within_root = unpack(data)

    if not git_status then
      -- Use ls-files for roots without a current status
      local paths = {}
      local item_map = {}
      for _, item in ipairs(items_within_root) do
        paths[#paths + 1] = item.path
        item_map[item.path] = item
      end

      local ignored_paths = require("neo-tree.git.ls-files").ignored(worktree_root)
      if not ignored_paths then
        log.warn("Could not check ignored paths for", worktree_root)
      else
        for _, ignored_path in ipairs(ignored_paths) do
          local item = item_map[ignored_path]
          if item then
            item.filtered_by = item.filtered_by or {}
            item.filtered_by.gitignored = true
          end
        end
      end
    else
      -- Rely on the status
      for _, item in ipairs(items_within_root) do
        local status =
          git._find_existing_status_code_in_git_status(git_status, worktree_root, item.path)
        if status == "!" then
          item.filtered_by = item.filtered_by or {}
          item.filtered_by.gitignored = true
        elseif item.filtered_by then
          item.filtered_by.gitignored = nil
        end
      end
    end
  end
end

---@param context neotree.sources.filesystem.Context
---@param dir_path string
local on_directory_loaded = function(context, dir_path)
  local state = context.state
  local folder = context.folders[dir_path]
  if not folder then
    return
  end

  folder.loaded = true

  local target_path = folder.is_link and utils.path_join(folder.path, folder.link_to) or folder.path

  -- A folder with a .git entry among its children is the root of its own worktree.
  -- The tree root is already covered by the source, so only nested repositories are
  -- left to register here.
  if nt.config.enable_git_status and folder.path ~= state.path then
    for _, child in ipairs(folder.children) do
      if
        vim.endswith(child.path, utils.path_separator .. ".git")
        and not git.worktrees[target_path]
      then
        context.nested_worktree_roots[#context.nested_worktree_roots + 1] = target_path
        -- try running a status (and potentially start tracking)
        if nt.config.git_status_async then
          git.status_async(target_path, nil, nt.config.git_status_async_options)
        else
          vim.schedule(function()
            git.status(target_path, nil, false)
          end)
        end
        break
      end
    end
  end

  if state.use_libuv_file_watcher then
    -- git folders seem to throw off fs events constantly, ignore them this time.
    if target_path:find(".git", 1, true) then
      -- https://git-scm.com/docs/gitrepository-layout
      -- Git repository comes in two different flavours:
      -- a .git directory at the root of the working tree;
      -- a <project>.git directory that is a bare repository (i.e. without its own working tree), that is typically used for exchanging histories with others by pushing into it and fetching from it.
      -- Also you can have a plain text file .git at the root of your working tree

      -- NOTE: might need better checks for this in the future?
      if
        target_path:find(".git\\", 1, true)
        or target_path:find(".git/", 1, true)
        or vim.endswith(target_path, ".git")
      then
        log.debug("watch_folder(path): Skipping git folder:", target_path)
        return
      end
    end
    local fs_watch_callback = vim.schedule_wrap(function(err, fname)
      if err then
        log.error("file_event_callback: ", err)
        return
      end

      if context.is_a_never_show_file(fname) then
        -- don't fire events for nodes that are designated as "never show"
        return
      end

      events.fire_event(events.FS_EVENT, { afile = target_path })
    end)

    log.trace("Adding fs watcher for", target_path)

    fs_watch.watch_folder(target_path, fs_watch_callback)
  end
end

---@param context neotree.sources.filesystem.Context
local render_context = function(context)
  local state = context.state
  local root = context.root
  local parent_id = context.parent_id
  fs_watch.updated_watched()

  if root and root.children then
    file_items.advanced_sort(root.children, state)
  end
  if parent_id then
    -- lazy loading a child folder
    renderer.show_nodes(root.children, state, parent_id, context.callback)
  else
    -- full render of the tree
    renderer.show_nodes({ root }, state, nil, context.callback)
  end

  context.state = nil
  context.callback = nil
  context.all_items = nil
  context.root = nil
  context.parent_id = nil
end

---@param state neotree.sources.filesystem.State
local should_check_gitignore = function(state)
  if state.search_pattern and state.check_gitignore_in_search == false then
    return false
  end
  if state.filtered_items.hide_gitignored then
    return true
  end
  if state.enable_git_status == false then
    return false
  end
end

---@param context neotree.sources.filesystem.Context
---@param skip_render_context boolean?
local job_complete = function(context, skip_render_context)
  local state = context.state
  file_nesting.nest_items(context)
  ignored.mark_ignored(state, context.all_items)
  if should_check_gitignore(state) then
    mark_gitignored(state.path, context.all_items, context.nested_worktree_roots)
  end
  if not skip_render_context then
    vim.schedule(function()
      if context.current() then
        render_context(context)
      end
    end)
  end
  return context
end

local function create_node(context, node)
  pcall(file_items.create_item, context, node.path, node.type)
end

---@param err string libuv error
---@return boolean is_permission_error
local function is_permission_error(err)
  -- Permission errors may be common when scanning over lots of folders;
  -- this is used to check for them and log to `debug` instead of `error`.
  return vim.startswith(err, "EPERM") or vim.startswith(err, "EACCES")
end

local function get_children_sync(path)
  local children = {}
  local dir, err = uv.fs_opendir(path, nil, ENTRIES_BATCH_SIZE)
  if not dir then
    ---@cast err -nil
    if is_permission_error(err) then
      log.debug(err)
    else
      log.error(err)
    end
    return children
  end
  repeat
    local stats = uv.fs_readdir(dir)
    if not stats then
      break
    end
    local more = false
    for i, stat in ipairs(stats) do
      more = i == ENTRIES_BATCH_SIZE
      local child_path = utils.path_join(path, stat.name)
      table.insert(children, { path = child_path, type = stat.type })
    end
  until not more
  uv.fs_closedir(dir)
  return children
end

local function get_children_async(path, callback)
  local children = {}
  uv.fs_opendir(path, function(err, dir)
    if err then
      if is_permission_error(err) then
        log.debug(err)
      else
        log.error(err)
      end
      callback(children)
      return
    end
    local readdir_batch
    readdir_batch = function(_, stats)
      if stats then
        local more = false
        for i, stat in ipairs(stats) do
          more = i == ENTRIES_BATCH_SIZE
          local child_path = utils.path_join(path, stat.name)
          table.insert(children, { path = child_path, type = stat.type })
        end
        if more then
          return uv.fs_readdir(dir, readdir_batch)
        end
      end
      uv.fs_closedir(dir)
      callback(children)
    end

    uv.fs_readdir(dir, readdir_batch)
  end, ENTRIES_BATCH_SIZE)
end

local function scan_dir_sync(context, path)
  local children = get_children_sync(path)
  for _, child in ipairs(children) do
    create_node(context, child)
    if child.type == "directory" then
      local grandchild_nodes = get_children_sync(child.path)
      if
        grandchild_nodes == nil
        or #grandchild_nodes == 0
        or (#grandchild_nodes == 1 and grandchild_nodes[1].type == "directory")
        or context.recursive
      then
        scan_dir_sync(context, child.path)
      end
    end
  end
  on_directory_loaded(context, path)
end

--- async method
local function scan_dir_async(context, path)
  log.debug("scan_dir_async - start", path)

  local get_children = async.wrap(function(_path, callback)
    return get_children_async(_path, callback)
  end, 2)

  local children = get_children(path)
  for _, child in ipairs(children) do
    create_node(context, child)
    if child.type == "directory" then
      local grandchild_nodes = get_children(child.path)
      if
        grandchild_nodes == nil
        or #grandchild_nodes == 0
        or (#grandchild_nodes == 1 and grandchild_nodes[1].type == "directory")
        or context.recursive
      then
        scan_dir_async(context, child.path)
      end
    end
  end

  on_directory_loaded(context, path)
  log.debug("scan_dir_async - finish", path)
  return path
end

-- async_scan scans all the directories in context.paths_to_load
-- and adds them as items to render in the UI.
---@param context neotree.sources.filesystem.Context
local function async_scan(context, path)
  log.trace("async_scan:", path)
  local scan_mode = require("neo-tree").config.filesystem.scan_mode

  if scan_mode == "deep" then
    local scan_tasks = {}
    for _, p in ipairs(context.paths_to_load) do
      local scan_task = function()
        scan_dir_async(context, p)
      end
      table.insert(scan_tasks, scan_task)
    end

    async.util.run_all(
      scan_tasks,
      vim.schedule_wrap(function()
        job_complete(context)
      end)
    )
    return
  end

  -- scan_mode == "shallow"
  context.directories_scanned = 0
  context.directories_to_scan = #context.paths_to_load

  context.on_exit = vim.schedule_wrap(function()
    job_complete(context)
  end)

  -- from https://github.com/nvim-lua/plenary.nvim/blob/master/lua/plenary/scandir.lua
  local function read_dir(current_dir, ctx)
    uv.fs_opendir(current_dir, function(openerr, dir)
      if openerr then
        log.error(current_dir, ": ", openerr)
        return
      end
      local function on_fs_readdir(readerr, entries)
        if readerr then
          log.error(current_dir, ": ", readerr)
          return
        end
        if entries then
          for _, entry in ipairs(entries) do
            local success, item = pcall(
              file_items.create_item,
              ctx,
              utils.path_join(current_dir, entry.name),
              entry.type
            )
            if success then
              if ctx.recursive and item.type == "directory" then
                ctx.directories_to_scan = ctx.directories_to_scan + 1
                table.insert(ctx.paths_to_load, item.path)
              end
            else
              log.error("Error creating item for ", path, ":", item)
            end
          end

          uv.fs_readdir(dir, on_fs_readdir)
          return
        end
        uv.fs_closedir(dir)
        on_directory_loaded(ctx, current_dir)
        ctx.directories_scanned = ctx.directories_scanned + 1
        if ctx.directories_scanned == #ctx.paths_to_load then
          ctx.on_exit()
        end
      end

      uv.fs_readdir(dir, on_fs_readdir)
    end)
  end

  for i = 1, context.directories_to_scan do
    read_dir(context.paths_to_load[i], context)
  end
end

---@param context neotree.sources.filesystem.Context
---@param path_to_scan string
local function sync_scan(context, path_to_scan)
  log.trace("sync_scan:", path_to_scan)
  local scan_mode = require("neo-tree").config.filesystem.scan_mode
  if scan_mode == "deep" then
    for _, path in ipairs(context.paths_to_load) do
      scan_dir_sync(context, path)
      -- scan_dir(context, path)
    end
    job_complete(context)
  else -- scan_mode == "shallow"
    local dir, err = uv.fs_opendir(path_to_scan, nil, ENTRIES_BATCH_SIZE)
    if dir then
      repeat
        local stats = uv.fs_readdir(dir)
        if not stats then
          break
        end

        local more = false
        for i, stat in ipairs(stats) do
          more = i == ENTRIES_BATCH_SIZE
          local path = utils.path_join(path_to_scan, stat.name)
          local success, item = pcall(file_items.create_item, context, path, stat.type)
          if success then
            if context.recursive and stat.type == "directory" then
              table.insert(context.paths_to_load, path)
            end
          else
            log.error("Error creating item for ", path, ":", item)
          end
        end
      until not more
      uv.fs_closedir(dir)
    else
      log.error("Error opening dir:", err)
    end

    local paths_to_load = context.paths_to_load
    local folders = context.folders

    on_directory_loaded(context, path_to_scan)

    -- check to see if there are more folders to load
    local next_path = nil
    while #paths_to_load > 0 and not next_path do
      next_path = table.remove(paths_to_load)
      -- ensure that the path is still valid
      local result = uv.fs_stat(next_path)
      -- ensure that the result is a directory
      if result and result.type == "directory" then
        -- ensure that it is not already loaded
        local existing = folders[next_path]
        if existing and existing.loaded then
          next_path = nil
        end
      else
        -- if the path doesn't exist, skip it
        next_path = nil
      end
    end

    if next_path then
      sync_scan(context, next_path)
    else
      job_complete(context)
    end
  end
end

---@param state neotree.sources.filesystem.StateWithTree
---@param parent_id string?
---@param path_to_reveal string?
---@param callback function
M.get_items_sync = function(state, parent_id, path_to_reveal, callback)
  M.get_items(state, parent_id, path_to_reveal, callback, false)
end

---@param state neotree.sources.filesystem.StateWithTree
---@param parent_id string?
---@param path_to_reveal string?
---@param callback function
M.get_items_async = function(state, parent_id, path_to_reveal, callback)
  M.get_items(state, parent_id, path_to_reveal, callback, true)
end

---@param context neotree.sources.filesystem.Context
local handle_search_pattern = function(context)
  local state = context.state
  local root = context.root
  local request = filter_external.begin(state)
  context.current = function()
    return request.current() and renderer.window_exists(state)
  end
  local callback = context.callback
  if callback then
    -- The renderer schedules the cursor movement separately from the draw.
    context.callback = function()
      if context.current() and state.tabid == vim.api.nvim_get_current_tabpage() then
        callback()
      end
    end
  end
  local search_opts = {
    request = request,
    filtered_items = state.filtered_items,
    find_command = state.find_command,
    limit = state.search_limit or 50,
    path = root.path,
    term = state.search_pattern,
    find_args = state.find_args,
    find_by_full_path_words = state.find_by_full_path_words,
    fuzzy_finder_mode = state.fuzzy_finder_mode,
    on_insert = function(err, path)
      if err then
        log.debug(err)
      else
        file_items.create_item(context, path)
      end
    end,
    on_exit = function()
      job_complete(context)
    end,
  }
  if state.use_fzy then
    filter_external.fzy_sort_files(search_opts, state)
  else
    filter_external.find_files(search_opts)
  end
end

---@param context neotree.sources.filesystem.Context
---@param async_dir_scan boolean
local handle_refresh_or_up = function(context, async_dir_scan)
  local parent_id = context.parent_id
  local path_to_reveal = context.path_to_reveal
  local state = context.state
  local path = parent_id or state.path
  context.paths_to_load = {}
  if parent_id == nil then
    if utils.truthy(state.force_open_folders) then
      for _, f in ipairs(state.force_open_folders) do
        table.insert(context.paths_to_load, f)
      end
    elseif state.tree then
      context.paths_to_load = renderer.get_expanded_nodes(state.tree, state.path)
    end
    -- Ensure parents of all expanded nodes are also scanned
    if #context.paths_to_load > 0 and state.tree then
      ---@type table<string, boolean?>
      local seen = {}
      for _, p in ipairs(context.paths_to_load) do
        ---@type string?
        local current = p
        while current do
          if seen[current] then
            break
          end
          seen[current] = true
          local current_node = state.tree:get_node(current)
          current = current_node and current_node:get_parent_id()
        end
      end
      context.paths_to_load = vim.tbl_keys(seen)
    end
    -- Ensure that there are no nested files in the list of folders to load
    context.paths_to_load = vim.tbl_filter(function(p)
      local stats = uv.fs_stat(p)
      return stats and stats.type == "directory" or false
    end, context.paths_to_load)
    if path_to_reveal then
      -- be sure to load all of the folders leading up to the path to reveal
      local path_to_reveal_parts = utils.split(path_to_reveal, utils.path_separator)
      table.remove(path_to_reveal_parts) -- remove the file name
      -- add all parent folders to the list of paths to load
      utils.reduce(path_to_reveal_parts, utils.abspath_prefix(path_to_reveal), function(acc, part)
        local current_path = utils.path_join(acc, part)
        if #current_path > #path then -- within current root
          table.insert(context.paths_to_load, current_path)
          table.insert(state.default_expanded_nodes, current_path)
        end
        return current_path
      end)
      context.paths_to_load = utils.unique(context.paths_to_load)
    end
  end

  local filtered_items = state.filtered_items or {}
  context.is_a_never_show_file = function(fname)
    if fname then
      local _, name = utils.split_path(fname)
      if name then
        if filtered_items.never_show and filtered_items.never_show[name] then
          return true
        end
        if utils.is_filtered_by_pattern(filtered_items.never_show_by_pattern, fname, name) then
          return true
        end
      end
    end
    return false
  end
  table.insert(context.paths_to_load, path)
  if async_dir_scan then
    async_scan(context, path)
  else
    sync_scan(context, path)
  end
end

---@class neotree.sources.filesystem.Context : neotree.FileItemContext
---@field state neotree.sources.filesystem.State
---@field current fun(): boolean
---@field recursive boolean?
---@field parent_id string?
---@field callback function?
---@field async boolean?
---@field root neotree.FileItem.Directory|neotree.FileItem.Link
---@field directories_scanned integer?
---@field directories_to_scan integer?
---@field on_exit function?
---async
---@field paths_to_load string[]
---@field is_a_never_show_file fun(filename: string?):boolean
---@field nested_worktree_roots string[] Roots of newly-discovered nested repositories found while scanning.

---@class neotree.sources.filesystem.State : neotree.State, neotree.Config.Filesystem
---@field path string
---@field _filter_prompt? table
---@field _search? neotree.SearchRequest
---@field _search_buffer? integer

---@class neotree.sources.filesystem.StateWithTree : neotree.StateWithTree, neotree.sources.filesystem.State

---@param state neotree.sources.filesystem.State
---@param parent_id string?
---@param callback function?
---@param async_dir_scan boolean?
---@param recursive boolean?
M.get_items = function(state, parent_id, path_to_reveal, callback, async_dir_scan, recursive)
  renderer.acquire_window(state)
  if state.async_directory_scan == "always" then
    async_dir_scan = true
  elseif state.async_directory_scan == "never" then
    async_dir_scan = false
  elseif type(async_dir_scan) == "nil" then
    async_dir_scan = (state.async_directory_scan == "auto") or state.async_directory_scan ~= nil
  end

  if not parent_id then
    M.stop_watchers(state)
  end
  ---@type neotree.sources.filesystem.Context
  local context = file_items.create_context() --[[@as neotree.sources.filesystem.Context]]
  context.state = state
  context.parent_id = parent_id
  context.path_to_reveal = path_to_reveal
  context.recursive = recursive
  context.callback = callback
  context.nested_worktree_roots = {}
  -- Create root folder
  local root = file_items.create_item(context, parent_id or state.path, "directory") --[[@as neotree.FileItem.Directory]]
  root.name = vim.fn.fnamemodify(root.path, ":~")
  root.loaded = true
  root.search_pattern = state.search_pattern
  context.root = root
  context.folders[root.path] = root
  state.default_expanded_nodes = state.force_open_folders or { state.path }

  if state.search_pattern then
    handle_search_pattern(context)
  else
    filter_external.cancel(state)
    -- Clearing the filter starts a normal directory scan. Its queued draw
    -- must not reopen a closed tree or replace the results of a newer query.
    local buf, win, path = state.bufnr, state.winid, state.path
    context.current = function()
      return not state.search_pattern
        and state.path == path
        and state.bufnr == buf
        and state.winid == win
        and renderer.window_exists(state)
    end
    -- In the case of a refresh or navigating up, we need to make sure that all
    -- open folders are loaded.
    handle_refresh_or_up(context, async_dir_scan)
  end
end

---@param state neotree.sources.filesystem.StateWithTree
---@param parent_id string
---@param recursive boolean?
M.get_dir_items_async = function(state, parent_id, recursive)
  local context = file_items.create_context() --[[@as neotree.sources.filesystem.Context]]
  context.state = state
  context.parent_id = parent_id
  context.path_to_reveal = nil
  context.recursive = recursive
  context.callback = nil
  context.paths_to_load = {}
  context.nested_worktree_roots = {}

  -- Create root folder
  local root = file_items.create_item(context, parent_id or state.path, "directory") --[[@as neotree.FileItem.Directory]]
  root.name = vim.fn.fnamemodify(root.path, ":~")
  root.loaded = true
  root.search_pattern = state.search_pattern
  context.root = root
  context.folders[root.path] = root
  state.default_expanded_nodes = state.force_open_folders or { state.path }

  local filtered_items = state.filtered_items or {}
  context.is_a_never_show_file = function(fname)
    if fname then
      local _, name = utils.split_path(fname)
      if name then
        if filtered_items.never_show and filtered_items.never_show[name] then
          return true
        end
        if utils.is_filtered_by_pattern(filtered_items.never_show_by_pattern, fname, name) then
          return true
        end
      end
    end
    return false
  end
  table.insert(context.paths_to_load, parent_id)

  local scan_tasks = {}
  for _, p in ipairs(context.paths_to_load) do
    local scan_task = function()
      scan_dir_async(context, p)
    end
    table.insert(scan_tasks, scan_task)
  end
  async.util.join(scan_tasks)

  local finalize = async.wrap(function(_context, _callback)
    vim.schedule(function()
      job_complete(context, true)
      render_context(_context)
      _callback()
    end)
  end, 2)
  finalize(context)
end

---Stop watchers for the current state
---@param state neotree.sources.filesystem.State
M.stop_watchers = function(state)
  if state.use_libuv_file_watcher and state.tree then
    -- We are loaded a new root or refreshing, unwatch any folders that were
    -- previously being watched.
    local loaded_folders = renderer.select_nodes(state.tree, function(node)
      return node.type == "directory" and node.loaded
    end)

    for worktree_root, worktree in pairs(git.worktrees) do
      if utils.is_subpath(worktree_root, state.path) then
        fs_watch.unwatch_folder(worktree.git_dir)
      end
    end

    for _, folder in ipairs(loaded_folders) do
      log.trace("Unwatching folder", folder.path)
      if folder.is_link then
        fs_watch.unwatch_folder(utils.path_join(folder.path, folder.link_to))
      else
        fs_watch.unwatch_folder(folder:get_id())
      end
    end
  else
    log.debug(
      "Not unwatching folders... use_libuv_file_watcher is",
      state.use_libuv_file_watcher,
      " and state.tree is",
      utils.truthy(state.tree)
    )
  end
end

return M
