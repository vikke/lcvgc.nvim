# lcvgc Neovimプラグイン仕様

## 概要

lcvgcエンジン（Rustデーモン）と通信し、DSLのeval・再生制御・フィードバック表示を行うNeovimプラグイン。Luaで実装する。Neovim専用。

---

## 1. アーキテクチャ

```
+---------------------------+------------------+
|                           |                  |
|                           |   ログ tail      |
|   メイン                   |   (engine出力)   |
|   DSL編集 (.cvg)          |                  |
|                           +------------------+
|                           |                  |
|                           |  eval結果        |
|                           |  (成功/エラー)    |
+---------------------------+------------------+
```

lcvgcエンジンはデーモンとして独立起動する。Neovimプラグインはソケット（TCP）でエンジンに接続する。

- エンジンが独立プロセスなので、Neovimが落ちても演奏が続く
- Neovimを再起動して再接続すれば、続きからコーディングできる
- 将来的に他のエディタからも接続可能

---

## 2. 通信方式

`vim.fn.sockconnect` でTCPソケット接続。非同期通信のためNeovimはブロッキングしない。

```lua
local handle = vim.fn.sockconnect('tcp', 'localhost:5555', {
  on_data = function(_, data, _)
    -- エンジンからの応答を処理
  end,
})
```

### プロトコル (JSON)

Neovim → エンジン:

```json
{
  "type": "eval",
  "source": "clip drums_a [bars 1] {\n  use tr808\n  ...\n}"
}
```

エンジン → Neovim (成功):

```json
{
  "type": "ok",
  "block": "clip",
  "name": "drums_a",
  "warnings": ["truncated: 2 notes over 1 bars"],
  "playing_in": ["verse", "chorus"]
}
```

エンジン → Neovim (エラー):

```json
{
  "type": "error",
  "line": 3,
  "message": "unexpected token 'xyz'"
}
```

エンジン → Neovim (状態通知):

```json
{
  "type": "status",
  "tempo": 125,
  "scene": "verse",
  "playing_clips": ["drums_a", "bass_a", "lead_a"],
  "position": { "bar": 3, "beat": 2 }
}
```

---

## 3. 画面レイアウト

起動時に3ペイン構成を自動で作る。

| ペイン | 位置 | 内容 |
|--------|------|------|
| メイン | 左 | DSLファイル編集 (.cvg) |
| ログ | 右上 | エンジンのログ出力 (tail) |
| eval結果 | 右下 | evalの成功/エラー表示 |

```lua
function M.setup_layout()
  -- メインバッファでDSLファイルを開く（引数で渡されたファイル）

  -- 右に縦分割 → ログ用ターミナル
  vim.cmd('vsplit')
  vim.cmd('terminal tail -f /tmp/lcvgc.log')

  -- 右ペインを上下分割 → eval結果バッファ
  vim.cmd('split')
  eval_buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_set_current_buf(eval_buf)

  -- メインペインにフォーカスを戻す
  vim.cmd('wincmd h')
end
```

---

## 4. キーマップ

| キー | モード | 動作 |
|------|--------|------|
| `Ctrl-E Ctrl-E` | ビジュアル | 選択範囲をevalする |
| `Ctrl-E Ctrl-E` | ノーマル | カーソル位置の評価ブロック（device/instrument/kit/clip/scene/session の全体、またはトップレベル単独行 tempo/scale/include/play/stop）をevalする |
| `Ctrl-E Ctrl-A` | ノーマル | ファイル全体をeval（include展開 + ソースマップ付き） |

```lua
vim.keymap.set('v', '<C-e><C-e>', function() M.eval_selection() end)
vim.keymap.set('n', '<C-e><C-e>', function() M.eval_block() end)
vim.keymap.set('n', '<C-e><C-a>', function() M.eval_file() end)
```

---

## 5. eval処理

### 5.1 選択範囲のeval

```lua
function M.eval_selection()
  local start_line = vim.fn.line("'<")
  local end_line = vim.fn.line("'>")
  local lines = vim.api.nvim_buf_get_lines(0, start_line - 1, end_line, false)
  M.send(lines)
end
```

### 5.2 ブロックのeval

カーソル位置を含む「評価ブロック」を自動選択してevalする。
評価ブロックは以下のいずれかとして定義する:

1. **トップレベルのブロック定義全体**: `device` / `instrument` / `kit` / `clip` / `scene` / `session` キーワードで始まる、ヘッダ・プロパティ（`[bars 4]` 等）・本体（`{ ... }`）すべてを含む単位。
2. **トップレベルの単独行ステートメント**: `tempo` / `scale` / `include` / `play` / `stop` の1行。

カーソルがブロック本体の中（`{` と `}` の間）にある場合は、その外側のブロック全体を1単位として送信する。これにより、ブロック内で削除された要素もエンジン側のツリーから取り除かれる（エンジンはブロック単位で完全置換するため、新しいソースに含まれない行は破棄される）。

ブロック検出は `//` 行コメント中のブレースを無視する。閉じ `}` が見つからない場合、または評価ブロックの予約語が認識できない場合は eval せず通知のみ行う。

