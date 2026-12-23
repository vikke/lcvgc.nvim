--- デーモンTCP JSON経由でLSP補完リクエストを送信し、
--- レスポンスをnvim-cmpのカスタムソース形式に変換するモジュール
local M = {}

local connection = require('lcvgc.connection')
local request = require('lcvgc.lsp.request')
local kinds = require('lcvgc.lsp.kinds')

--- nvim-cmp用のカスタムソースオブジェクト
local source = {}
source.__index = source

--- cmpソースインスタンスを生成する
--- @return table 新しいソースインスタンス
function source.new()
  return setmetatable({}, source)
end

--- CVGファイルでのみ補完を有効にする
--- @return boolean CVGファイルならtrue
function source:is_available()
  return vim.bo.filetype == 'cvg'
end

--- デバッグ用のソース名を返す
--- @return string ソース名
function source:get_debug_name()
  return 'lcvgc_lsp'
end

--- LSPレスポンスのアイテムをnvim-cmp形式に変換する
--- デーモンの sort_text は nvim-cmp の sortText に渡す（無い候補では nil）。
--- @param items table デーモンが返すアイテム配列
--- @return table nvim-cmp形式のアイテム配列（label / kind / detail / sortText）
local function convert_items(items)
  local result = {}
  for _, item in ipairs(items) do
    table.insert(result, {
      label = item.label,
      kind = kinds.completion_kind(item.kind),
      detail = item.detail,
      sortText = item.sort_text,
    })
  end
  return result
end

--- 補完候補を返す（connection.request経由でデーモンにlsp_completionリクエスト送信）
---
--- 未接続やエラー応答でも、空の候補で callback を必ず呼ぶ。呼ばないと nvim-cmp が
--- 応答を待ち続け、他のソースの候補まで表示が遅れる。
---
--- Return completion items from the daemon. The callback is always called, with no
--- items when disconnected or on an error response: otherwise nvim-cmp keeps waiting,
--- which delays the items of the other sources as well.
--- @param params table nvim-cmpの補完パラメータ
--- @param callback function 補完結果を返すコールバック
function source:complete(params, callback)
  --- 候補を nvim-cmp に渡す / pass the items to nvim-cmp
  --- @param items table[] デーモンが返すアイテム配列 / items returned by the daemon
  local function respond(items)
    callback({ items = convert_items(items), isIncomplete = false })
  end

  if not connection.is_connected() then
    respond({})
    return
  end

  local bufnr = vim.api.nvim_get_current_buf()
  local payload = request.build('lsp_completion', bufnr)

  local sent = connection.request(payload, function(msg)
    local handled = msg.lsp ~= nil and msg.lsp.type == 'completion'
    respond(handled and msg.lsp.items or {})
    return handled
  end)
  if not sent then
    respond({})
  end
end

--- テスト用: ソースインスタンスを生成する
--- @return table 新しいソースインスタンス
function M.new()
  return source.new()
end

return M
