--This file should contain all commands meant to be used by mappings.
local fs_actions = require("neo-tree.sources.filesystem.lib.fs_actions")
local utils = require("neo-tree.utils")
local renderer = require("neo-tree.ui.renderer")
local events = require("neo-tree.events")
local inputs = require("neo-tree.ui.inputs")
local popups = require("neo-tree.ui.popups")
local log = require("neo-tree.log")
local compat = require("neo-tree.utils._compat")
local help = require("neo-tree.sources.common.help")
local Preview = require("neo-tree.sources.common.preview")
local async = require("plenary.async")
local git = require("neo-tree.git")
local node_expander = require("neo-tree.sources.common.node_expander")

---@alias neotree.TreeCommandNormal fun(state: neotree.StateWithTree, ...: any)

---@alias neotree.TreeCommandVisual fun(state: neotree.StateWithTree, selected_nodes: NuiTree.Node[], ...: any)

---@alias neotree.TreeCommand neotree.TreeCommandNormal|neotree.TreeCommandVisual

---Gets the node under the cursor node's parent
---@param state neotree.StateWithTree
---@return NuiTree.Node? node
local function get_folder_node(state)
  local tree = state.tree
  local node = tree:get_node()
  if not node then
    return
  end
  local last_id = node:get_id()

  while node do
    local insert_as_local = state.config.insert_as
    local insert_as_global = require("neo-tree").config.window.insert_as
    local use_parent
    if insert_as_local then
      use_parent = insert_as_local == "sibling"
    else
      use_parent = insert_as_global == "sibling"
    end

    local is_open_dir = node.type == "directory" and (node:is_expanded() or node.empty_expanded)
    if use_parent and not is_open_dir then
      return tree:get_node(node:get_parent_id())
    end

    if node.type == "directory" then
      return node
    end

    local parent_id = node:get_parent_id()
    if not parent_id or parent_id == last_id then
      return node
    else
      last_id = parent_id
      node = tree:get_node(parent_id)
    end
  end
end

---What part of the filepath to show when asking the user for a filepath to e.g. create or copy/move to.
---@param state neotree.StateWithTree
---@return string root_path The root path from which the relative source path should be taken
local function get_input_root(state)
  -- default to showing only the folder portion of the path
  local rootdir = get_folder_node(state):get_id()
  local show_path = state.config.show_path
  if show_path == "absolute" then
    rootdir = ""
  elseif show_path == "relative" then
    rootdir = state.path
  elseif show_path ~= nil and show_path ~= "none" then
    log.warn(
      'A neo-tree mapping was setup with a config.show_path option with invalid value: "'
        .. show_path
        .. '", falling back to its default: nil/"none"'
    )
  end
  ---TODO
  ---@diagnostic disable-next-line: return-type-mismatch
  return rootdir
end

---@class neotree.sources.Common.Commands
---@field [string] neotree.TreeCommand
local M = {}

---Adds all missing common commands to the given module
---@param to_source_command_module table The commands module for a source
---@param pattern string? A pattern specifying which commands to add, nil to add all
M._add_common_commands = function(to_source_command_module, pattern)
  for name, func in pairs(M) do
    if
      type(name) == "string"
      and not to_source_command_module[name]
      and (not pattern or name:find(pattern))
      and not name:find("^_")
    then
      to_source_command_module[name] = func
    end
  end
end

---Add a new file or dir at the current node
---@param callback function The callback to call when the command is done. Called with the parent node as the argument.
M.add = function(state, callback)
  local node = get_folder_node(state)
  if not node then
    return
  end
  local in_directory = node:get_id()
  fs_actions.create_node(in_directory, callback, get_input_root(state))
end

---Add a new file or dir at the current node
---@param callback function The callback to call when the command is done. Called with the parent node as the argument.
M.add_directory = function(state, callback)
  local node = get_folder_node(state)
  if not node then
    return
  end
  local in_directory = node:get_id()
  fs_actions.create_directory(in_directory, callback, get_input_root(state))
end

---Expand all nodes
---@param node table? A single node to expand (defaults to all root nodes)
---@param prefetcher table? an object with two methods `prefetch(state, node)` and `should_prefetch(node) => boolean`
M.expand_all_nodes = function(state, node, prefetcher)
  local root_nodes = node and { node } or state.tree:get_nodes()

  renderer.position.set(state, nil)

  local task = function()
    for _, root in pairs(root_nodes) do
      log.debug("Expanding all nodes under", root:get_id())
      node_expander.expand_directory_recursively(state, root, prefetcher)
    end
  end
  async.run(task, function()
    log.debug("All nodes expanded - redrawing")
    renderer.redraw(state)
  end)
end