```lua
function M.eval_block()
  local bufnr = vim.api.nvim_get_current_buf()
  local row = vim.api.nvim_win_get_cursor(0)[1]
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local s, e = M.find_block_at_row(lines, row)
  if not s then
    vim.notify('lcvgc: no block at cursor', vim.log.levels.WARN)
    return
  end
  -- lines[s..e] を結合して送信
end
```

### 5.3 エンジンへの送信

```lua
function M.send(lines)
  local text = table.concat(lines, "\n")
  local payload = vim.fn.json_encode({
    type = "eval",
    source = text,
  })
  vim.fn.chansend(handle, payload .. "\n")
end
```

### 5.4 ファイル全体のeval（include展開 + ソースマップ）

ファイル全体をevalする。`include path.cvg` を再帰的に展開し、展開済みテキストをエンジンに送信する。エンジンからのエラー行番号はソースマップで元ファイル:行番号に逆変換して表示する。

#### コマンド

| コマンド | 動作 |
|----------|------|
| `:LcvgcEvalFile` | 現在のバッファ全体をeval（include展開付き） |

キーマップ: `<C-S-e>` (ノーマルモード)

#### include展開の仕組み

1. バッファ全テキストを取得
2. 各行を走査し、`include path.cvg` にマッチする行を検出
3. パスは現在のファイルからの相対パスとして解決
4. 対象ファイルを読み込み、再帰的に同じ展開処理を適用
5. 展開時にソースマップ（展開後の行番号 → 元ファイルパス:元行番号）を構築

#### 重複include検出

展開中に訪問済みファイルのセットを保持し、同じファイルが再度includeされた場合は2回目以降を無視する（スキップする）。エンジン側も同じ挙動である。

```lua
-- 重複includeはスキップ（エンジンと同じ挙動）
if visited[abs_path] then
  -- 2回目以降は無視して次の行へ
  goto continue
end
```

#### ソースマップ

展開後のテキストの各行が、どのファイルの何行目に対応するかを記録する。

```lua
-- ソースマップのデータ構造
-- source_map[expanded_line_number] = { file = "path/to/file.cvg", line = original_line_number }
```

エンジンからエラー応答を受けた際、エラー行番号をソースマップで逆引きし、元のファイル名と行番号を含めて表示する。

```
ERR drums.cvg:5: unexpected token 'xyz'
```

#### 実装イメージ

```lua
function M.eval_file()
  local bufnr = vim.api.nvim_get_current_buf()
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local filepath = vim.api.nvim_buf_get_name(bufnr)
  local dir = vim.fn.fnamemodify(filepath, ':h')

  local expanded, source_map = M.expand_includes(lines, filepath, dir, {})
  if not expanded then return end

  local text = table.concat(expanded, '\n')
  connection.send({
    type = 'eval',
    source = text,
  })

  -- source_mapを保持しておき、エラー応答時に逆引きに使う
  M._last_source_map = source_map
end

function M.expand_includes(lines, filepath, base_dir, visited)
  local abs_path = vim.fn.fnamemodify(filepath, ':p')
  if visited[abs_path] then
    -- 重複includeはスキップ（エンジンと同じ挙動）
    return {}, {}
  end
  visited[abs_path] = true

  local expanded = {}
  local source_map = {}

  for i, line in ipairs(lines) do
    local include_path = line:match('^%s*include%s+(.-)%s*$')
    if include_path then
      local full_path = base_dir .. '/' .. include_path
      local inc_lines = M.read_file(full_path)
      if inc_lines then
        local inc_dir = vim.fn.fnamemodify(full_path, ':h')
        local inc_expanded, inc_map = M.expand_includes(inc_lines, full_path, inc_dir, visited)
        if inc_expanded then
          for j, el in ipairs(inc_expanded) do
            table.insert(expanded, el)
            table.insert(source_map, inc_map[j])
          end
        end
      else
        vim.notify('lcvgc: include not found: ' .. full_path, vim.log.levels.ERROR)
        return nil, nil
      end
    else
      table.insert(expanded, line)
      table.insert(source_map, { file = filepath, line = i })
    end
  end

  return expanded, source_map
end
```

#### エラー表示のソースマップ逆引き

```lua
-- display.lua の on_message 内でソースマップを参照
if is_error and eval._last_source_map then
  local entry = eval._last_source_map[msg.line]
  if entry then
    -- 元ファイル名と行番号で表示
    table.insert(lines, 'ERR ' .. vim.fn.fnamemodify(entry.file, ':t') .. ':' .. entry.line .. ': ' .. (msg.message or ''))
  end
end
```

---

## 6. eval結果の表示

エンジンからのJSON応答をeval結果バッファに表示する。成功なら緑系、エラーなら赤系のハイライトを適用する。

```lua
function M.on_response(data)
  local raw = table.concat(data, "")
  local ok_parse, msg = pcall(vim.fn.json_decode, raw)
  if not ok_parse then return end

  local lines = {}
  local is_error = msg.type == "error"

  if is_error then
    table.insert(lines, "ERR line " .. (msg.line or "?") .. ": " .. msg.message)
  else
    table.insert(lines, "OK " .. (msg.block or "") .. ":" .. (msg.name or ""))
    if msg.warnings then
      for _, w in ipairs(msg.warnings) do
        table.insert(lines, "  WARN: " .. w)
      end
    end
    if msg.playing_in and #msg.playing_in > 0 then
      table.insert(lines, "  playing in: " .. table.concat(msg.playing_in, ", "))
    end
  end

  vim.api.nvim_buf_set_lines(eval_buf, 0, -1, false, lines)

  local hl = is_error and 'ErrorMsg' or 'DiffAdd'
  vim.api.nvim_win_set_option(eval_win, 'winhighlight', 'Normal:' .. hl)
end
```

