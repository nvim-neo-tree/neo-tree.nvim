pcall(require, "luacov")

local u = require("tests.utils")
local verify = require("tests.utils.verify")

local run_focus_command = function(command, expected_tree_node)
  local winid = vim.api.nvim_get_current_win()

  vim.cmd(command)
  u.wait_for_neo_tree({ interval = 100, timeout = 500 })
  verify.window_handle_is_not(winid)
  verify.buf_name_endswith("neo-tree filesystem [1]")
  if expected_tree_node then
    verify.filesystem_tree_node_is(expected_tree_node)
  end
end

local run_show_command = function(command, expected_tree_node)
  local starting_winid = vim.api.nvim_get_current_win()
  local starting_bufname = vim.api.nvim_buf_get_name(0)
  local expected_num_windows = #vim.api.nvim_list_wins() + 1

  vim.cmd(command)
  verify.eventually(function()
    if #vim.api.nvim_list_wins() ~= expected_num_windows then
      return false
    end
    if vim.api.nvim_get_current_win() ~= starting_winid then
      return false
    end
    if vim.api.nvim_buf_get_name(0) ~= starting_bufname then
      return false
    end
    if expected_tree_node then
      verify.filesystem_tree_node_is(expected_tree_node)
    end
    return true
  end, "Expected to see a new window without focusing it.")
end

local run_close_command = function(command)
  vim.cmd(command)
  u.wait_for(function()
    local wins = vim.api.nvim_tabpage_list_wins(0)
    local neotree_open = false
    for i, winid in ipairs(wins) do
      local buf = vim.api.nvim_win_get_buf(winid)
      if vim.bo[buf].filetype == "neo-tree" then
        neotree_open = true
      end
    end
    return not neotree_open
  end, { interval = 100, timeout = 500, timeout_message = "Neo-tree didn't close" })
end

