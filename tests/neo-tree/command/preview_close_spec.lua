local u = require("tests.utils")
local preview = require("neo-tree.sources.common.preview")

describe("Closing Neo-tree with q", function()
  local test = u.fs.init_test({
    items = {
      { name = "first.txt", type = "file" },
      { name = "second.txt", type = "file" },
    },
  })

  before_each(test.setup)

  after_each(function()
    preview.hide()
    u.clear_environment()
    test.teardown()
  end)

  for _, use_float in ipairs({ true, false }) do
    it("closes the " .. (use_float and "floating" or "in-window") .. " preview first", function()
      require("neo-tree").setup({
        window = {
          mappings = {
            ["P"] = {
              "toggle_preview",
              config = { use_float = use_float, use_image_nvim = false, use_snacks_image = false },
            },
          },
        },
      })
      local first = test.fs_tree.lookup["./first.txt"].abspath
      local second = test.fs_tree.lookup["./second.txt"].abspath
      u.editfile(first)
      local file_winid = vim.api.nvim_get_current_win()
      local original_bufnr = vim.api.nvim_get_current_buf()

      vim.cmd("Neotree reveal_file=" .. vim.fn.fnameescape(second))
      u.wait_for_neo_tree({ interval = 100, timeout = 500 })
      local tree_winid = vim.api.nvim_get_current_win()

      local window_count = #vim.api.nvim_tabpage_list_wins(0)
      u.feedkeys("P")
      u.wait_for(function()
        return preview.is_active()
      end)
      if use_float then
        assert.is_true(#vim.api.nvim_tabpage_list_wins(0) > window_count)
      else
        u.eq(second, vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(file_winid)))
      end

      u.feedkeys("q")
      assert.is_true(vim.api.nvim_win_is_valid(tree_winid))
      assert.is_falsy(preview.is_active())
      u.eq(window_count, #vim.api.nvim_tabpage_list_wins(0))
      u.eq(tree_winid, vim.api.nvim_get_current_win())
      u.eq(original_bufnr, vim.api.nvim_win_get_buf(file_winid))

      u.feedkeys("q")
      u.wait_for(function()
        return not vim.api.nvim_win_is_valid(tree_winid)
      end)
    end)
  end
end)