---

## 7. 接続管理

### 7.1 接続

```lua
function M.connect(port)
  port = port or 5555
  M.handle = vim.fn.sockconnect('tcp', 'localhost:' .. port, {
    on_data = function(_, data, _)
      M.on_response(data)
    end,
  })
  if M.handle == 0 then
    vim.notify('lcvgc engine not running on port ' .. port, vim.log.levels.ERROR)
  end
end
```

### 7.2 切断検知

エンジンとの接続が切れた場合、ユーザーに通知する。

```lua
on_data = function(_, data, _)
  if not data or (#data == 1 and data[1] == '') then
    vim.notify('lcvgc engine disconnected', vim.log.levels.WARN)
    return
  end
  M.on_response(data)
end
```

### 7.3 再接続

Neovim再起動後やエンジン再起動後に再接続するコマンドを提供する。

```lua
vim.api.nvim_create_user_command('LcvgcConnect', function(opts)
  local port = tonumber(opts.args) or 5555
  M.connect(port)
end, { nargs = '?' })
```

---

## 8. filetype設定

`.cvg` ファイルに対してfiletypeを設定する。LSPの起動やシンタックスハイライトの基盤になる。

```lua
vim.filetype.add({
  extension = {
    live = 'cvg',
  },
})
```

---

## 9. ユーザーコマンド

| コマンド | 動作 |
|----------|------|
| `:LcvgcConnect [port]` | エンジンに接続 (デフォルト: 5555) |
| `:LcvgcDisconnect` | 接続を切断 |
| `:LcvgcTutorial` | 文法チュートリアルをカーソル行の下に挿入（エンジンの `tutorial` リクエストで取得。要接続） |
| `:LcvgcStatus` | エンジンの状態を表示（接続状況、再生中のscene等） |
| `:LcvgcEvalFile` | 現在バッファ全体をeval（include展開 + ソースマップ付き） |
| `:LcvgcStop` | 全停止（`stop` をevalするショートカット） |
| `:LcvgcLayout` | 3ペインレイアウトを構築 |
| `:LcvgcMicStart [options]` | マイク入力開始。検出した音名をカーソル位置に挿入。オプション: `--quantize N`, `--key c`, `--scale minor` 等 |
| `:LcvgcMicStop` | マイク入力停止 |

### マイク入力の実装

`lcvgc-mic` 外部バイナリをジョブとして起動し、stdout出力をバッファに挿入する。カーソル位置のclipに `[scale ...]` が指定されている場合、`--key` と `--scale` を自動で付与する。clipレベルのscaleがない場合はグローバルの `scale` 設定にフォールバックする。

```lua
local scale_parser = require('lcvgc.scale')
local mic_job = nil

-- カーソル位置のclipからscale情報を取得
local function get_clip_scale()
  -- 現在行から上方向にclipヘッダを探す
  local bufnr = vim.api.nvim_get_current_buf()
  local row = vim.api.nvim_win_get_cursor(0)[1]
  for i = row, 1, -1 do
    local line = vim.api.nvim_buf_get_lines(bufnr, i - 1, i, false)[1]
    -- `[scale <root>_<type>]` を lcvgc.scale で分解（最初の `_` で分割）
    local clip_scale = scale_parser.from_clip_header(line)
    if clip_scale then
      return clip_scale
    end
    -- clipブロックの外に出たら探索打ち切り
    if line:match('^%s*clip%s') or line:match('^%s*scene%s') or line:match('^%s*session%s') then
      break
    end
  end
  -- clipレベルのscaleが見つからない場合、グローバルscaleを探す
  for i = 1, vim.api.nvim_buf_line_count(bufnr) do
    local line = vim.api.nvim_buf_get_lines(bufnr, i - 1, i, false)[1]
    local global_scale = scale_parser.from_global_line(line)
    if global_scale then
      return global_scale
    end
  end
  return nil
end

vim.api.nvim_create_user_command('LcvgcMicStart', function(opts)
  local args = { 'lcvgc-mic' }
  -- ユーザーの引数をそのまま渡す
  for _, arg in ipairs(vim.split(opts.args, ' ')) do
    if arg ~= '' then table.insert(args, arg) end
  end

  -- --key が未指定なら、現在のclipのscaleから自動取得
  if not opts.args:match('%-%-key') then
    local scale = get_clip_scale()
    if scale then
      table.insert(args, '--key')
      table.insert(args, scale.root)
      table.insert(args, '--scale')
      table.insert(args, scale.type)
    end
  end

  mic_job = vim.fn.jobstart(args, {
    on_stdout = function(_, data, _)
      local text = table.concat(data, ' '):gsub('%s+$', '')
      if text ~= '' then
        vim.schedule(function()
          vim.api.nvim_put({ text }, 'c', true, true)
        end)
      end
    end,
    on_stderr = function(_, data, _)
      local msg = table.concat(data, '')
      if msg ~= '' then
        vim.notify('lcvgc-mic: ' .. msg, vim.log.levels.WARN)
      end
    end,
  })
end, { nargs = '*' })

vim.api.nvim_create_user_command('LcvgcMicStop', function()
  if mic_job then
    vim.fn.jobstop(mic_job)
    mic_job = nil
  end
end, {})
```

