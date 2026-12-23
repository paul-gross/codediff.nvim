-- Every selection in a committed multi-repo session must diff the entry's own
-- base..target: the first file on open, the current file after a refresh, and a file
-- whose relative path another repo has too.

local helpers = require("tests.helpers")
local codediff = require("codediff")
local config = require("codediff.config")
local lifecycle = require("codediff.ui.lifecycle")
local refresh_mod = require("codediff.ui.explorer.refresh")
local render_mod = require("codediff.ui.explorer.render")

local FILE = "src/a.txt"

--- Build a repo whose base, target and working tree each hold different text.
-- @param change: "modified" (default), "added" or "deleted", from base to target
-- @return repo handle, spec for diff_repos, { base, target, working } texts
local function make_repo(name, change)
  local repo = helpers.create_temp_git_repo()
  local texts = { base = name .. " base", target = name .. " target", working = name .. " working" }

  repo.write_file(change == "added" and "other.txt" or FILE, { texts.base })
  repo.git("add .")
  repo.git("commit -m base")
  local base = vim.trim(repo.git("rev-parse HEAD"))

  if change == "deleted" then
    repo.git("rm -q " .. FILE)
  else
    repo.write_file(FILE, { texts.target })
  end
  repo.git("add .")
  repo.git("commit -m target")
  local target = vim.trim(repo.git("rev-parse HEAD"))

  repo.write_file(FILE, { texts.working })

  return repo, { root = repo.dir, base = base, target = target, label = name }, texts
end

--- The text on both sides of the current tab's diff.
local function shown()
  local orig_buf, mod_buf = lifecycle.get_buffers(vim.api.nvim_get_current_tabpage())
  return { helpers.get_buffer_content(orig_buf), helpers.get_buffer_content(mod_buf) }
end

--- Wait for both sides to show the expected text, and assert that they do.
local function assert_shows(original, modified)
  vim.wait(10000, function()
    return vim.deep_equal({ original, modified }, shown())
  end, 50)
  assert.same({ original, modified }, shown())
end

describe("committed multi-repo session: file selection", function()
  local repos

  --- Open the session of `names`' repos; returns their texts by position.
  -- @param changes: by name, the repos whose change is not a modification
  local function open(names, changes)
    local specs, texts = {}, {}
    for i, name in ipairs(names) do
      repos[i], specs[i], texts[i] = make_repo(name, (changes or {})[name])
    end
    local home = vim.api.nvim_get_current_tabpage()
    codediff.diff_repos(specs)
    local opened = vim.wait(10000, function()
      return vim.api.nvim_get_current_tabpage() ~= home
    end, 50)
    assert.is_true(opened, "the session should open in a new tab")
    -- The first file is selected on a later tick: wait for its diff, whatever it holds.
    assert.is_true(helpers.wait_for_session_ready(vim.api.nvim_get_current_tabpage()), "the first file should be shown")
    return texts
  end

  before_each(function()
    helpers.ensure_plugin_loaded()
    codediff.setup({})
    repos = {}
  end)

  after_each(function()
    helpers.close_extra_tabs()
    for _, repo in ipairs(repos) do
      repo.cleanup()
    end
  end)

  it("opens the first file of one repository as base against target", function()
    local texts = open({ "one" })
    assert_shows(texts[1].base, texts[1].target)
  end)

  it("opens the first file of several repositories as base against target", function()
    local texts = open({ "one", "two" })
    assert_shows(texts[1].base, texts[1].target)

    codediff.next_file()
    assert_shows(texts[2].base, texts[2].target)
  end)

  for _, layout in ipairs({ "side-by-side", "inline" }) do
    for _, change in ipairs({ "added", "deleted" }) do
      it(("shows a modified file again after another repo's %s file at the same path, %s"):format(change, layout), function()
        codediff.setup({ diff = { layout = layout } })
        local texts = open({ "one", "two" }, { two = change })
        assert_shows(texts[1].base, texts[1].target)

        codediff.next_file()
        assert_shows(change == "deleted" and texts[2].base or "", change == "added" and texts[2].target or "")

        codediff.prev_file()
        assert_shows(texts[1].base, texts[1].target)
      end)
    end

    it("does not stage the hunk of a file deleted between two commits, " .. layout, function()
      codediff.setup({ diff = { layout = layout } })
      local texts = open({ "one" }, { one = "deleted" })
      assert_shows(texts[1].base, "")
      -- The index holds the base's file, so a patch of the deletion would apply.
      local repo = repos[1]
      repo.git("reset -q HEAD~1")

      local orig_buf, mod_buf = lifecycle.get_buffers(vim.api.nvim_get_current_tabpage())
      local win = vim.fn.bufwinid(orig_buf)
      vim.api.nvim_set_current_win(win ~= -1 and win or vim.fn.bufwinid(mod_buf))
      local staged = vim.fn.maparg(config.options.keymaps.view.stage_hunk, "n", false, true)
      staged.callback()

      vim.wait(500)
      assert.equals("", vim.trim((repo.git("diff --cached --name-status"))))
    end)
  end

  it("opens another repo's file at the same path when the cursor moves to it", function()
    codediff.setup({ explorer = { auto_open_on_cursor = true } })
    local texts = open({ "one", "two" })
    assert_shows(texts[1].base, texts[1].target)

    local explorer = lifecycle.get_explorer(vim.api.nvim_get_current_tabpage())
    vim.api.nvim_set_current_win(explorer.winid)
    vim.fn.maparg("j", "n", false, true).callback()
    assert_shows(texts[2].base, texts[2].target)
  end)

  it("keeps base against target when the file is drawn again after a refresh", function()
    local texts = open({ "one", "two" })
    codediff.next_file()
    assert_shows(texts[2].base, texts[2].target)

    local explorer = lifecycle.get_explorer(vim.api.nvim_get_current_tabpage())
    local before = explorer.status_result
    refresh_mod.refresh(explorer)
    local refreshed = vim.wait(10000, function()
      return explorer.status_result ~= before
    end, 50)
    assert.is_true(refreshed, "the refresh should replace the status result")

    -- The refresh replaces the remembered selection, which a redraw replays.
    assert.is_true(render_mod.rerender_current(explorer))
    -- Let a wrong redraw arrive before checking.
    vim.wait(500)
    assert_shows(texts[2].base, texts[2].target)
  end)
end)