---Expand all subnodes
---@param node table? A single node to expand (defaults to node under the cursor)
---@param prefetcher table? an object with two methods `prefetch(state, node)` and `should_prefetch(node) => boolean`
M.expand_all_subnodes = function(state, node, prefetcher)
  node = node or state.tree:get_node()
  if not node then
    return
  end
  M.expand_all_nodes(state, node, prefetcher)
end

---@param callback function
M.close_node = function(state, callback)
  local tree = state.tree
  local node = tree:get_node()
  if not node then
    return
  end
  local parent_node = tree:get_node(node:get_parent_id())
  local target_node

  if node:has_children() and node:is_expanded() then
    target_node = node
  else
    target_node = parent_node
  end
  assert(target_node, "no node found to close")

  local root = tree:get_nodes()[1]
  local is_root = target_node:get_id() == root:get_id()

  if target_node:has_children() and not is_root then
    target_node:collapse()
    renderer.redraw(state)
    renderer.focus_node(state, target_node:get_id())
    if state.explicitly_opened_nodes and state.explicitly_opened_nodes[target_node:get_id()] then
      state.explicitly_opened_nodes[target_node:get_id()] = false
    end
  end
end

M.close_all_subnodes = function(state)
  local tree = state.tree
  local node = tree:get_node()
  if not node then
    return
  end
  local parent_node = assert(tree:get_node(node:get_parent_id()))
  local target_node

  if node:has_children() and node:is_expanded() then
    target_node = node
  else
    target_node = parent_node
  end

  renderer.collapse_all_nodes(tree, target_node:get_id())
  renderer.redraw(state)
  renderer.focus_node(state, target_node:get_id())
  if state.explicitly_opened_nodes and state.explicitly_opened_nodes[target_node:get_id()] then
    state.explicitly_opened_nodes[target_node:get_id()] = false
  end
end

---@param state neotree.State
M.close_all_nodes = function(state)
  state.explicitly_opened_nodes = {}
  renderer.collapse_all_nodes(state.tree)
  renderer.redraw(state)
end

---@param state neotree.State
M.close_window = function(state)
  renderer.close(state)
end

---@param state neotree.State
M.toggle_auto_expand_width = function(state)
  if state.window.position == "float" then
    return
  end
  state.window.auto_expand_width = state.window.auto_expand_width == false
  local width = utils.resolve_width(state.window.width)
  if not state.window.auto_expand_width then
    if (state.window.last_user_width or width) >= vim.api.nvim_win_get_width(0) then
      state.window.last_user_width = width
    end
    compat.nvim_win_set_width(0, state.window.last_user_width)
    state.win_width = state.window.last_user_width
    state.longest_width_exact = 0
    log.trace("Collapse auto_expand_width.")
  end
  renderer.redraw(state)
end

---@param node NuiTree.Node
---@return neotree.clipboard.NodeInfo
local clipboard_node_info = function(node)
  return {
    id = node.id,
    name = node.name,
    path = node.path,
    type = node.type,
  }
end

---@param state neotree.State
local copy_node_to_clipboard = function(state, node)
  local existing = state.clipboard[node.id]
  if existing and existing.action == "copy" then
    state.clipboard[node.id] = nil
  else
    state.clipboard[node.id] = { action = "copy", node = clipboard_node_info(node) }
    log.info("Copied " .. node.name .. " to clipboard")
  end
  events.fire_event(events.NEO_TREE_CLIPBOARD_CHANGED, {
    state = state,
  })
end

---Marks node as copied, so that it can be pasted somewhere else.
---@param state neotree.State
M.copy_to_clipboard = function(state, callback)
  local node = state.tree:get_node()
  if not node or node.type == "message" then
    return
  end
  copy_node_to_clipboard(state, node)
  if callback then
    callback()
  end
end

---@type neotree.TreeCommandVisual
M.copy_to_clipboard_visual = function(state, selected_nodes, callback)
  for _, node in ipairs(selected_nodes) do
    if node.type ~= "message" then
      copy_node_to_clipboard(state, node)
    end
  end
  if callback then
    callback()
  end
end

---@param state neotree.State
---@param node NuiTree.Node
local cut_node_to_clipboard = function(state, node)
  local existing = state.clipboard[node.id]
  if existing and existing.action == "cut" then
    state.clipboard[node.id] = nil
  else
    state.clipboard[node.id] = { action = "cut", node = clipboard_node_info(node) }
    log.info("Cut " .. node.name .. " to clipboard")
  end
  events.fire_event(events.NEO_TREE_CLIPBOARD_CHANGED, {
    state = state,
  })
end

---Marks node as cut, so that it can be pasted (moved) somewhere else.
M.cut_to_clipboard = function(state, callback)
  local node = state.tree:get_node()
  if not node then
    return
  end
  cut_node_to_clipboard(state, node)
  if callback then
    callback()
  end
end