---

## 10. 起動フロー

```bash
# 1. エンジンを起動（バックグラウンド or 別ターミナル）
lcvgc daemon --port 5555 --log /tmp/lcvgc.log

# 2. Neovimを起動
nvim song.cvg

# 3. Neovim内で接続 + レイアウト構築
:LcvgcConnect
:LcvgcLayout

# または init.lua で自動化
# autocmd BufRead *.cvg lua require('lcvgc').connect(); require('lcvgc').setup_layout()
```

### 自動化の例

```lua
-- init.lua
vim.api.nvim_create_autocmd('BufRead', {
  pattern = '*.cvg',
  callback = function()
    local lcvgc = require('lcvgc')
    lcvgc.connect()
    lcvgc.setup_layout()
  end,
})
```

---

## 11. LSP連携

別途実装するカスタムLSPサーバーと連携する。Neovimの組み込みLSPクライアント (`vim.lsp`) で接続する。

```lua
vim.api.nvim_create_autocmd('FileType', {
  pattern = 'cvg',
  callback = function()
    vim.lsp.start({
      name = 'lcvgc-lsp',
      cmd = { 'lcvgc', 'lsp' },    -- エンジンのサブコマンドとしてLSPモードを起動
      root_dir = vim.fn.getcwd(),
    })
  end,
})
```

### LSPが提供する機能

| 機能 | 内容 |
|------|------|
| 補完 | 全ての文脈で候補 + 説明を表示 |
| インレイヒント | 次に来る値の説明をグレーで表示 |
| 診断 | パースエラー、未定義の参照（存在しないclip名等）、bars超過 |
| 定義ジャンプ | clip名やinstrument名から定義元へジャンプ |
| ホバー | clipやsceneの内容プレビュー |

### i18n

LSPの補完説明（detail/documentation）とインレイヒントはi18n対応する。言語設定はエンジンの起動オプションまたは設定ファイルで指定する。

```bash
lcvgc daemon --port 5555 --lang ja
lcvgc daemon --port 5555 --lang en
```

Rust側の実装イメージ：

```rust
// i18n/ja.toml
[completion]
midi_channel = "MIDIチャンネル (1-16)"
fixed_note = "固定ノート (ドラム用)"
gm_drum_map = "GMドラムマップ: C2=BD, D2=SD, F#2=HH..."
bars_count = "小節数"
time_sig = "拍子"
scale_root = "スケールのルート音"
scale_type = "スケールタイプ"
drum_kit = "ドラムキット"
step_resolution = "1文字の音符解像度"
note_or_rest = "音名 / 休符 / 和音"
octave = "オクターブ (0-9)"
duration = "音長"
duration_values = "1=全 2=半 4=四分 8=八分 16=十六分"
arp_direction = "アルペジオ方向"
arp_interval = "1音の長さ"
hit_chars = "x=通常 X=アクセント o=ゴースト .=休符"
bar_jump = "小節ジャンプ (1-bars)"
shuffle = "|=シャッフル 1-9=発音確率10-90%"
shuffle_weight = "シャッフル重み"
tempo_value = "BPM値 / +N,-Nで相対変化"
repeat_count = "繰り返し回数"
play_target = "再生するsceneまたはsession"
stop_target = "省略で全停止、指定でそのclipだけミュート"
include_path = "相対パス (.cvgファイル)"
midi_device = "MIDIデバイス"
midi_device_os = "OSが認識するMIDIデバイス名"
device_for_kit = "キット全体のMIDIデバイス"

// i18n/en.toml
[completion]
midi_channel = "MIDI channel (1-16)"
fixed_note = "Fixed note (for drums)"
gm_drum_map = "GM drum map: C2=BD, D2=SD, F#2=HH..."
bars_count = "Number of bars"
...
```

### nvim-cmp 統合

nvim-cmp がインストールされている環境では、プラグインは自動的に nvim-cmp のカスタムソースとして補完を統合する。

#### 補完ソース

| ソース名 | 提供元 | 内容 |
|---------|--------|------|
| `nvim_lsp` | LSP サーバー | 文脈に応じたキーワード・識別子補完 |
| `lcvgc` | カスタムソース | エンジン経由の MIDI ポート名補完 |

#### 補完確定の挙動

CVG ファイルでは補完候補の誤確定を防ぐため、以下の `cmp.setup.filetype` 設定を適用する:

- `preselect = cmp.PreselectMode.None` — 補完候補を自動選択しない
- `<CR>` は `cmp.mapping.confirm({ select = false })` — 明示的に `C-n` / `C-p` で候補を選択した場合のみ Enter で確定する。未選択時の Enter は通常の改行として動作する
- `performance.debounce` — 補完表示までの遅延（デフォルト 150ms、`opts.debounce` で設定可能）

#### 補完候補の並び順