describe("Command", function()
  local test = u.fs.init_test({
    items = {
      {
        name = "foo",
        type = "dir",
        items = {
          {
            name = "bar",
            type = "dir",
            items = {
              { name = "baz1.txt", type = "file" },
              { name = "baz2.txt", type = "file", id = "deepfile2" },
            },
          },
          { name = "foofile1.txt", type = "file" },
        },
      },
      { name = "topfile1.txt", type = "file", id = "topfile1" },
    },
  })

  test.setup()

  local fs_tree = test.fs_tree

  after_each(function()
    u.clear_environment()
  end)

  it("fires one pair of close events for each tree position", function()
    local events = require("neo-tree.events")
    local seen = {}
    local handlers = {}
    for _, event in ipairs({
      events.NEO_TREE_WINDOW_BEFORE_CLOSE,
      events.NEO_TREE_WINDOW_AFTER_CLOSE,
    }) do
      local handler = {
        event = event,
        handler = function(args)
          table.insert(seen, { event, args.position, args.winid })
        end,
      }
      events.subscribe(handler)
      table.insert(handlers, handler)
    end

    local expected = {}
    for _, position in ipairs({ "left", "current", "float" }) do
      vim.cmd("Neotree " .. position)
      u.wait_for_neo_tree()
      local winid = vim.api.nvim_get_current_win()
      table.insert(expected, { events.NEO_TREE_WINDOW_BEFORE_CLOSE, position, winid })
      table.insert(expected, { events.NEO_TREE_WINDOW_AFTER_CLOSE, position, winid })
      u.feedkeys("q")
    end

    for _, handler in ipairs(handlers) do
      events.unsubscribe(handler)
    end
    u.eq(expected, seen)
  end)

  describe("with reveal:", function()
    it("`:Neotree float reveal` should reveal the current file in the floating window", function()
      local cmd = "Neotree float reveal"
      local testfile = fs_tree.lookup["./foo/bar/baz1.txt"].abspath
      u.editfile(testfile)
      run_focus_command(cmd, testfile)
    end)

    it("`:Neotree reveal toggle` should toggle the reveal-state of the tree", function()
      local cmd = "Neotree reveal toggle"
      local testfile = fs_tree.lookup["./foo/foofile1.txt"].abspath
      u.editfile(testfile)

      -- toggle OPEN
      run_focus_command(cmd, testfile)
      local tree_winid = vim.api.nvim_get_current_win()

      -- toggle CLOSE
      run_close_command(cmd)
      verify.window_handle_is_not(tree_winid)
      verify.buf_name_is(testfile)

      -- toggle OPEN with a different file
      testfile = fs_tree.lookup["./foo/bar/baz1.txt"].abspath
      u.editfile(testfile)
      run_focus_command(cmd, testfile)
    end)

    it(
      "`:Neotree float reveal toggle` should toggle the reveal-state of the floating window",
      function()
        local cmd = "Neotree float reveal toggle"
        local testfile = fs_tree.lookup["./foo/foofile1.txt"].abspath
        u.editfile(testfile)

        -- toggle OPEN
        run_focus_command(cmd, testfile)
        local tree_winid = vim.api.nvim_get_current_win()

        -- toggle CLOSE
        run_close_command("Neotree float reveal toggle")
        verify.window_handle_is_not(tree_winid)
        verify.buf_name_is(testfile)

        -- toggle OPEN
        testfile = fs_tree.lookup["./foo/bar/baz2.txt"].abspath
        u.editfile(testfile)
        run_focus_command(cmd, testfile)
      end
    )

    it("`:Neotree reveal` should reveal the current file in the sidebar", function()
      local cmd = "Neotree reveal"
      local testfile = fs_tree.lookup["topfile1"].abspath
      u.editfile(testfile)
      run_focus_command(cmd, testfile)
    end)

    it("`:Neotree reveal` should also reveal properly when cursormoved triggers", function()
      local testfile = fs_tree.lookup["./foo/bar/baz2.txt"].abspath
      u.editfile(testfile)
      require("neo-tree.command").execute({
        toggle = true,
        reveal = true,
        reveal_force_cwd = true,
      })

      -- It seems like in headless mode, CursorMoved is not emitted.
      vim.api.nvim_exec_autocmds("CursorMoved", {})
      verify.filesystem_tree_node_is(testfile)

      -- toggle on and off
      require("neo-tree.command").execute({
        toggle = true,
      })
      require("neo-tree.command").execute({
        toggle = true,
      })
      verify.filesystem_tree_node_is(testfile)
    end)
  end)

  for _, follow_current_file in ipairs({ true, false }) do
    require("neo-tree").setup({
      filesystem = {
        follow_current_file = {
          enabled = follow_current_file,
        },
      },
    })

    describe(string.format("w/ follow_current_file.enabled=%s", follow_current_file), function()
      describe("with show  :", function()
        it("`:Neotree show` should show the window without focusing", function()
          local cmd = "Neotree show"
          local testfile = fs_tree.lookup["topfile1"].abspath
          u.editfile(testfile)
          run_show_command(cmd)
        end)

        it("`:Neotree show toggle` should retain the focused node on next show", function()
          local cmd = "Neotree show toggle"
          local topfile = fs_tree.lookup["topfile1"].abspath
          local baz = fs_tree.lookup["./foo/bar/baz1.txt"].abspath

          -- focus a sub node to see if state is retained
          u.editfile(baz)
          run_focus_command(":Neotree reveal", baz)
          local expected_tree_node = baz

          verify.after(500, function()
            -- toggle CLOSE
            run_close_command(cmd)

            -- toggle OPEN
            u.editfile(topfile)
            if follow_current_file then
              expected_tree_node = topfile
            end
            run_show_command(cmd, expected_tree_node)
            return true
          end)
        end)

        if vim.fn.has("nvim-0.10") == 1 then
          it("`:Neotree show` should not trigger WinLeave on the current window", function()
            local testfile = fs_tree.lookup["topfile1"].abspath
            u.editfile(testfile)
            local win_leave_fired = false
            local augroup = vim.api.nvim_create_augroup("test_winleave", { clear = true })
            vim.api.nvim_create_autocmd("WinLeave", {
              group = augroup,
              callback = function()
                win_leave_fired = true
              end,
            })
            run_show_command("Neotree show")
            verify.after(500, function()
              vim.api.nvim_del_augroup_by_id(augroup)
              assert(not win_leave_fired, "WinLeave should not fire during action=show")
              return true
            end)
          end)
        end

        it("`:Neotree show` should not prevent subsequent focus commands from working", function()
          local testfile = fs_tree.lookup["topfile1"].abspath
          u.editfile(testfile)
          run_show_command("Neotree show")
          verify.after(200, function()
            run_focus_command("Neotree focus")
            return true
          end)
        end)
      end)

      describe("with focus :", function()
        it("`:Neotree focus` should show the window and focus it", function()
          local cmd = "Neotree focus"
          local testfile = fs_tree.lookup["topfile1"].abspath
          u.editfile(testfile)
          run_focus_command(cmd)
        end)

        it("`:Neotree focus toggle` should retain the focused node on next focus", function()
          local cmd = "Neotree focus toggle"
          local topfile = fs_tree.lookup["topfile1"].abspath
          local baz = fs_tree.lookup["./foo/bar/baz1.txt"].abspath

          -- focus a sub node to see if state is retained
          u.editfile(baz)
          run_focus_command("Neotree reveal", baz)
          local expected_tree_node = baz
          -- toggle CLOSE
          run_close_command(cmd)

          verify.after(500, function()
            -- toggle OPEN
            u.editfile(topfile)
            if follow_current_file then
              expected_tree_node = topfile
            end
            run_focus_command(cmd, expected_tree_node)
            return true
          end)
        end)
      end)
    end)
  end

  test.teardown()
end)
