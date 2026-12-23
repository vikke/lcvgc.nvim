-- 補完候補の自動表示の headless E2E テスト。
-- 実デーモンと実際の nvim-cmp を使い、別プロセスの nvim にキーを 1 つずつ入力して、
-- 候補が待たされずに出ることを検証する。
--
-- Headless E2E test for the automatic completion popup. Types keys one by one into
-- another nvim process, with a real daemon and the real nvim-cmp, and checks that the
-- candidates appear without a delay.
--
-- 実行 / Run:
--   LCVGC_BIN=/path/to/lcvgc CMP_DIR=/path/to/nvim-cmp \
--     nvim --headless -u NONE +"luafile tests/e2e/completion_popup_e2e.lua"
-- LCVGC_BIN の既定は PATH 上の `lcvgc`、CMP_DIR の既定は lazy.nvim の導入先。
-- どちらかが見つからなければ SKIP（exit 0）。lcvgc は 1.3.1 以降が必要。
-- LCVGC_BIN defaults to `lcvgc` on PATH and CMP_DIR to the lazy.nvim location; the
-- test is SKIPPED (exit 0) if either is missing. Requires lcvgc 1.3.1 or later.

--- デーモンのバイナリパス / daemon binary path
local bin = os.getenv('LCVGC_BIN') or 'lcvgc'
--- nvim-cmp の場所 / nvim-cmp location
local cmp_dir = os.getenv('CMP_DIR') or (vim.fn.stdpath('data') .. '/lazy/nvim-cmp')
if vim.fn.executable(bin) ~= 1 or vim.fn.isdirectory(cmp_dir) ~= 1 then
  print('SKIP: lcvgc (' .. bin .. ') or nvim-cmp (' .. cmp_dir .. ') not found')
  vim.cmd('qall!')
  return
end

--- テスト用ポート（既定 5555 と衝突させない）/ test port (avoid default 5555)
local port = tonumber(os.getenv('LCVGC_E2E_PORT') or '') or 15935
--- 候補が出るまでの上限（ミリ秒）。nvim-cmp が応答のないソースを待つ 500ms より短くする。
--- Time limit for the popup in ms; shorter than the 500 ms nvim-cmp waits for a source
--- that does not answer.
local LIMIT_MS = 250

local daemon = vim.fn.jobstart({ bin, '--port', tostring(port), '--log-level', 'error' })
local child = vim.fn.jobstart(
  { vim.v.progpath, '--embed', '--headless', '-u', 'NONE', '-i', 'NONE', '-n' },
  { rpc = true }
)

local failures = 0
--- 検証結果を記録する / record the result of a check
--- @param name string 検証名 / check name
--- @param ok boolean 成否 / result
--- @param detail string|nil 失敗時の補足 / detail on failure
local function check(name, ok, detail)
  print(('  %s - %s%s'):format(ok and 'ok' or 'FAIL', name, (not ok and detail) and ('  (' .. detail .. ')') or ''))
  if not ok then
    failures = failures + 1
  end
end

--- 終了処理 / teardown
local function finish()
  vim.fn.jobstop(child)
  vim.fn.jobstop(daemon)
  print(failures == 0 and '\nE2E: all checks passed' or ('\nE2E: ' .. failures .. ' check(s) failed'))
  vim.cmd(failures == 0 and 'qall!' or 'cquit 1')
end

--- 子プロセスの nvim で Lua を実行する / run Lua in the child nvim
--- @param code string Lua コード / Lua code
--- @return any 戻り値 / return value
local function lua(code, ...)
  return vim.rpcrequest(child, 'nvim_exec_lua', code, { ... })
end

lua([[
  local cmp_dir, root = ...
  vim.opt.rtp:prepend(cmp_dir)
  vim.opt.rtp:prepend(root)
  vim.notify = function() end
  vim.cmd('runtime! plugin/cmp.lua')
  require('lcvgc.cmp_source').setup()
]], cmp_dir, vim.fn.getcwd())
local connected = vim.wait(5000, function()
  return lua([[
    local ok, res = pcall(require('lcvgc.connection').connect, ..., function() end)
    return ok and res
  ]], port)
end, 100)
check('connected to daemon', connected)
if not connected then
  finish()
  return
end

--- 新しいバッファに 1 文字ずつ入力し、候補が出るまでの時間を測る
--- Type into a new buffer key by key and measure the time until the popup appears
--- @param text string 入力する文字列（\n は改行）/ text to type (\n is a line break)
--- @param gap number キーの間隔（ミリ秒）/ interval between keys in ms
--- @return string[] labels 表示された候補 / shown candidates
--- @return number elapsed 最後のキーから表示までの時間（ミリ秒）/ ms from the last key
local function type_and_wait(text, gap)
  vim.rpcrequest(child, 'nvim_input', '<Esc>')
  vim.wait(80)
  lua([[vim.cmd('enew!'); vim.bo.filetype = 'cvg']])
  vim.rpcrequest(child, 'nvim_input', 'i')
  vim.wait(80)
  for i = 1, #text do
    if i > 1 then
      vim.wait(gap)
    end
    local ch = text:sub(i, i)
    vim.rpcrequest(child, 'nvim_input', ch == '\n' and '<CR>' or ch)
  end
  local start = vim.uv.hrtime()
  local labels = {}
  vim.wait(1000, function()
    labels = lua([[
      local cmp = require('cmp')
      if not cmp.visible() then return {} end
      return vim.tbl_map(function(e) return e:get_completion_item().label end, cmp.get_entries())
    ]])
    return #labels > 0
  end, 10)
  return labels, (vim.uv.hrtime() - start) / 1e6
end

local cases = {
  { name = 'kit instrument', text = 'kit k {\ndevice d\nbd { ch', expected = 'channel' },
  { name = 'instrument', text = 'instrument i {\nch', expected = 'channel' },
}
for _, case in ipairs(cases) do
  for _, gap in ipairs({ 40, 100 }) do
    local labels, elapsed = type_and_wait(case.text, gap)
    check(
      ('%s, %dms between keys: shown within %dms'):format(case.name, gap, LIMIT_MS),
      vim.deep_equal(labels, { case.expected }) and elapsed < LIMIT_MS,
      ('labels=%s, %.0fms'):format(table.concat(labels, ','), elapsed)
    )
  end
end

finish()