デーモンが返す `lsp.items[].sort_text` を nvim-cmp の `sortText` として渡す（無い候補では渡さない）。CVG ファイルでは `sorting.comparators` を以下の順に設定し、`sort_text` を `score` より優先する。これにより clip 内では、スケール構成音 → ダイアトニックコード → 単音 → 根音 × 全種類のコード名、の順に並ぶ。

`offset` → `exact` → `sort_text` → `score` → `recently_used` → `locality` → `kind` → `length` → `order`

（nvim-cmp 既定の並びから `sort_text` を `score` の前へ移したもの。CVG ファイル以外には影響しない）

nvim-cmp が未インストールの環境では `TextChangedI` autocmd + `vim.fn.complete()` によるフォールバック補完が動作する。

### 補完・ヒントの文脈依存テーブル

以下の表で「補完」は選択肢として表示されるもの、「ヒント」はインレイヒントとしてグレーで表示される説明。

#### トップレベル

| カーソル位置 | 補完 | ヒント |
|-------------|------|--------|
| ファイル先頭 / ブロック外 | `device`, `instrument`, `kit`, `clip`, `scene`, `session`, `include`, `tempo`, `scale`, `play`, `stop` | — |

#### device

| カーソル位置 | 補完 | ヒント |
|-------------|------|--------|
| `device ` の後 | (テキスト入力) | — |
| `device name {` 内 | `port` | — |
| `port ` の後 | (テキスト入力) | OSが認識するMIDIデバイス名 |

#### instrument

| カーソル位置 | 補完 | ヒント |
|-------------|------|--------|
| `instrument ` の後 | (テキスト入力) | — |
| `instrument name {` 内 | `device`, `channel`, `note`, `gate_normal`, `gate_staccato` | — |
| `device ` の後 | (定義済みdevice名) | MIDIデバイス |
| `channel ` の後 | `1`..`16` | MIDIチャンネル (1-16) |
| `note ` の後 | `c0`..`b9` | 固定ノート (ドラム用) |
| `gate_normal ` の後 | (数値) | Gate比率 % (デフォルト80) |
| `gate_staccato ` の後 | (数値) | スタッカート時のGate比率 % (デフォルト40) |

#### kit

| カーソル位置 | 補完 | ヒント |
|-------------|------|--------|
| `kit ` の後 | (テキスト入力) | — |
| `kit name {` 内 | `device`, (テキスト入力: 楽器名) | — |
| `device ` の後 | (定義済みdevice名) | キット全体のMIDIデバイス |
| `楽器名 ` の後 | `{` | — |
| `楽器名 {` 内 | `channel`, `note` | — |
| `channel ` の後 | `1`..`16` | MIDIチャンネル (1-16) |
| `note ` の後 | `c0`..`b9` | GMドラムマップ: C2=BD, D2=SD, F#2=HH... |
| `gate_normal ` の後 | (数値) | Gate比率 % (デフォルト80) |
| `gate_staccato ` の後 | (数値) | スタッカート時のGate比率 % (デフォルト40) |

#### clip (ヘッダ)

| カーソル位置 | 補完 | ヒント |
|-------------|------|--------|
| `clip ` の後 | (テキスト入力) | — |
| `clip name ` の後 | `[`, `{` | — |
| `[` の後 | `bars`, `time`, `scale` | — |
| `[bars ` の後 | (数値) | 小節数 |
| `[time ` の後 | `3/4`, `4/4`, `5/4`, `6/8`, `7/8` | 拍子 |
| `[scale ` の後 | `c_major`, `cs_minor`, `eb_harmonic_minor`, ... （音名17種 `c cs db d ds eb e f fs gb g gs ab a as bb b` × 種別9種 = 153件の `<root>_<type>`） | スケール（例: `C# ナチュラルマイナー`） |

#### clip (ドラム記法)

| カーソル位置 | 補完 | ヒント |
|-------------|------|--------|
| clip `{` 直後 | `use`, `resolution`, (定義済みinstrument名) | — |
| `use ` の後 | (定義済みkit名) | ドラムキット |
| `resolution ` の後 | `4`, `8`, `16`, `32` | 1文字の音符解像度 |
| 楽器名の後 (ステップ入力) | `x`, `X`, `o`, `.`, `\|`, `(` | x=通常 X=アクセント o=ゴースト .=休符 |
| `)*` の後 | `1`..`9` | 繰り返し回数 |
| `>` の後 | `1`..`N` | 小節ジャンプ (1-bars) |

#### clip (音程楽器記法)

| カーソル位置 | 補完 | ヒント |
|-------------|------|--------|
| 楽器名の後 | `c`, `cs`, `db`, ..., `b`, `r`, `[`, `(`, `>`, コード名（根音 × 全種類。例: `csm7`, `cMaj7`） | 音名 / 休符 / 和音 / 繰り返し / コード名（例: C# マイナーセブンス） |
| 音名 or コード名の後 | `:` | オクターブ区切り |
| `:` の後（第2セクション） | `0`..`9` | オクターブ (0-9) |
| オクターブの後 | `:` | 音長区切り |
| `:` の後（第3セクション） | `1`, `2`, `4`, `4.`, `8`, `8.`, `16` | 1=全 2=半 4=四分 8=八分 16=十六分 |
| 音長の後 | `'`, `g` | '=スタッカート g=Gate比率直接指定 |
| `g` の後 | (数値) | Gate比率 % (1-100) |
| `)*` の後 | `1`..`9` | 繰り返し回数 |
| `[...]` 和音 / コード名の後 | `arp` | アルペジオ |
| `arp(` の後 | `up`, `down`, `updown`, `random` | アルペジオ方向 |
| `arp(up:` の後 | `4`, `8`, `16`, `32`, `64` | 1音の長さ |
| scale指定済みclip内のコード位置 | スケール構成音、ダイアトニックコード候補（メジャーは `cM` 形式）、全音名・全コード名 | degree情報 (例: IVm7 - subdominant) |

