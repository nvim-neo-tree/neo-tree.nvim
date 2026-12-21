local u = require("tests.utils")

describe("Floating preview", function()
  local fixture
  local preview

  before_each(function()
    vim.o.columns = 160
    vim.o.lines = 40
    vim.cmd("40vsplit")
    require("neo-tree").ensure_config()
    preview = require("neo-tree.sources.common.preview")
    fixture = vim.fn.tempname()
    vim.fn.mkdir(fixture .. "/subdir", "p")
  end)

  after_each(function()
    if preview then
      preview.hide()
    end
    if fixture then
      vim.fn.delete(fixture, "rf")
    end
    u.clear_environment()
  end)

  local function make_state(node)
    return {
      name = "filesystem",
      winid = vim.api.nvim_get_current_win(),
      current_position = "left",
      config = {
        use_float = true,
        use_image_nvim = false,
        use_snacks_image = false,
      },
      tree = {
        get_node = function()
          return node
        end,
      },
    }
  end

  local function find_preview_win()
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      local ok, val = pcall(vim.api.nvim_win_get_var, win, "neo_tree_preview")
      if ok and val == 1 then
        return win
      end
    end
    return nil
  end

  it("reads unloaded files from disk without bufadd, bufload, or BufReadPost", function()
    local path = fixture .. "/Sample.java"
    vim.fn.writefile({ "public class Sample {", "  int x = 1;", "}" }, path)

    local buf_reads = 0
    local grp = vim.api.nvim_create_augroup("test_preview_no_bufload", { clear = true })
    vim.api.nvim_create_autocmd("BufReadPost", {
      group = grp,
      callback = function()
        buf_reads = buf_reads + 1
      end,
    })

    preview.show(make_state({
      type = "file",
      path = path,
      get_id = function()
        return path
      end,
    }))

    local pwin = find_preview_win()
    assert.is_not_nil(pwin)
    local pbuf = vim.api.nvim_win_get_buf(pwin)
    assert.are.same(
      { "public class Sample {", "  int x = 1;", "}" },
      vim.api.nvim_buf_get_lines(pbuf, 0, -1, false)
    )
    assert.are.equal(-1, vim.fn.bufnr(path))
    assert.are.equal(0, buf_reads)

    vim.api.nvim_del_augroup_by_id(grp)
  end)

  it("clears the float on directories without creating a directory buffer", function()
    local file_path = fixture .. "/a.txt"
    local dir_path = fixture .. "/subdir"
    vim.fn.writefile({ "hello" }, file_path)

    preview.show(make_state({
      type = "file",
      path = file_path,
      get_id = function()
        return file_path
      end,
    }))
    preview.show(make_state({
      type = "directory",
      path = dir_path,
      get_id = function()
        return dir_path
      end,
    }))

    local pwin = find_preview_win()
    assert.is_not_nil(pwin)
    local pbuf = vim.api.nvim_win_get_buf(pwin)
    assert.are.same({ "" }, vim.api.nvim_buf_get_lines(pbuf, 0, -1, false))
    assert.are.equal(-1, vim.fn.bufnr(dir_path))
  end)

  it("reuses already-loaded buffers so unsaved edits are previewed", function()
    local path = fixture .. "/Loaded.java"
    vim.fn.writefile({ "public class Loaded {}" }, path)
    local lbuf = vim.fn.bufadd(path)
    vim.fn.bufload(lbuf)
    vim.api.nvim_buf_set_lines(lbuf, 0, -1, false, { "public class Loaded { /* unsaved */ }" })

    preview.show(make_state({
      type = "file",
      path = path,
      get_id = function()
        return path
      end,
    }))

    local pwin = find_preview_win()
    assert.is_not_nil(pwin)
    local pbuf = vim.api.nvim_win_get_buf(pwin)
    assert.are.same(
      { "public class Loaded { /* unsaved */ }" },
      vim.api.nvim_buf_get_lines(pbuf, 0, -1, false)
    )

    vim.api.nvim_buf_delete(lbuf, { force = true })
  end)
end)
