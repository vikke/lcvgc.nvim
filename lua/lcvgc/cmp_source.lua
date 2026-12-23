--- nvim-cmp カスタムソース: MIDI ポート補完
--- nvim-cmp 経由で device ブロック内の port 行に MIDI ポート名を補完する
local M = {}

--- LSP CompletionItemKind.Value = 12
local COMPLETION_KIND_VALUE = 12

--- nvim-cmp ソースオブジェクト
local source = {}
source.__index = source

--- ソースインスタンスを生成する
--- @return table source インスタンス
function source.new()
  return setmetatable({}, source)
end

--- CVG ファイルでのみ補完を有効にする
--- @return boolean
function source:is_available()
  return vim.bo.filetype == 'cvg'
end

--- デバッグ用のソース名を返す
--- @return string
function source:get_debug_name()
  return 'lcvgc'
end

--- 補完トリガー文字を返す
--- @return string[]
function source:get_trigger_characters()
  return { ' ' }
end

--- MIDI 出力ポート名の補完候補を作る
--- device ブロック内の `port ` の後でなければ空を返す
--- Build completion items for MIDI output ports; empty unless after `port ` in a device block
--- @param context table nvim-cmp の補完コンテキスト / nvim-cmp completion context
--- @return table[] 補完候補 / completion items
local function port_items(context)
  local completion = require('lcvgc.completion')
  if not completion.is_port_context(context.cursor_before_line) then
    return {}
  end
  local row = vim.api.nvim_win_get_cursor(0)[1]
  if not completion.is_in_device_block(context.bufnr, row) then
    return {}
  end

  -- LSP 準拠の補完アイテムを構築（引用符なし構文）
  local items = {}
  for _, name in ipairs(require('lcvgc.ports').get_output_ports()) do
    table.insert(items, {
      label = name,
      kind = COMPLETION_KIND_VALUE,
      insertText = name,
      detail = '[MIDI Port]',
    })
  end
  return items
end

--- 補完候補を返す
---
--- 候補がなくても callback を必ず呼ぶ。呼ばないと nvim-cmp が応答を待ち続け
--- （最大 500ms）、他のソースの候補まで表示が遅れたり、出なかったりする。
---
--- Return completion items. The callback is always called, even without items:
--- otherwise nvim-cmp keeps waiting (up to 500 ms), which delays or suppresses the
--- items of the other sources as well.
--- @param params table nvim-cmp の補完パラメータ
--- @param callback function 補完結果を返すコールバック
function source:complete(params, callback)
  callback({ items = port_items(params.context), isIncomplete = false })
end

--- include パス補完用 nvim-cmp ソース
--- cvgファイルのディレクトリを基準にファイルパス候補を返す
local include_source = {}
include_source.__index = include_source

--- include ソースインスタンスを生成する
--- @return table source インスタンス
function include_source.new()
  return setmetatable({}, include_source)
end

--- CVG ファイルでのみ補完を有効にする
--- @return boolean
function include_source:is_available()
  return vim.bo.filetype == 'cvg'
end

--- デバッグ用のソース名を返す
--- @return string
function include_source:get_debug_name()
  return 'lcvgc_include'
end

--- 補完トリガー文字を返す
--- @return string[]
function include_source:get_trigger_characters()
  return { ' ', '/' }
end

--- ファイルパス文字にマッチするキーワードパターン
--- Keyword pattern matching filename characters
--- @return string vim regex pattern
function include_source:get_keyword_pattern()
  return [[\f\+]]
end

--- include パスの補完候補を作る
--- `include ` の後でないか、バッファに名前がなければ空を返す
--- Build completion items for include paths; empty unless after `include ` in a named buffer
--- @param context table nvim-cmp の補完コンテキスト / nvim-cmp completion context
--- @return table[] 補完候補 / completion items
local function include_items(context)
  local completion = require('lcvgc.completion')
  local line = context.cursor_before_line
  if not completion.is_include_context(line) then
    return {}
  end
  local buf_name = vim.api.nvim_buf_get_name(context.bufnr)
  if buf_name == '' then
    return {}
  end
  local base_dir = vim.fn.fnamemodify(buf_name, ':h')
  return completion.list_include_candidates(base_dir, completion.get_include_partial(line))
end

--- include パス補完候補を返す。候補がなくても callback を必ず呼ぶ（理由は source:complete を参照）。
--- Return include path items. Always calls the callback; see source:complete for why.
--- @param params table nvim-cmp の補完パラメータ
--- @param callback function 補完結果を返すコールバック
function include_source:complete(params, callback)
  local items = include_items(params.context)
  callback({ items = items, isIncomplete = #items > 0 })
end

--- CVG ファイル用の nvim-cmp comparators を返す
--- nvim-cmp 既定の並びから sort_text を score の前へ移し、
--- デーモンが決めた並び順（構成音 → ダイアトニック → 単音 → 全コード名）を優先する。
--- @param compare table cmp.config.compare（比較関数の集合）
--- @return table comparators の配列
local function cvg_comparators(compare)
  return {
    compare.offset,
    compare.exact,
    compare.sort_text,
    compare.score,
    compare.recently_used,
    compare.locality,
    compare.kind,
    compare.length,
    compare.order,
  }
end

--- nvim-cmp にソースを登録する
--- CVG ファイルでは preselect を無効化し、Enter は明示選択時のみ確定する。
--- 並び順はデーモンの sortText を優先する。
--- @param opts table|nil プラグイン設定（opts.debounce で補完遅延を指定）
function M.setup(opts)
  local ok, cmp = pcall(require, 'cmp')
  if not ok then
    return
  end

  local debounce = (opts and opts.debounce) or 150

  cmp.register_source('lcvgc', source.new())

  -- デーモン経由LSP補完ソースを登録
  local lsp_completion = require('lcvgc.lsp.completion')
  cmp.register_source('lcvgc_lsp', lsp_completion.new())

  -- include パス補完ソースを登録
  cmp.register_source('lcvgc_include', include_source.new())
  cmp.setup.filetype('cvg', {
    preselect = cmp.PreselectMode.None,
    mapping = cmp.mapping.preset.insert({
      ['<CR>'] = cmp.mapping.confirm({ select = false }),
    }),
    performance = {
      debounce = debounce,
    },
    sorting = {
      comparators = cvg_comparators(cmp.config.compare),
    },
    sources = {
      { name = 'lcvgc_include' },
      { name = 'lcvgc' },
      { name = 'lcvgc_lsp' },
    },
  })
end

--- テスト用: ソースインスタンスを生成する
--- @return table source インスタンス
function M.new()
  return source.new()
end

--- テスト用: include ソースインスタンスを生成する
--- @return table source インスタンス
function M.new_include()
  return include_source.new()
end

return M