#### scene

| カーソル位置 | 補完 | ヒント |
|-------------|------|--------|
| `scene ` の後 | (テキスト入力) | — |
| `scene name {` 内 | (定義済みclip名), `tempo` | — |
| clip名の後 | `\|`, `1`..`9`, (改行) | \|=シャッフル 1-9=発音確率10-90% |
| `\|` の後 | (定義済みclip名) | シャッフル候補 |
| clip名 `*` の後 | `1`..`9` | シャッフル重み |
| `tempo ` の後 | (数値), `+`, `-` | BPM値 / +N,-Nで相対変化 |

#### session

| カーソル位置 | 補完 | ヒント |
|-------------|------|--------|
| `session ` の後 | (テキスト入力) | — |
| `session name {` 内 | (定義済みscene名) | — |
| scene名の後 | `[` | — |
| `[` の後 | `repeat`, `loop` | — |
| `[repeat ` の後 | (数値) | 繰り返し回数 |

#### play / stop

| カーソル位置 | 補完 | ヒント |
|-------------|------|--------|
| `play ` の後 | (定義済みscene名), `session` | 再生するsceneまたはsession |
| `play session ` の後 | (定義済みsession名) | — |
| `play name ` の後 | `[` | — |
| `play name [` の後 | `repeat`, `loop` | — |
| `play name [repeat ` の後 | (数値) | 繰り返し回数 |
| `stop ` の後 | (定義済みclip名) | 省略で全停止、指定でそのclipだけミュート |

#### scale (グローバル)

| カーソル位置 | 補完 | ヒント |
|-------------|------|--------|
| `scale ` の後 | `c_major`, `cs_minor`, `eb_harmonic_minor`, ... （`[scale ` と同じ153件） | スケール |

scale は `<root>_<type>` の単一トークンで記述する（旧形式 `scale c major` は構文エラー）。シャープは `cs`/`c#` どちらでも書けるが、補完候補は `s` 形式のみ。

グローバルの `scale` はclipの `[scale ...]` が未指定の場合に適用される。clipレベルの指定で上書き可能。

#### include / tempo

| カーソル位置 | 補完 | ヒント |
|-------------|------|--------|
| `include ` の後 | (.cvgファイルパス補完) | 相対パス (.cvgファイル) |
| `tempo ` の後 | (数値) | BPM |

---

## 12. Tree-sitterによるシンタックスハイライト

lcvgcのDSL用にTree-sitterのgrammarを作成し、構文に基づいた正確なハイライトを提供する。

### 12.1 grammarの構成

```
tree-sitter-cvg/
├── grammar.js           -- 文法定義
├── queries/
│   └── highlights.scm   -- ハイライトクエリ
├── src/
│   └── parser.c          -- grammar.jsから生成
└── package.json
```

Neovimへの登録：

`lua/lcvgc/treesitter.lua` の `setup()`（`require('lcvgc').setup()` から呼ばれる）で、nvim-treesitter の `master` / `main` 両ブランチに対応して cvg パーサーを登録する。例外は投げない。nvim-treesitter が未導入なら何も登録せず、登録に失敗しても `vim.notify` で警告（`WARN`）を出すだけで、`setup()` の残りの処理は続行する。

ブランチは `nvim-treesitter.parsers` に `get_parser_configs()` 関数があれば `master`、無ければ `main` と判定する。`setup()` は以下を順に行う。

1. `User TSUpdate` autocmd を作成する（augroup `lcvgc_treesitter_register`）。後から nvim-treesitter が読み込まれた場合にも登録されるよう、nvim-treesitter の有無・ブランチに関わらず常に作成する。nvim-treesitter（`main`）は `:TSInstall` 等で `TSUpdate` を発火する前に `nvim-treesitter.parsers` を再読み込みするため、コールバック内で毎回 `require` し直し、`main` のときだけ `cvg` を代入する。コールバック内の失敗は通知せず、コールバックは値を返さない（`true` を返すと autocmd が削除されるため）。
2. パーサーを即時登録する。
   - **master**: `require('nvim-treesitter.parsers').get_parser_configs().cvg = <master 用パーサー情報>` の後、nvim-treesitter の cvg のクエリキャッシュをクリアする（`invalidate_query_cache`、best-effort）。
   - **main**: `require('nvim-treesitter.parsers').cvg = <main 用パーサー情報>`。
   - 失敗時: `vim.notify('lcvgc: failed to register cvg parser with nvim-treesitter (<branch> branch): <error>', vim.log.levels.WARN)`。
