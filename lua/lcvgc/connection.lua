local M = {}

local handle = 0
local recv_buf = ''
local on_message_cb = nil
-- 応答を待っている要求のハンドラ。送った順に並べ、ハンドラのない要求は false とする。
-- デーモンは 1 要求に 1 応答を受けた順に返すので、先頭が次の応答の相手になる。
-- Handlers of the requests awaiting a response, in sending order; false for requests
-- without one. The daemon answers each request exactly once and in order, so the head
-- always belongs to the next response.
local pending = {}
-- サーバー起点の push イベント用ハンドラ (type 名 -> 関数)。
-- 再接続をまたいで保持する（setup 時に一度だけ登録される想定）。
-- Handlers for server-initiated push events (type name -> fn).
-- Kept across reconnects (registered once at setup time).
local event_handlers = {}

--- 応答待ちの要求と受信途中のデータを捨てる
--- Drop the requests awaiting a response and any partially received data
local function reset()
  recv_buf = ''
  pending = {}
end

--- 要求を送り、応答待ちの列に加える。送れなければ列には加えない。
--- Send a request and queue it for its response. Not queued if it cannot be sent.
--- @param payload table 送信する要求 / request to send
--- @param handler fun(msg: table): boolean|nil 応答ハンドラ / response handler
--- @return boolean 送信できたか / whether it was sent
local function post(payload, handler)
  if handle == 0 then
    vim.notify('lcvgc not connected', vim.log.levels.WARN)
    return false
  end
  local json = vim.fn.json_encode(payload)
  vim.fn.chansend(handle, json .. '\n')
  table.insert(pending, handler or false)
  return true
end

--- 受信した電文の渡し先を決める
---
--- 通知は登録済みのイベントハンドラへ、応答（success 付き）は最も古い応答待ちの
--- 要求へ渡す。渡し先がないか、ハンドラが処理しなければ on_message_cb に渡す。
---
--- Decide where a received message goes: a push event to its registered handler, a
--- response (with `success`) to the oldest pending request. Without a receiver, or if
--- the handler does not handle it, it goes to on_message_cb.
--- @param msg table 受信した電文 / received message
--- @return fun() 渡し先を呼び出す関数 / function that delivers the message
local function route(msg)
  local is_response = msg.success ~= nil
  local event_handler = not is_response and msg.type and event_handlers[msg.type]
  if event_handler then
    return function() event_handler(msg) end
  end
  local handler = is_response and table.remove(pending, 1)
  return function()
    if handler and handler(msg) then
      return
    end
    if on_message_cb then
      on_message_cb(msg)
    end
  end
end

function M.connect(port, on_message)
  port = port or 5555
  on_message_cb = on_message

  if handle ~= 0 then
    M.disconnect()
  end
  -- デーモン側から切断された場合は disconnect を通らないので、ここでも捨てる
  -- Also needed here: a disconnect by the daemon does not go through disconnect()
  reset()

  handle = vim.fn.sockconnect('tcp', 'localhost:' .. port, {
    on_data = function(_, data, _)
      if not data or (#data == 1 and data[1] == '') then
        vim.notify('lcvgc engine disconnected', vim.log.levels.WARN)
        handle = 0
        return
      end
      M._on_data(data)
    end,
  })

  if handle == 0 then
    vim.notify('lcvgc engine not running on port ' .. port, vim.log.levels.ERROR)
    return false
  end
  vim.notify('lcvgc connected on port ' .. port, vim.log.levels.INFO)
  return true
end

function M.disconnect()
  if handle ~= 0 then
    vim.fn.chanclose(handle)
    handle = 0
    reset()
    vim.notify('lcvgc disconnected', vim.log.levels.INFO)
  end
end

--- 要求を送る。応答は on_message_cb に渡る。
--- Send a request whose response goes to on_message_cb.
--- @param payload table 送信する要求 / request to send
--- @return boolean 送信できたか / whether it was sent
function M.send(payload)
  return post(payload)
end

--- 要求を送り、その応答を handler で受け取る。
--- handler は処理したら true を返す。そうでなければ応答は on_message_cb に渡る。
--- Send a request and receive its response in handler, which returns true if it
--- handled the response; otherwise the response goes to on_message_cb.
--- @param payload table 送信する要求 / request to send
--- @param handler fun(msg: table): boolean 応答ハンドラ / response handler
--- @return boolean 送信できたか / whether it was sent
function M.request(payload, handler)
  return post(payload, handler)
end

--- サーバー起点の push イベント（midi_in_event 等）のハンドラを登録する。
--- リクエストを伴わずに届く電文を type 名でディスパッチするために使う。
--- Register a handler for a server-initiated push event (e.g. midi_in_event).
--- Used to dispatch lines that arrive without a preceding request, keyed by type.
--- @param type_name string イベントの type 名 / the event's type name
--- @param handler fun(msg: table) 受信時に呼ばれる関数 / called on receipt
function M.on_event(type_name, handler)
  event_handlers[type_name] = handler
end

function M.is_connected()
  return handle ~= 0
end

function M._on_data(data)
  -- Neovimのon_dataは改行で分割したリストを渡すため、'\n'で結合して復元する
  local raw = table.concat(data, '\n')
  recv_buf = recv_buf .. raw

  while true do
    local nl = recv_buf:find('\n')
    if not nl then break end
    local line = recv_buf:sub(1, nl - 1)
    recv_buf = recv_buf:sub(nl + 1)
    if line ~= '' then
      local ok, msg = pcall(vim.fn.json_decode, line)
      if ok then
        -- 渡し先は受信した時点で決める（実行までの間に接続し直しても混ざらない）
        -- Route on receipt, so a reconnect before the callback runs cannot mix them up
        vim.schedule(route(msg))
      end
    end
  end
end

return M
