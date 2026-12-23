describe("lcvgc.connection", function()
  local connection

  before_each(function()
    clear_notifications()
    connection = reload_module("lcvgc.connection")
  end)

  describe("is_connected", function()
    it("初期状態は未接続", function()
      assert.is_false(connection.is_connected())
    end)
  end)

  describe("send", function()
    it("未接続時は false を返す", function()
      assert.is_false(connection.send({ type = "eval", source = "test" }))
    end)

    it("未接続時に警告通知を出す", function()
      connection.send({ type = "eval" })
      assert.equals(1, #vim._notifications)
      assert.equals(vim.log.levels.WARN, vim._notifications[1].level)
    end)
  end)

  describe("_on_data", function()
    it("改行区切りの JSON を1件パースしてコールバックを呼ぶ", function()
      local received = {}
      connection = reload_module("lcvgc.connection")
      -- on_message_cb を設定するため connect 経由ではなく直接テスト
      -- _on_data は on_message_cb が nil なら何もしない
      -- まず on_message_cb をセットするため、connect のモックを調整
      vim.fn.sockconnect = function() return 42 end
      connection.connect(5555, function(msg) table.insert(received, msg) end)

      connection._on_data({ '{"type":"status","tempo":120}\n' })
      assert.equals(1, #received)
      assert.equals("status", received[1].type)
      assert.equals(120, received[1].tempo)

      -- リストア
      vim.fn.sockconnect = function() return 0 end
    end)

    it("複数行を一度に処理する", function()
      local received = {}
      vim.fn.sockconnect = function() return 42 end
      connection = reload_module("lcvgc.connection")
      connection.connect(5555, function(msg) table.insert(received, msg) end)

      connection._on_data({ '{"type":"a"}\n{"type":"b"}\n' })
      assert.equals(2, #received)
      assert.equals("a", received[1].type)
      assert.equals("b", received[2].type)

      vim.fn.sockconnect = function() return 0 end
    end)

    it("分割されたデータをバッファリングする", function()
      local received = {}
      vim.fn.sockconnect = function() return 42 end
      connection = reload_module("lcvgc.connection")
      connection.connect(5555, function(msg) table.insert(received, msg) end)

      connection._on_data({ '{"type":' })
      assert.equals(0, #received)

      connection._on_data({ '"ok"}\n' })
      assert.equals(1, #received)
      assert.equals("ok", received[1].type)

      vim.fn.sockconnect = function() return 0 end
    end)

    it("空行は無視する", function()
      local received = {}
      vim.fn.sockconnect = function() return 42 end
      connection = reload_module("lcvgc.connection")
      connection.connect(5555, function(msg) table.insert(received, msg) end)

      connection._on_data({ '\n\n{"type":"x"}\n\n' })
      assert.equals(1, #received)

      vim.fn.sockconnect = function() return 0 end
    end)

    it("不正な JSON はスキップする", function()
      local received = {}
      vim.fn.sockconnect = function() return 42 end
      connection = reload_module("lcvgc.connection")
      connection.connect(5555, function(msg) table.insert(received, msg) end)

      connection._on_data({ 'not json\n{"type":"valid"}\n' })
      assert.equals(1, #received)
      assert.equals("valid", received[1].type)

      vim.fn.sockconnect = function() return 0 end
    end)
  end)

  -- デーモンは 1 要求に 1 応答を、受けた順に返す。応答には必ず success が付く。
  -- The daemon answers every request exactly once, in order, always with `success`.
  describe("request / response の対応", function()
    local others

    --- 受け取った応答の message を log に記録するハンドラを返す
    --- Returns a handler recording the message of the response it receives
    --- @param log string[] 記録先 / where to record
    --- @param name string ハンドラの名前 / handler name
    --- @param handled boolean|nil 戻り値（既定 true）/ return value (default true)
    local function recorder(log, name, handled)
      return function(msg)
        table.insert(log, name .. "=" .. (msg.message or msg.error))
        return handled ~= false
      end
    end

    before_each(function()
      others = {}
      vim.fn.sockconnect = function() return 42 end
      connection.connect(5555, function(msg) table.insert(others, msg.message or msg.error or msg.type) end)
    end)

    after_each(function()
      vim.fn.sockconnect = function() return 0 end
    end)

    it("続けて送った要求に、送った順で応答を渡す", function()
      local log = {}
      connection.request({ type = "a" }, recorder(log, "1"))
      connection.request({ type = "b" }, recorder(log, "2"))
      connection._on_data({ '{"success":true,"message":"A"}\n{"success":true,"message":"B"}\n' })
      assert.same({ "1=A", "2=B" }, log)
      assert.same({}, others)
    end)

    it("ハンドラが処理しないエラー応答の後も、対応がずれない", function()
      local log = {}
      connection.request({ type = "a" }, recorder(log, "1", false))
      connection.request({ type = "b" }, recorder(log, "2"))
      connection._on_data({ '{"success":false,"error":"E"}\n{"success":true,"message":"B"}\n' })
      assert.same({ "1=E", "2=B" }, log)
      -- 処理されなかった応答は通常の表示に回る
      -- An unhandled response goes to the default callback
      assert.same({ "E" }, others)
    end)

    it("ハンドラなしで送った要求の応答を、他のハンドラに渡さない", function()
      local log = {}
      connection.send({ type = "eval" })
      connection.request({ type = "b" }, recorder(log, "1"))
      connection._on_data({ '{"success":true,"message":"eval"}\n{"success":true,"message":"B"}\n' })
      assert.same({ "1=B" }, log)
      assert.same({ "eval" }, others)
    end)

    it("登録のない通知（success なし）は、応答として数えない", function()
      local log = {}
      connection.request({ type = "a" }, recorder(log, "1"))
      connection._on_data({ '{"type":"unknown_event"}\n{"success":true,"message":"A"}\n' })
      assert.same({ "1=A" }, log)
      assert.same({ "unknown_event" }, others)
    end)

    it("要求していない応答は通常の表示に回す", function()
      connection._on_data({ '{"success":true,"message":"X"}\n' })
      assert.same({ "X" }, others)
    end)

    it("未接続で送れなかった要求のハンドラは残らない", function()
      local log = {}
      connection.disconnect()
      assert.is_false(connection.request({ type = "a" }, recorder(log, "old")))
      connection.connect(5555, function() end)
      connection.request({ type = "b" }, recorder(log, "new"))
      connection._on_data({ '{"success":true,"message":"B"}\n' })
      assert.same({ "new=B" }, log)
    end)

    it("デーモン側の切断後につなぎ直すと、前の接続の要求と受信途中のデータを捨てる", function()
      local log = {}
      local on_data
      vim.fn.sockconnect = function(_, _, opts)
        on_data = opts.on_data
        return 42
      end
      connection.connect(5555, function() end)
      connection.request({ type = "a" }, recorder(log, "old"))
      on_data(42, { '{"success":tr' }, "data")
      on_data(42, { "" }, "data")
      assert.is_false(connection.is_connected())

      connection.connect(5555, function() end)
      connection.request({ type = "b" }, recorder(log, "new"))
      on_data(42, { '{"success":true,"message":"B"}\n' }, "data")
      assert.same({ "new=B" }, log)
    end)
  end)

  describe("on_event", function()
    it("midi_in_event を登録ハンドラにディスパッチする", function()
      vim.fn.sockconnect = function() return 42 end
      connection = reload_module("lcvgc.connection")
      local events = {}
      local fallthrough = {}
      connection.on_event("midi_in_event", function(msg) table.insert(events, msg) end)
      connection.connect(5555, function(msg) table.insert(fallthrough, msg) end)

      connection._on_data({ '{"type":"midi_in_event","dsl":"c:4","note":60}\n' })
      assert.equals(1, #events)
      assert.equals("c:4", events[1].dsl)
      -- on_message_cb には渡らない（push 専用ディスパッチ）
      assert.equals(0, #fallthrough)

      vim.fn.sockconnect = function() return 0 end
    end)

    it("イベントはリクエスト応答ハンドラに消費されない", function()
      vim.fn.sockconnect = function() return 42 end
      connection = reload_module("lcvgc.connection")
      local events = {}
      connection.on_event("midi_in_event", function(msg) table.insert(events, msg) end)
      connection.connect(5555, function() end)

      local responses = {}
      connection.request({ type = "ping" }, function(msg)
        table.insert(responses, msg)
        return true
      end)

      -- 先にイベント（push）が届いても応答ハンドラは残る
      connection._on_data({ '{"type":"midi_in_event","dsl":"e:4"}\n' })
      assert.equals(1, #events)
      assert.equals(0, #responses)

      -- 続いて本来の応答（success 付き）が届けば応答ハンドラが処理する
      connection._on_data({ '{"success":true}\n' })
      assert.equals(1, #responses)

      vim.fn.sockconnect = function() return 0 end
    end)

    it("分割されたイベント行をバッファリングして結合する", function()
      vim.fn.sockconnect = function() return 42 end
      connection = reload_module("lcvgc.connection")
      local events = {}
      connection.on_event("midi_in_event", function(msg) table.insert(events, msg) end)
      connection.connect(5555, function() end)

      connection._on_data({ '{"type":"midi_in_event","ds' })
      assert.equals(0, #events)
      connection._on_data({ 'l":"g:4"}\n' })
      assert.equals(1, #events)
      assert.equals("g:4", events[1].dsl)

      vim.fn.sockconnect = function() return 0 end
    end)
  end)

  describe("disconnect", function()
    it("接続中なら切断して状態をリセットする", function()
      vim.fn.sockconnect = function() return 42 end
      connection = reload_module("lcvgc.connection")
      connection.connect(5555, function() end)
      assert.is_true(connection.is_connected())

      connection.disconnect()
      assert.is_false(connection.is_connected())

      vim.fn.sockconnect = function() return 0 end
    end)

    it("未接続時は何もしない", function()
      clear_notifications()
      connection.disconnect()
      assert.equals(0, #vim._notifications)
    end)
  end)
end)