3. Neovim 本体の `vim.treesitter.query.get` のキャッシュから `cvg` / `highlights` を消す。lazy.nvim の遅延ロードで `runtimepath` に追加された場合は `OptionSet` が発火しないため、先にキャッシュされた `nil` が残り、セッション中 cvg バッファがハイライトされなくなるのを防ぐ。`clear` は非公開 API なので、存在する場合のみ `pcall` で呼ぶ。
4. ハイライトを開始する。`FileType cvg` autocmd（augroup `lcvgc_treesitter`。`clear = true` で互いの autocmd を消し合わないよう、登録用とは別名）から `vim.treesitter.start()` を直接呼び、読み込み済みの cvg バッファにも開始する。どちらのブランチでも同じ（`main` はハイライトを自動で有効にしない）。

`master` 用パーサー情報：

```lua
{
  install_info = {
    url = 'https://github.com/vikke/tree-sitter-cvg',
    files = { 'src/parser.c', 'src/scanner.c' },
    branch = 'main',
    generate_requires_npm = false,
    requires_generate_from_grammar = false,
  },
  filetype = { 'cvg' },
}
```

- `branch = 'main'` は必須。無いと nvim-treesitter（`master`）は tree-sitter-cvg に存在しない `master` ブランチを取得しに行き、インストールに失敗する。

`main` 用パーサー情報：

```lua
{
  install_info = {
    url = 'https://github.com/vikke/tree-sitter-cvg',
    branch = 'main',
  },
}
```

- `master` 専用のキー（`files` / `filetype` 等）は含めない。
- `queries` は指定せず、本プラグイン同梱のハイライトクエリ（`queries/cvg/highlights.scm`）を使う。
- `revision` は固定しない（`branch` の HEAD を取得する）ため、`main` では `:TSUpdate` で cvg は更新されない。更新は `:TSInstall! cvg` で行う（両ブランチ共通）。

登録は `setup()` で行うため、lcvgc.nvim を遅延ロードしている場合、`:TSInstall cvg` は `.cvg` を開いて lcvgc がロードされた後に実行する。

### 12.2 ハイライトクエリ (highlights.scm)

```scheme
;; 予約語
["device" "instrument" "kit" "clip" "scene" "session"
 "include" "use" "resolution" "tempo" "time"
 "port" "channel" "note" "bars" "arp"] @keyword

;; play / stop は専用グループ（太字で目立たせる）
["play"] @keyword.play
["stop"] @keyword.stop

;; loop / repeat
["loop" "repeat"] @keyword.repeat

;; ユーザー定義名（定義側）
(device_def (identifier) @type.definition)
(instrument_def (identifier) @type.definition)
(kit_def (identifier) @type.definition)
(clip_def (identifier) @function.definition)
(scene_def (identifier) @function.definition)
(session_def (identifier) @function.definition)

;; ユーザー定義名（参照側）
(scene_slot (identifier) @function)
(play_stmt (identifier) @function)
(session_entry (identifier) @function)
(use_stmt (identifier) @type)

;; 音名
(note_name) @constant

;; コード名
(chord_name) @string.special

;; 数値（オクターブ、音長、テンポ等）
(octave) @number
(duration) @number
(number) @number

;; ステップシーケンサーパターン (x.oX|)
(step_pattern) @string

;; 確率行 (..5...7.)
(probability_row) @number.special

;; scene内の確率
(scene_slot (probability) @number.special)

;; scene内のシャッフル |
(scene_slot "|" @operator)

;; 重み (*3)
(weight) @number.weight

;; 小節ジャンプ (>N)
(bar_jump) @keyword.jump

;; テンポ変化 (+5, -3)
(tempo_delta) @number.special

;; アルペジオ方向
(arp_direction) @constant.builtin

;; 和音の括弧
["[" "]"] @punctuation.bracket

;; 文字列（ポート名、includeパス）
(string) @string
(include_stmt (string) @string.special.path)

;; コメント
(comment) @comment
(block_comment) @comment
```

---

## 13. カラースキーム

暗いターミナル背景・暗い環境（クラブ等）で視認性を確保する配色。Material Darker系をベースに、彩度を抑えつつ十分なコントラストを保つ。

### 13.1 配色一覧

