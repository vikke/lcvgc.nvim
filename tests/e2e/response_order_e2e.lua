-- 要求と応答の対応の headless E2E テスト。
-- 実デーモン（lcvgc 1.3.1 以降）に続けて要求を送り、応答が正しい要求に渡ることを検証する。
--
-- Headless E2E test for matching responses to requests. Sends requests back to back
-- to a real daemon (lcvgc 1.3.1 or later) and checks that each gets its own response.
--
-- 実行 / Run:
--   LCVGC_BIN=/path/to/lcvgc nvim --headless -u NONE +"luafile tests/e2e/response_order_e2e.lua"
-- LCVGC_BIN 未指定時は PATH 上の `lcvgc` を使う。見つからなければ SKIP（exit 0）。
-- Without LCVGC_BIN, `lcvgc` on PATH is used; if absent the test is SKIPPED (exit 0).

package.path = './lua/?.lua;./lua/?/init.lua;' .. package.path

--- デーモンのバイナリパス / daemon binary path
local bin = os.getenv('LCVGC_BIN') or 'lcvgc'
if vim.fn.executable(bin) ~= 1 then
  print('SKIP: lcvgc daemon binary not found (' .. bin .. ')')
  vim.cmd('qall!')
  return
end

--- テスト用ポート（既定 5555 と衝突させない）/ test port (avoid default 5555)
local port = tonumber(os.getenv('LCVGC_E2E_PORT') or '') or 15934

local failures = {}
--- 検証結果を記録する / record the result of a check
--- @param name string 検証名 / check name
--- @param expected any 期待値 / expected value
--- @param actual any 実際の値 / actual value
local function check(name, expected, actual)
  if vim.deep_equal(expected, actual) then
    print('  ok - ' .. name)
  else
    print(('  FAIL - %s (expected %s, got %s)'):format(name, vim.inspect(expected), vim.inspect(actual)))
    table.insert(failures, name)
  end
end

local daemon_job
--- 終了処理（デーモン停止・結果出力）/ teardown (stop daemon, print result)
local function finish()
  if daemon_job then
    vim.fn.jobstop(daemon_job)
  end
  print('')
  if #failures == 0 then
    print('E2E: all checks passed')
    vim.cmd('qall!')
  else
    print('E2E: ' .. #failures .. ' check(s) failed')
    vim.cmd('cquit 1')
  end
end

daemon_job = vim.fn.jobstart({ bin, '--port', tostring(port), '--log-level', 'error' })
vim.notify = function() end

local connection = require('lcvgc.connection')
local others = {}
-- 起動直後は接続拒否で error になるため、つながるまで再試行する
-- Retry until the daemon listens; sockconnect raises while it refuses connections
local connected = vim.wait(5000, function()
  local ok, res = pcall(connection.connect, port, function(msg) table.insert(others, msg) end)
  return ok and res
end, 100)
check('connected to daemon', true, connected)
if not connected then
  finish()
  return
end

local src = require('lcvgc.lsp.completion').new()

--- バッファを書き換えて末尾で補完を要求する。応答は待たない。
--- Replace the buffer and request completion at its end, without waiting.
--- @param lines string[] バッファ内容 / buffer lines
--- @return table 応答が届くと labels が入る表 / table whose `labels` is set on response
local function request_at_end(lines)
  local result = {}
  vim.api.nvim_buf_set_lines(0, 0, -1, false, lines)
  vim.api.nvim_win_set_cursor(0, { #lines, #lines[#lines] })
  src:complete({}, function(res)
    result.labels = vim.tbl_map(function(item) return item.label end, res.items)
  end)
  return result
end

--- すべての応答が届くまで待つ / wait until every response has arrived
--- @param results table[] request_at_end の戻り値 / return values of request_at_end
local function wait_all(results)
  vim.wait(3000, function()
    for _, r in ipairs(results) do
      if not r.labels then
        return false
      end
    end
    return true
  end, 10)
end

vim.cmd('enew')
-- 行末の空白の後にカーソルを置けるようにする
-- Allow the cursor after a trailing space
vim.o.virtualedit = 'onemore'

-- 1) 最初の要求の応答を待たずに手で入力を進め、次の要求を出す
-- 1) keep typing without waiting for the first response, then request again
local first = request_at_end({ 'kit k {', '' })
local second = request_at_end({ 'kit k {', 'device d', 'bd { channel 10, ' })
wait_all({ first, second })
check('first request gets its own response', { 'device' }, first.labels)
check('second request gets its own response', 'channel', (second.labels or {})[1])
check('second request: number of properties', 7, #(second.labels or {}))

-- 2) エラー応答が間に入っても、その後の対応がずれない
-- 2) an error response in between does not shift later responses
others = {}
local before = request_at_end({ 'kit k {', '' })
connection.send({ type = 'eval', source = '???' })
connection.request({ type = 'unknown_request' }, function() return false end)
local after = request_at_end({ 'kit k {', 'bd { ' })
wait_all({ before, after })
check('request before the errors', { 'device' }, before.labels)
check('request after the errors', 7, #(after.labels or {}))
check('error responses reach the default callback', { false, false },
  vim.tbl_map(function(msg) return msg.success end, others))

-- 3) 補完と診断を交互に送る
-- 3) interleave completion with another kind of request
local results, diagnostics = {}, 0
for i = 1, 20 do
  results[i] = request_at_end(i % 2 == 0 and { 'kit k {', '' } or { 'kit k {', 'bd { ' })
  connection.request({ type = 'lsp_diagnostics', source = '' }, function(msg)
    local handled = msg.lsp ~= nil and msg.lsp.type == 'diagnostics'
    diagnostics = diagnostics + (handled and 1 or 0)
    return handled
  end)
end
wait_all(results)
vim.wait(1000, function() return diagnostics == 20 end, 10)
local mismatched = 0
for i, r in ipairs(results) do
  if #(r.labels or {}) ~= (i % 2 == 0 and 1 or 7) then
    mismatched = mismatched + 1
  end
end
check('20 interleaved completions all matched', 0, mismatched)
check('20 interleaved diagnostics all matched', 20, diagnostics)

finish()