---@type neotree.TreeCommandVisual
M.cut_to_clipboard_visual = function(state, selected_nodes, callback)
  for _, node in ipairs(selected_nodes) do
    if node.type ~= "message" then
      cut_node_to_clipboard(state, node)
    end
  end
  if callback then
    callback()
  end
end

--------------------------------------------------------------------------------
-- Git commands
--------------------------------------------------------------------------------

---@param state neotree.State
M.git_add_file = function(state)
  local node = state.tree:get_node()
  if not node or node.type == "message" then
    return
  end
  local path = node:get_id()
  utils.execute_command({ "git", "add", "--", path })
  events.fire_event(events.GIT_EVENT)
end

M.git_unstage_file = function(state)
  local node = state.tree:get_node()
  if not node or node.type == "message" then
    return
  end
  local path = node:get_id()
  utils.execute_command({ "git", "reset", "--", path })
  events.fire_event(events.GIT_EVENT)
end

M.git_toggle_file_stage = function(state)
  local node = state.tree:get_node()
  if not node or node.type == "message" then
    return
  end
  local path = node:get_id()
  local status = git.find_existing_status_code(path)

  if not status then
    return
  end

  if type(status) == "table" then
    status = status[1]
  end

  local worktree_status = status:sub(2, 2)
  if worktree_status ~= "." then
    utils.execute_command({ "git", "add", "--", path })
  else
    utils.execute_command({ "git", "reset", "--", path })
  end
  events.fire_event(events.GIT_EVENT)
end

---@param state neotree.State
M.git_add_all = function(state)
  local cmd = { "git", "add", "-A" }
  vim.fn.system(cmd)
  events.fire_event(events.GIT_EVENT)
end