| 要素 | ハイライトグループ | 色 | 意図 |
|------|-------------------|------|------|
| 予約語 (`device`, `clip` 等) | `@keyword.cvg` | `#C792EA` 薄紫 | 構造が見える程度に控えめ |
| 定義名 (`drums_a`, `tr808`) | `@type.definition.cvg` / `@function.definition.cvg` | `#FFCB6B` 明るい黄 | 定義は目立つ |
| 参照名 (scene内のclip名等) | `@function.cvg` / `@type.cvg` | `#82AAFF` 明るい青 | 定義と区別しつつ視認性確保 |
| 音名 (`c`, `eb`, `f#`) | `@constant.cvg` | `#F78C6C` 明るいオレンジ | 楽譜の主役、最も目を引く |
| 数値 (オクターブ, 音長) | `@number.cvg` | `#89DDFF` シアン | 音名の隣で読みやすい |
| ステップパターン (`x.oX`) | `@string.cvg` | `#C3E88D` 明るい緑 | パターンが一目でわかる |
| 確率行 (`..5...7.`) | `@number.special.cvg` | `#FF5370` 赤 | ステップパターン（緑）と明確にコントラスト |
| コード名 (`cm7`) | `@string.special.cvg` | `#FF9CAC` ピンク | 音名オレンジと区別 |
| アルペジオ方向 | `@constant.builtin.cvg` | `#80CBC4` 薄いシアン | 控えめだが見える |
| シャッフル `\|` | `@operator.cvg` | `#FFFFFF` 白太字 | 区切りとして明確に |
| 重み (`*3`) | `@number.weight.cvg` | `#FF5370` 赤 | 確率と同系統 |
| 小節ジャンプ (`>3`) | `@keyword.jump.cvg` | `#FFCB6B` 明るい黄太字 | 小節構造の目印として目立つ |
| テンポ変化 (`+5`) | `@number.special.cvg` | `#FF5370` 赤 | 変化する値は赤系 |
| play | `@keyword.play.cvg` | `#C3E88D` 緑太字 | 再生 = GO |
| stop | `@keyword.stop.cvg` | `#FF5370` 赤太字 | 停止 = STOP |
| loop / repeat | `@keyword.repeat.cvg` | `#C792EA` 薄紫イタリック | 予約語と同系統だがイタリックで区別 |
| 文字列 (ポート名) | `@string.path.cvg` | `#A5D6A7` 控えめな緑 | 目立たなくて良い |
| コメント | `@comment.cvg` | `#546E7A` 暗いグレーイタリック | 演奏中に邪魔にならない |
| 括弧 `[ ]` | `@punctuation.bracket.cvg` | `#89DDFF` シアン | 数値と同系統 |

### 13.2 実装

```lua
-- lcvgc/colors.lua

local M = {}

function M.setup()
  local hl = vim.api.nvim_set_hl

  -- 予約語
  hl(0, '@keyword.cvg',              { fg = '#C792EA' })
  hl(0, '@keyword.play.cvg',         { fg = '#C3E88D', bold = true })
  hl(0, '@keyword.stop.cvg',         { fg = '#FF5370', bold = true })
  hl(0, '@keyword.repeat.cvg',       { fg = '#C792EA', italic = true })
  hl(0, '@keyword.jump.cvg',         { fg = '#FFCB6B', bold = true })

  -- 定義名
  hl(0, '@type.definition.cvg',      { fg = '#FFCB6B' })
  hl(0, '@function.definition.cvg',  { fg = '#FFCB6B' })

  -- 参照名
  hl(0, '@function.cvg',             { fg = '#82AAFF' })
  hl(0, '@type.cvg',                 { fg = '#82AAFF' })

  -- 音名
  hl(0, '@constant.cvg',             { fg = '#F78C6C' })

  -- 数値
  hl(0, '@number.cvg',               { fg = '#89DDFF' })

  -- ステップパターン
  hl(0, '@string.cvg',               { fg = '#C3E88D' })

  -- 確率・重み・テンポ変化
  hl(0, '@number.special.cvg',       { fg = '#FF5370' })
  hl(0, '@number.weight.cvg',        { fg = '#FF5370' })

  -- コード名
  hl(0, '@string.special.cvg',       { fg = '#FF9CAC' })

  -- アルペジオ方向
  hl(0, '@constant.builtin.cvg',     { fg = '#80CBC4' })

  -- シャッフル
  hl(0, '@operator.cvg',             { fg = '#FFFFFF', bold = true })

  -- 文字列
  hl(0, '@string.path.cvg',          { fg = '#A5D6A7' })

  -- コメント
  hl(0, '@comment.cvg',              { fg = '#546E7A', italic = true })

  -- 括弧
  hl(0, '@punctuation.bracket.cvg',  { fg = '#89DDFF' })
end

return M
```

### 13.3 設計方針

- **ステップパターン（緑）と確率行（赤）**が上下で並ぶため、暗い中でも一目で区別できる
- **音名（オレンジ）**が最も目を引く色。暗い環境で楽譜として読む中心部分
- **play（緑太字）/ stop（赤太字）**はライブ中に最も重要な操作。信号機の色で直感的
- **小節ジャンプ（黄太字）**は小節構造の目印として目立たせる
- **コメント（暗いグレー）**は演奏中に視界の邪魔にならない
- 全体的に彩度を抑えつつコントラストを確保し、長時間の演奏でも目が疲れにくい

---

## 14. プラグイン構成

```
lcvgc.nvim/
├── lua/lcvgc/
│   ├── init.lua          -- エントリポイント、setup()
│   ├── connection.lua    -- ソケット通信 (JSON)
│   ├── eval.lua          -- eval処理
│   ├── layout.lua        -- 3ペインレイアウト
│   ├── display.lua       -- eval結果表示
│   ├── colors.lua        -- カラースキーム定義
│   └── commands.lua      -- ユーザーコマンド定義
├── queries/live/
│   └── highlights.scm    -- Tree-sitterハイライトクエリ
├── ftdetect/
│   └── cvg.lua          -- filetype検出
└── tree-sitter-cvg/     -- Tree-sitter grammar (別リポジトリでも可)
    ├── grammar.js
    ├── queries/
    │   └── highlights.scm
    ├── src/
    │   └── parser.c
    └── package.json
```