---@param state neotree.State
M.git_commit = function(state, and_push)
  local width = vim.fn.winwidth(0) - 2
  local row = vim.api.nvim_win_get_height(0) - 3
  local popup_options = {
    relative = "win",
    position = {
      row = row,
      col = 0,
    },
    size = width,
  }

  inputs.input("Commit message: ", "", function(msg)
    local cmd = { "git", "commit", "-m", msg }
    local title = "git commit"
    local result = vim.fn.systemlist(cmd)
    if vim.v.shell_error ~= 0 or (#result > 0 and vim.startswith(result[1], "fatal:")) then
      popups.alert("ERROR: git commit", result)
      return
    end
    if and_push then
      title = "git commit && git push"
      cmd = { "git", "push" }
      local result2 = vim.fn.systemlist(cmd)
      table.insert(result, "")
      for i = 1, #result2 do
        table.insert(result, result2[i])
      end
    end
    events.fire_event(events.GIT_EVENT)
    popups.alert(title, result)
  end, popup_options)
end

M.git_commit_and_push = function(state)
  M.git_commit(state, true)
end

M.git_pull = function(state)
  inputs.confirm("Run a git pull?", function(yes)
    if not yes then
      return
    end
    local result = vim.fn.systemlist({ "git", "pull" })
    events.fire_event(events.GIT_EVENT)
    popups.alert("git pull", result)
  end)
end

M.git_push = function(state)
  inputs.confirm("Are you sure you want to push your changes?", function(yes)
    if not yes then
      return
    end
    local result = vim.fn.systemlist({ "git", "push" })
    events.fire_event(events.GIT_EVENT)
    popups.alert("git push", result)
  end)
end

M.git_undo_last_commit = function(state)
  inputs.confirm("Are you sure you want to undo the last commit? (keeps changes)", function(yes)
    if yes then
      local cmd = { "git", "reset", "--soft", "HEAD~1" }
      local result = vim.fn.systemlist(cmd)
      if vim.v.shell_error ~= 0 then
        popups.alert("ERROR: git reset --soft HEAD~1", result)
        return
      end
      events.fire_event(events.GIT_EVENT)
      popups.alert(
        "git reset --soft HEAD~1",
        { "Last commit undone successfully", "Changes kept in staging area" }
      )
    end
  end)
end

M.git_revert_file = function(state)
  local node = state.tree:get_node()
  if not node or node.type == "message" then
    return
  end
  local path = node:get_id()
  local cmd = { "git", "checkout", "HEAD", "--", path }
  local msg = string.format("Are you sure you want to revert %s?", node.name)
  inputs.confirm(msg, function(yes)
    if yes then
      vim.fn.system(cmd)
      events.fire_event(events.GIT_EVENT)
    end
  end)
end

--------------------------------------------------------------------------------
-- END Git commands
--------------------------------------------------------------------------------

local get_sources = function()
  local config = require("neo-tree").config
  return config.source_selector.sources or config.sources
end

M.next_source = function(state)
  local sources = get_sources()
  local next_source = sources[1]
  for i, source_info in ipairs(sources) do
    if source_info.source == state.name then
      next_source = sources[i + 1]
      if not next_source then
        next_source = sources[1]
      end
      break
    end
  end

  require("neo-tree.command").execute({
    source = next_source.source,
    position = state.current_position,
    action = "focus",
  })
end

M.prev_source = function(state)
  local sources = get_sources()
  local next_source = sources[#sources]
  for i, source_info in ipairs(sources) do
    if source_info.source == state.name then
      next_source = sources[i - 1]
      if not next_source then
        next_source = sources[#sources]
      end
      break
    end
  end

  require("neo-tree.command").execute({
    source = next_source.source,
    position = state.current_position,
    action = "focus",
  })
end

local function set_sort(state, label)
  local sort = state.sort or { label = "Name", direction = -1 }
  if sort.label == label then
    sort.direction = sort.direction * -1
  else
    sort.label = label
    sort.direction = -1
  end
  sort.explicit = true
  state.sort = sort
end

M.order_by_created = function(state)
  set_sort(state, "Created")
  state.sort_field_provider = function(node)
    local stat = utils.get_stat(node)
    return stat.birthtime and stat.birthtime.sec or 0
  end
  require("neo-tree.sources.manager").refresh(state.name)
end

M.order_by_modified = function(state)
  set_sort(state, "Last Modified")
  state.sort_field_provider = function(node)
    local stat = utils.get_stat(node)
    return stat.mtime and stat.mtime.sec or 0
  end
  require("neo-tree.sources.manager").refresh(state.name)
end

M.order_by_name = function(state)
  set_sort(state, "Name")
  local config = require("neo-tree").config
  if config.sort_case_insensitive then
    state.sort_field_provider = function(node)
      return node.path:lower()
    end
  else
    state.sort_field_provider = function(node)
      return node.path
    end
  end
  require("neo-tree.sources.manager").refresh(state.name)
end

M.order_by_size = function(state)
  set_sort(state, "Size")
  state.sort_field_provider = function(node)
    local stat = utils.get_stat(node)
    return stat.size or 0
  end
  require("neo-tree.sources.manager").refresh(state.name)
end

M.order_by_type = function(state)
  set_sort(state, "Type")
  state.sort_field_provider = function(node)
    return node.ext or node.type
  end
  require("neo-tree.sources.manager").refresh(state.name)
end

M.order_by_git_status = function(state)
  set_sort(state, "Git Status")

  state.sort_field_provider = function(node)
    local status_code = git.find_existing_status_code(node.path)
    if not status_code then
      return ""
    end

    return type(status_code) == "table" and status_code[1] or status_code
  end

  require("neo-tree.sources.manager").refresh(state.name)
end

M.order_by_diagnostics = function(state)
  set_sort(state, "Diagnostics")

  state.sort_field_provider = function(node)
    local diag = state.diagnostics_lookup or {}
    local diagnostics = diag[node.path]
    if not diagnostics then
      return 0
    end
    if not diagnostics.severity_number then
      return 0
    end
    -- lower severity number means higher severity
    return 5 - diagnostics.severity_number
  end

  require("neo-tree.sources.manager").refresh(state.name)
end

M.show_debug_info = function(state)
  print(vim.inspect(state))
end

local default_filetime_format = "%Y-%m-%d %I:%M %p"
M.show_file_details = function(state)
  local node = state.tree:get_node()
  if not node or node.type == "message" then
    return
  end
  ---@cast node neotree.FileNode
  local stat = utils.get_stat(node)
  local left = {}
  local right = {}
  table.insert(left, "Name")
  table.insert(right, node.name)
  table.insert(left, "Path")
  table.insert(right, node.path)
  if node.link_to then
    table.insert(left, "Type")
    table.insert(right, "link")
    table.insert(left, "Target path")
    table.insert(right, node.link_to)
    if node.type ~= "link" then
      table.insert(left, "Target type")
      table.insert(right, node.type)
    end
  else
    table.insert(left, "Type")
    table.insert(right, node.type)
  end
  if stat.size then
    table.insert(left, "Size")
    table.insert(right, utils.human_size(stat.size))
    table.insert(left, "Created")
    local created_format = state.config.created_format or default_filetime_format
    table.insert(right, utils.date(created_format, stat.birthtime.sec))
    table.insert(left, "Modified")
    local modified_format = state.config.modified_format or default_filetime_format
    table.insert(right, utils.date(modified_format, stat.mtime.sec))
  end

  local status_code = git.find_existing_status_code(node.path)
  if status_code then
    table.insert(left, "Git code")
    table.insert(right, type(status_code) == "table" and status_code[1] or status_code)
  end

  local lines = {}
  local left_width = 0
  for i, v in ipairs(left) do
    left_width = math.max(#v, left_width)
  end
  local line_format = "%" .. (left_width + 1) .. "s: %s"
  for i, v in ipairs(left) do
    local line = string.format(line_format, v, right[i])
    table.insert(lines, line)
  end

  popups.alert("File Details", lines)
end

local save_previous_selection_to_undo = function(state)
  local copy = vim.deepcopy(state.selected)
  state.undostack[#state.undostack + 1] = function()
    state.selected = copy
    local count = 0
    for id in pairs(state.selected) do
      if state.tree:get_node(id) then
        count = count + 1
      end
    end
    log.at.info.format("Restored selection of %s nodes", count)
    renderer.redraw(state)
  end
end

---@param state neotree.StateWithTree
M.select = function(state)
  local node = state.tree:get_node()
  if not node then
    return
  end
  save_previous_selection_to_undo(state)
  state.selected[node.id] = not state.selected[node.id] or nil
  renderer.redraw(state)
end

---@type neotree.TreeCommandVisual
M.select_visual = function(state, selected_nodes)
  save_previous_selection_to_undo(state)
  local all_are_selected = true
  for _, node in ipairs(selected_nodes) do
    if not state.selected[node.id] then
      all_are_selected = false
      break
    end
  end

  local selected = not all_are_selected or nil
  for _, node in ipairs(selected_nodes) do
    state.selected[node.id] = selected
  end
  renderer.redraw(state)
end

M.clear_selection = function(state)
  save_previous_selection_to_undo(state)
  state.selected = {}
  log.info("Cleared selection")
  renderer.redraw(state)
end

---@type neotree.TreeCommandVisual
M.invert_selection = function(state)
  save_previous_selection_to_undo(state)

  for _, node in ipairs(renderer.get_all_visible_nodes(state.tree)) do
    state.selected[node.id] = not state.selected[node.id] or nil
  end
  renderer.redraw(state)
end

---@type neotree.TreeCommandVisual
M.invert_selection_visual = function(state, selected_nodes)
  save_previous_selection_to_undo(state)
  for _, node in ipairs(selected_nodes) do
    state.selected[node.id] = not state.selected[node.id] or nil
  end
  renderer.redraw(state)
end

---Pastes all items from the clipboard to the current directory.
---@param callback fun(node: NuiTree.Node?, destination: string) The callback to call when the command is done. Called with the parent node as the argument.
M.paste_from_clipboard = function(state, callback)
  local folder_node = get_folder_node(state)
  if not folder_node then
    return
  end
  local folder = folder_node:get_id()
  -- Convert to list so to make it easier to pop items from the stack.
  local clipboard_list = {}
  for _, item in pairs(state.clipboard) do
    table.insert(clipboard_list, item)
  end
  state.clipboard = {}
  events.fire_event(events.NEO_TREE_CLIPBOARD_CHANGED, { state = state })
  local handle_next_paste, paste_complete

  paste_complete = function(source, destination)
    if callback then
      local insert_as = require("neo-tree").config.window.insert_as
      -- open the folder so the user can see the new files
      local node = insert_as == "sibling" and state.tree:get_node() or state.tree:get_node(folder)
      if not node then
        log.warn("Could not find node for " .. folder)
      end
      callback(node, destination)
    end
    local next_item = table.remove(clipboard_list)
    if next_item then
      handle_next_paste(next_item)
    end
  end

  handle_next_paste = function(item)
    if item.action == "copy" then
      fs_actions.copy_node(
        item.node.path,
        folder .. utils.path_separator .. item.node.name,
        paste_complete,
        folder
      )
    elseif item.action == "cut" then
      -- unselect the file.
      state.selected[item.node.id] = nil
      fs_actions.move_node(
        item.node.path,
        folder .. utils.path_separator .. item.node.name,
        paste_complete,
        folder
      )
    end
  end

  local next_item = table.remove(clipboard_list)
  if next_item then
    handle_next_paste(next_item)
  end
end

M.clear_clipboard = function(state)
  state.clipboard = {}
  log.info("Cleared clipboard")
  events.fire_event(events.NEO_TREE_CLIPBOARD_CHANGED, {
    state = state,
  })
  renderer.redraw(state)
end

---Copies a node to a new location, using typed input.
---@param callback fun(parent_node: NuiTree.Node)
M.copy = function(state, callback)
  local node = state.tree:get_node()
  if not node or node.type == "message" then
    return
  end
  fs_actions.copy_node(node.path, nil, callback, get_input_root(state))
end

---Moves a node to a new location, using typed input.
---@param callback fun(parent_node: NuiTree.Node)
M.move = function(state, callback)
  local node = state.tree:get_node()
  if not node or node.type == "message" then
    return
  end
  fs_actions.move_node(node.path, nil, callback, get_input_root(state))
end

---combines provided functions into a single function that calls all the given functions with the args from the returned
---function
---@param ... function
local fn_chain = function(...)
  local fns = {}
  for i = 1, select("#", ...) do
    local fn = select(i, ...)
    if fn then
      fns[#fns + 1] = fn
    end
  end
  return function(...)
    for _, fn in ipairs(fns) do
      fn(...)
    end
  end
end

---@param state neotree.State
---@return function
local unselect_deleted_files_hook = function(state)
  return function()
    local uv = vim.uv or vim.loop
    for id in pairs(state.selected) do
      local file_exists = uv.fs_lstat(id)
      if not file_exists then
        -- was probably deleted.
        state.selected[id] = nil
      end
    end
  end
end
M.delete = function(state, callback)
  local node = state.tree:get_node()
  if not node then
    return
  end
  if node.type ~= "file" and node.type ~= "directory" then
    log.warn("The `delete` command can only be used on files and directories")
    return
  end
  if node:get_depth() == 1 then
    log.error(
      "Will not delete root node "
        .. node.path
        .. ", please back out of the current directory if you want to delete the root node."
    )
    return
  end

  callback = fn_chain(unselect_deleted_files_hook(state), callback)
  fs_actions.delete_node(node.path, callback)
end

---@param callback fun(path: string)
---@type neotree.TreeCommandVisual
M.delete_visual = function(state, selected_nodes, callback)
  local paths_to_delete = {}
  for _, node_to_delete in pairs(selected_nodes) do
    if node_to_delete:get_depth() == 1 then
      log.error(
        "Will not delete root node "
          .. node_to_delete.path
          .. ", please back out of the current directory if you want to delete the root node."
      )
      return
    end

    if node_to_delete.type == "file" or node_to_delete.type == "directory" then
      table.insert(paths_to_delete, node_to_delete.path)
    end
  end
  callback = fn_chain(unselect_deleted_files_hook(state), callback)
  fs_actions.delete_nodes(paths_to_delete, callback)
end

---@param callback fun(path: string)
M.trash = function(state, callback)
  local node = state.tree:get_node()
  if not node then
    return
  end
  if node.type ~= "file" and node.type ~= "directory" then
    log.warn("The `trash` command can only be used on files and directories")
    return
  end
  if node:get_depth() == 1 then
    log.error(
      "Will not trash root node "
        .. node.path
        .. ", please back out of the current directory if you want to trash the root node."
    )
    return
  end
  callback = fn_chain(unselect_deleted_files_hook(state), callback)
  fs_actions.trash_node(node.path, callback, state)
end

---@param callback fun(paths: string[])
---@type neotree.TreeCommandVisual
M.trash_visual = function(state, selected_nodes, callback)
  local paths_to_trash = {}
  for _, node_to_trash in pairs(selected_nodes) do
    if node_to_trash:get_depth() == 1 then
      log.error(
        "Will not trash root node "
          .. node_to_trash.path
          .. ", please back out of the current directory if you want to trash the root node."
      )
      return
    end

    if node_to_trash.type == "file" or node_to_trash.type == "directory" then
      table.insert(paths_to_trash, node_to_trash.path)
    end
  end
  callback = fn_chain(unselect_deleted_files_hook(state), callback)
  fs_actions.trash_nodes(paths_to_trash, callback, state)
end

M.restore_from_trash = function(state, callback)
  local node = state.tree:get_node()
  if not node then
    return
  end
  if node.type ~= "file" and node.type ~= "directory" then
    log.warn("The `restore_from_trash` command can only be used on files and directories")
    return
  end
  if node:get_depth() == 1 then
    log.error(
      "Will not restore root node "
        .. node.path
        .. ", please back out of the current directory if you want to restore the root node."
    )
    return
  end
  callback = fn_chain(unselect_deleted_files_hook(state), callback)
  fs_actions.restore_node_from_trash(node.path, callback)
end

---@param callback fun(paths: string[])
---@type neotree.TreeCommandVisual
M.restore_from_trash_visual = function(state, selected_nodes, callback)
  local paths_to_restore = {}
  for _, node_to_restore in pairs(selected_nodes) do
    if node_to_restore:get_depth() == 1 then
      log.error(
        "Will not restore root node "
          .. node_to_restore.path
          .. ", please back out of the current directory if you want to restore the root node."
      )
      return
    end

    if node_to_restore.type == "file" or node_to_restore.type == "directory" then
      table.insert(paths_to_restore, node_to_restore.path)
    end
  end
  callback = fn_chain(unselect_deleted_files_hook(state), callback)
  fs_actions.restore_nodes_from_trash(paths_to_restore, callback)
end

---@param state neotree.State
M.undo = function(state)
  local undoer = table.remove(state.undostack)
  if not undoer then
    log.error("Can't undo, undostack is empty")
    return
  end
  undoer()
end

M.preview = function(state)
  Preview.show(state)
end

M.revert_preview = function()
  Preview.hide()
end
--
-- Multi-purpose function to back out of whatever we are in
M.cancel = function(state)
  if Preview.is_active() then
    Preview.hide()
  else
    if state.current_position == "float" then
      renderer.close_all_floating_windows()
    end
  end
end

M.toggle_preview = function(state)
  Preview.toggle(state)
end

M.scroll_preview = function(state)
  Preview.scroll(state)
end

M.focus_preview = function(state)
  if Preview.is_active() then
    Preview.focus()
  else
    vim.api.nvim_win_call(state.winid, function()
      vim.api.nvim_feedkeys(state.fallback, "n", false)
    end)
  end
end

---Expands or collapses the current node.
---@param toggle_directory fun(node: NuiTree.Node)?
M.toggle_node = function(state, toggle_directory, node)
  local tree = state.tree
  node = node or tree:get_node()
  if not node or not utils.is_expandable(node) then
    return
  end
  if node.type == "directory" and toggle_directory then
    toggle_directory(node)
  elseif node:has_children() then
    local updated = false
    if node:is_expanded() then
      updated = node:collapse()
    else
      updated = node:expand()
    end
    if updated then
      renderer.redraw(state)
    end
  end
end

---Expands or collapses the current node.
M.toggle_directory = function(state, toggle_directory)
  local tree = state.tree
  local node = tree:get_node()
  if not node or node.type ~= "directory" then
    return
  end
  M.toggle_node(state, toggle_directory)
end

---Open node under cursor
---@param open_cmd string The vim command to use to open the file
---@param toggle_directory function The function to call to toggle a directory open/closed
local open_with_cmd = function(state, open_cmd, toggle_directory, open_file)
  local tree = state.tree
  local success, node = pcall(tree.get_node, tree)
  if not (success and node) then
    log.debug("Could not get node.")
    return
  end

  local config = state.config or {}
  if node.type == "file" and config.no_expand_file ~= nil then
    log.warn("`no_expand_file` options is deprecated, move to `expand_nested_files` (OPPOSITE)")
    config.expand_nested_files = not config.no_expand_file
  end

  local should_expand_file = config.expand_nested_files and not node:is_expanded()
  if utils.is_expandable(node) and (node.type ~= "file" or should_expand_file) then
    M.toggle_node(state, toggle_directory, node)
    return
  end

  M.revert_preview()
  local path = node.path or node:get_id()
  local bufnr = node.extra and node.extra.bufnr
  if node.type == "terminal" then
    path = node:get_id()
  end
  open_file = type(open_file) == "function" and open_file or utils.open_file
  open_file(state, path, open_cmd, bufnr)
  local extra = node.extra or {}
  local pos = extra.position or extra.end_position
  if pos ~= nil then
    vim.api.nvim_win_set_cursor(0, { (pos[1] or 0) + 1, pos[2] or 0 })
    vim.api.nvim_win_call(0, function()
      vim.cmd("normal! zvzz") -- expand folds and center cursor
    end)
  end
end

---Open file or directory in the closest window
---@param toggle_directory function The function to call to toggle a directory
---open/closed
M.open = function(state, toggle_directory)
  open_with_cmd(state, "e", toggle_directory)
end

---Open file or directory in a split of the closest window
---@param toggle_directory function The function to call to toggle a directory
---open/closed
M.open_split = function(state, toggle_directory)
  open_with_cmd(state, "split", toggle_directory)
end

---Open file or directory in a vertical split of the closest window
---@param toggle_directory function The function to call to toggle a directory
---open/closed
M.open_vsplit = function(state, toggle_directory)
  open_with_cmd(state, "vsplit", toggle_directory)
end

---Open file or directory in a right below vertical split of the closest window
---@param toggle_directory function The function to call to toggle a directory
---open/closed
M.open_rightbelow_vs = function(state, toggle_directory)
  open_with_cmd(state, "rightbelow vs", toggle_directory)
end

---Open file or directory in a left above vertical split of the closest window
---@param toggle_directory function The function to call to toggle a directory
---open/closed
M.open_leftabove_vs = function(state, toggle_directory)
  open_with_cmd(state, "leftabove vs", toggle_directory)
end

---Open file or directory in a new tab
---@param toggle_directory function The function to call to toggle a directory
---open/closed
M.open_tabnew = function(state, toggle_directory)
  open_with_cmd(state, "tabnew", toggle_directory)
end

---Open file or directory or focus it if a buffer already exists with it
---@param toggle_directory function The function to call to toggle a directory
---open/closed
M.open_drop = function(state, toggle_directory)
  open_with_cmd(state, "drop", toggle_directory)
end

---Open file or directory in new tab or focus it if a buffer already exists with it
---@param toggle_directory function The function to call to toggle a directory
---open/closed
M.open_tab_drop = function(state, toggle_directory)
  open_with_cmd(state, "tab drop", toggle_directory)
end

M.rename = function(state, callback)
  local tree = state.tree
  local node = tree:get_node()
  if not node or node.type == "message" then
    return
  end
  fs_actions.rename_node(node.path, callback)
end

M.rename_basename = function(state, callback)
  local tree = state.tree
  local node = tree:get_node()
  if not node or node.type == "message" then
    return
  end
  fs_actions.rename_node_basename(node.path, callback)
end

---Marks potential windows with letters and will open the give node in the picked window.
---@param state neotree.State
---@param path string The path to open
---@param cmd string Command that is used to perform action on picked window
local use_window_picker = function(state, path, cmd)
  local success, picker = pcall(require, "window-picker")
  if not success then
    print(
      "You'll need to install window-picker to use this command: https://github.com/s1n7ax/nvim-window-picker"
    )
    return
  end
  local event_result = events.fire_event(events.FILE_OPEN_REQUESTED, {
    state = state,
    path = path,
    open_cmd = cmd,
  }) or {}
  if event_result.handled then
    events.fire_event(events.FILE_OPENED, path)
    return
  end
  local picked_window_id = picker.pick_window({})
  if picked_window_id then
    vim.api.nvim_set_current_win(picked_window_id)
    ---@diagnostic disable-next-line: param-type-mismatch
    local result, err = pcall(vim.cmd, cmd .. " " .. vim.fn.fnameescape(path))
    if result or err == "Vim(edit):E325: ATTENTION" then
      -- fixes #321
      vim.bo[0].buflisted = true
      events.fire_event(events.FILE_OPENED, path)
    else
      log.error("Error opening file:", err)
    end
  end
end

---Marks potential windows with letters and will open the give node in the picked window.
M.open_with_window_picker = function(state, toggle_directory)
  open_with_cmd(state, "edit", toggle_directory, use_window_picker)
end

---Marks potential windows with letters and will open the give node in a split next to the picked window.
M.split_with_window_picker = function(state, toggle_directory)
  open_with_cmd(state, "split", toggle_directory, use_window_picker)
end

---Marks potential windows with letters and will open the give node in a vertical split next to the picked window.
M.vsplit_with_window_picker = function(state, toggle_directory)
  open_with_cmd(state, "vsplit", toggle_directory, use_window_picker)
end

-- Jump to any node by two characters.
---@param state neotree.sources.filesystem.StateWithTree
M.quick_jump = function(state, toggle_directory)
  local nodes = renderer.get_all_visible_nodes(state.tree)
  local quick_jump_utils = require("neo-tree.sources.common.utils.quick-jump")

  local jump_labels = state.config.jump_labels
  local node2key = quick_jump_utils.assign_hotkeys(nodes, jump_labels)
  local is_document_symbols = state.name == "document_symbols"
  local icon = is_document_symbols and state.components.kind_icon or state.components.icon

  -- Recover all icons.
  local recover = function()
    if is_document_symbols then
      state.components.kind_icon = icon
    else
      state.components.icon = icon
    end
    renderer.redraw(state)
  end

  -- render hotkeys
  local icon_from_map = function(map)
    return function(config, n, s)
      local key = map[n]
      if key ~= nil then
        return {
          text = key,
          highlight = "NeoTreeFileIcon",
        }
      end
      return icon(config, n, s)
    end
  end

  local redraw_jump_icons = function()
    if is_document_symbols then
      ---@diagnostic disable-next-line: assign-type-mismatch
      state.components.kind_icon = icon_from_map(node2key)
    else
      ---@diagnostic disable-next-line: assign-type-mismatch
      state.components.icon = icon_from_map(node2key)
    end
    renderer.redraw(state)
    vim.cmd("redraw")
  end

  redraw_jump_icons()

  local depth = 1
  while true do
    local ok, key = pcall(vim.fn.getchar)
    if not ok or type(key) ~= "number" then
      break
    end

    local ch = vim.fn.nr2char(key)
    if not ch:match("[A-Za-z]") then
      break
    end

    local candidate = quick_jump_utils.get_candidate(node2key, ch, depth)
    local n = vim.tbl_count(candidate)
    if n == 0 then
      log.info("Exiting jump mode as no candidates were found for the given key")
      break
    end

    if n > 1 or depth == 1 then
      node2key = candidate
      depth = depth + 1
      redraw_jump_icons()
    else
      local target_node = assert(next(candidate), "expected 1 candidate but got none")

      assert(
        renderer.focus_node(state, target_node:get_id()),
        ("Could not focus node %s for quick_jump"):format(target_node.id)
      )
      local on_jump = state.config.on_jump
      if type(on_jump) == "function" then
        on_jump(state, target_node)
      elseif on_jump == "open_or_toggle" then
        open_with_cmd(state, "e", toggle_directory)
      end
      break
    end
  end

  recover()
end

M.show_help = function(state)
  local title = state.config and state.config.title or nil
  local prefix_key = state.config and state.config.prefix_key or nil
  local sorter = state.config and state.config.sorter or nil
  help.show(state, title, prefix_key, sorter)
end

return M
