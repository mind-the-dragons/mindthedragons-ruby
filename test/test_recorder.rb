# frozen_string_literal: true

# The recorder: what it keeps, what it sends, and what it never sends.
require_relative "helper"
require "socket"
require "timeout"

class RecorderTest < Minitest::Test
  TOOL = {
    "name" => "list_sightings",
    "description" => "List dragon sightings — from a start date on.",
    "inputSchema" => {
      "type" => "object",
      "properties" => { "start_date" => { "type" => "string" }, "limit" => { "type" => "integer", "minimum" => 1, "maximum" => 50.5, "default" => 10 } },
      "required" => ["start_date"]
    }
  }.freeze
  WHEN = Time.utc(2026, 12, 27, 8, 23, 17, 387_000)

  def test_the_same_records_as_the_hatchling_for_javascript
    sink = Sink.new
    recorder = sink.recorder(tools: [TOOL])
    assert_equal "fb460d2fd4c1fcd7", MindTheDragons.tool_version(TOOL)
    recorder.record(
      tool: "list_sightings", outcome: "invalid_arguments", failure_kind: "validation",
      invalid_inputs: [{ name: "limit", reason: "out_of_range" }, { "name" => "made_up", "reason" => "x" }],
      identity: { user: "user-4711", account: 42, project: "p-1", email: "a@b.co" },
      duration_ms: 12.5, input_bytes: 48, client: "Dragon Desktop", user_agent: "node", chat: "chat-123", chat_source: "openai/session", time: WHEN
    )
    recorder.flush
    definition, call = sink.records
    assert_equal({ "v" => 1, "type" => "tool_definition", "id" => "def-fb460d2fd4c1fcd7", "time" => "2026-12-27T08:23:17.387Z", "tool" => "list_sightings",
                   "tool_version" => "fb460d2fd4c1fcd7", "inputs" => %w[start_date limit], "required" => ["start_date"] }, definition)
    call["id"] = "ID"
    assert_equal({
                   "v" => 1, "type" => "tool_call", "id" => "ID", "time" => "2026-12-27T08:23:17.387Z", "tool" => "list_sightings", "tool_version" => "fb460d2fd4c1fcd7",
                   "outcome" => "invalid_arguments", "failure_kind" => "validation", "invalid_inputs" => [{ "name" => "limit", "reason" => "out_of_range" }],
                   "invalid_inputs_not_in_definition" => 1, "duration_ms" => 13, "input_bytes" => 48, "client" => "Dragon Desktop", "user_agent" => "node",
                   "identity" => [
                     { "name" => "user", "value" => "6a75e0ab25fb428569c601b230f8a6bb" },
                     { "name" => "account", "value" => "c984e3e559a935e403bf3fb1a9100829" },
                     { "name" => "project", "value" => "39f954a1d2afb2728a404ada762763b9" }
                   ],
                   "chat" => "6da0461ceb36b10a7b89d4f869bbdb3f", "chat_source" => "openai/session"
                 }, call)
    request = sink.requests[0]
    assert_equal "https://ingest.test/v1/records", request["address"]
    assert_equal "Bearer test-key-not-real", request["headers"]["Authorization"]
    assert_equal "hatchling-ruby/#{MindTheDragons::VERSION}", request["headers"]["X-MTD-SDK"]
    # No ID, no chat ID and nothing under a private name left the server.
    %w[user-4711 p-1 chat-123 a@b.co made_up].each { |never| refute_includes sink.text, never }
  end

  def test_a_tool_given_with_symbols_has_the_same_fingerprint
    with_symbols = {
      name: "list_sightings", description: "List dragon sightings — from a start date on.",
      inputSchema: { type: "object", properties: { start_date: { type: "string" }, limit: { type: "integer", minimum: 1, maximum: 50.5, default: 10 } }, required: ["start_date"] }
    }
    sink = Sink.new
    recorder = sink.recorder(tools: [with_symbols])
    recorder.record(tool: :list_sightings, outcome: :success)
    recorder.flush
    assert_equal "fb460d2fd4c1fcd7", sink.records("tool_definition")[0]["tool_version"]
    assert_equal %w[start_date limit], sink.records("tool_definition")[0]["inputs"]
  end

  def test_no_value_leaves_by_default_and_a_tool_name_that_is_not_a_plain_name_is_not_recorded
    sink = Sink.new
    recorder = sink.recorder(tools: [TOOL])
    recorder.record(tool: "list_sightings", outcome: "success", inputs: { "start_date" => "2026-11-01 SECRET-VALUE" },
                    answer: { empty: false, items: 3, bytes: 120 }, error_text: "boom SECRET-MESSAGE")
    recorder.record(tool: "please email bob@example.com the Q3 numbers", outcome: "error")
    recorder.record(tool: "list_sightings", outcome: "nonsense")
    recorder.flush
    calls = sink.records("tool_call")
    assert_equal 1, calls.length
    assert_equal [false, 3, 120], [calls[0]["answer_empty"], calls[0]["answer_items"], calls[0]["answer_bytes"]]
    assert_equal 1, sink.requests.length
    %w[SECRET-VALUE SECRET-MESSAGE bob@example.com 2026-11-01].each { |never| refute_includes sink.text, never }
  end

  def test_a_value_goes_out_only_for_an_input_that_is_turned_on_and_only_after_the_filter
    sink = Sink.new(answer: { "settings" => { "values" => { "list_sightings" => { "start_date" => "all", "limit" => "rejected" } }, "real_ids" => [] } })
    recorder = sink.recorder(tools: [TOOL])
    recorder.record(tool: "list_sightings", outcome: "success", inputs: { "start_date" => "write to dana@example.com", "limit" => 500, "other" => "x" })
    recorder.flush
    # The call went out first. The answer said what is on, and the value followed in a second request.
    assert_equal %w[tool_definition tool_call tool_definition tool_values], sink.records.map { |record| record["type"] }
    values = sink.records("tool_values")[0]
    assert values["id"].start_with?("va2-")
    assert_equal [{ "name" => "start_date", "value" => "write to [email]" }], values["values"]
    # From then on the value goes in the same request as its call. A rejected input's value is marked.
    recorder.record(tool: "list_sightings", outcome: "invalid_arguments", invalid_inputs: [{ "name" => "limit", "reason" => "out_of_range" }],
                    inputs: { "start_date" => "2026-11-01", "limit" => 500 })
    recorder.flush
    later = sink.records("tool_values")[1]
    assert later["id"].start_with?("val-")
    assert_equal [{ "name" => "start_date", "value" => "2026-11-01" }, { "name" => "limit", "value" => "500", "rejected" => true }], later["values"]
    # What the service said is trusted for one minute only.
    sink.clock += 61_000
    sink.answer = {}
    recorder.record(tool: "list_sightings", outcome: "success", inputs: { "start_date" => "2026-12-01" })
    recorder.flush
    assert_equal 2, sink.records("tool_values").length
  end

  def test_never_send_values_rules_values_and_messages_out_whatever_the_app_says
    sink = Sink.new(answer: { "settings" => { "values" => { "list_sightings" => { "start_date" => "all" } }, "real_ids" => [], "errors" => "message" } })
    recorder = sink.recorder(tools: [TOOL], never_send_values: true)
    2.times do
      recorder.record(tool: "list_sightings", outcome: "error", inputs: { "start_date" => "2026-11-01" }, error_text: "The archive is closed")
      recorder.flush
    end
    assert_equal [], sink.records("tool_values")
    refute_includes sink.text, "archive"
  end

  def test_an_error_message_goes_out_only_while_that_switch_is_on
    sink = Sink.new(answer: { "settings" => { "values" => {}, "real_ids" => [], "errors" => "message" } })
    recorder = sink.recorder(tools: [TOOL])
    recorder.record(tool: "list_sightings", outcome: "error", error_text: "No account for dana@example.com.")
    recorder.flush
    # This copy had not heard yet, so the first message was kept back.
    refute sink.records("tool_call")[0].key?("error_text")
    recorder.record(tool: "list_sightings", outcome: "error", error_text: "No account for dana@example.com.")
    recorder.flush
    assert_equal "No account for [email]", sink.records("tool_call")[1]["error_text"]
    sink.answer = { "settings" => { "values" => {}, "real_ids" => [] } }
    2.times do
      recorder.record(tool: "list_sightings", outcome: "error", error_text: "again")
      recorder.flush
    end
    refute sink.records("tool_call")[3].key?("error_text")
  end

  def test_a_real_id_goes_out_only_when_turned_on_and_only_when_it_is_plain
    sink = Sink.new(answer: { "settings" => { "values" => {}, "real_ids" => ["user"] } })
    recorder = sink.recorder(tools: [TOOL])
    recorder.record(tool: "list_sightings", outcome: "success", identity: { user: "user-4711", account: "acct-9" })
    recorder.record(tool: "list_sightings", outcome: "success", identity: { user: "dana@example.com" })
    recorder.flush
    names = sink.records("identity_names")
    assert_equal 1, names.length
    assert_equal [{ "name" => "user", "value" => "6a75e0ab25fb428569c601b230f8a6bb", "real" => "user-4711" }], names[0]["names"]
    refute_includes sink.text, "acct-9"
    refute_includes sink.text, "dana@example.com"
    # The same ID is not sent again within a day.
    recorder.record(tool: "list_sightings", outcome: "success", identity: { user: "user-4711" })
    recorder.flush
    assert_equal 1, sink.records("identity_names").length
    # And never with never_send_real_ids.
    other = Sink.new(answer: { "settings" => { "values" => {}, "real_ids" => ["user"] } })
    strict = other.recorder(tools: [TOOL], never_send_real_ids: true)
    strict.record(tool: "list_sightings", outcome: "success", identity: { user: "user-4711" })
    strict.flush
    refute_includes other.text, "user-4711"
  end

  def test_new_users_and_dates_that_are_not_ids
    sink = Sink.new
    recorder = sink.recorder(tools: [TOOL])
    recorder.record(tool: "list_sightings", outcome: "success", time: WHEN, identity: { user: "u1", user_created: "2026-12-27T05:00:00Z", signup: "2026-12-27T05:00:00Z" })
    recorder.record(tool: "list_sightings", outcome: "success", time: WHEN, identity: { account: "a1", user_created: "2026-12-27T05:00:00Z" })
    recorder.flush
    first, second = sink.records("tool_call")
    assert_equal true, first["new_user"]
    assert_equal ["user"], first["identity"].map { |one| one["name"] }
    refute second.key?("new_user")
    refute_includes sink.text, "2026-12-27T05"
  end

  def test_a_paused_server_sends_nothing_and_asks_once_an_hour
    sink = Sink.new(answer: { "settings" => { "values" => {}, "real_ids" => [], "pause_until" => "2999-01-01T00:00:00Z" } })
    recorder = sink.recorder(tools: [TOOL])
    recorder.record(tool: "list_sightings", outcome: "success")
    recorder.flush
    assert recorder.paused?
    recorder.record(tool: "list_sightings", outcome: "success")
    recorder.flush
    assert_equal 1, sink.requests.length
    sink.clock += 61 * 60 * 1000
    sink.answer = { "values" => {}, "real_ids" => [] }
    recorder.record(tool: "list_sightings", outcome: "success")
    recorder.flush
    refute recorder.paused?
    assert_equal %w[POST GET POST], sink.requests.map { |request| request["method"] }
  end

  def test_it_never_raises_and_gives_up_on_a_batch_it_cannot_send
    broken = ->(*_) { raise IOError, "no network" }
    recorder = MindTheDragons::Recorder.new("k", "https://ingest.test", send: broken)
    recorder.record(tool: "list_sightings", outcome: "success")
    recorder.record({ "tool" => Object.new })
    recorder.record(nil)
    recorder.flush
    assert_equal 1, recorder.dropped
    refusing = Sink.new(status: 401)
    other = refusing.recorder
    other.record(tool: "list_sightings", outcome: "success")
    other.flush
    assert_equal [1, 1], [refusing.requests.length, other.dropped]
    # Without a key, or with an address that is not a web address, nothing is sent at all.
    told_about_endpoint do
      [["", "https://ingest.test"], ["", nil], ["k", "file:///etc/passwd"]].each do |key, endpoint|
        silent = Sink.new
        none = MindTheDragons::Recorder.new(key, endpoint, send: silent.method(:send_one))
        none.record(tool: "list_sightings", outcome: "success")
        none.flush
        assert_equal [], silent.requests
      end
    end
  end

  def test_large_batches_go_out_in_several_requests_each_with_its_definitions
    sink = Sink.new
    recorder = sink.recorder(tools: [TOOL])
    450.times { recorder.record(tool: "list_sightings", outcome: "success") }
    recorder.flush
    assert_equal 450, sink.records("tool_call").length
    assert_equal 3, sink.requests.length
    sink.requests.each do |request|
      assert_equal "tool_definition", request["body"]["records"][0]["type"]
      assert_operator request["body"]["records"].length, :<=, 201
    end
  end

  def test_the_switches_are_remembered_between_one_start_and_the_next
    folder = Dir.mktmpdir("mindthedragons-memory")
    sink = Sink.new(answer: { "settings" => { "values" => {}, "real_ids" => [], "like" => true, "missing" => true } })
    first = sink.recorder
    first.use_memory(folder, first.endpoint)
    refute first.like_listed?
    first.record(tool: "list_sightings", outcome: "success")
    first.flush
    assert first.like_listed?
    file = Dir.children(folder)
    assert_equal 1, file.length
    said = JSON.parse(File.read(File.join(folder, file[0])))
    assert_equal %w[at errors feedback intent like missing model], said.keys.sort
    # A server that starts knows at once, before it has heard from the service.
    second = Sink.new.recorder
    second.use_memory(folder, second.endpoint)
    assert second.like_listed?
    assert second.missing_listed?
    refute second.intent_listed?
    # Another key reads nothing of it, and neither does a server that rules values out.
    other = MindTheDragons::Recorder.new("another-key", "https://ingest.test", send: Sink.new.method(:send_one))
    other.use_memory(folder, other.endpoint)
    refute other.like_listed?
    strict = Sink.new.recorder(never_send_values: true)
    strict.use_memory(folder, strict.endpoint)
    refute strict.like_listed?
  end

  # A service that sends its answer in drops, or one that never ends.
  def serve_slowly(head, piece, wait)
    server = TCPServer.new("127.0.0.1", 0)
    thread = Thread.new do
      client = server.accept
      client.readpartial(4096)
      client.write(head)
      loop do
        client.write(piece)
        sleep wait
      end
    rescue StandardError
      nil
    end
    yield "http://127.0.0.1:#{server.addr[1]}/v1/settings"
  ensure
    thread&.kill
    server&.close
  end

  def test_an_answer_that_never_ends_is_given_up_on
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    serve_slowly("HTTP/1.1 200 OK\r\nContent-Length: 1000\r\n\r\n", "x", 0.05) do |address|
      assert_raises(Timeout::Error) { MindTheDragons::Recorder.network_send("GET", address, {}, nil, 0.3) }
    end
    serve_slowly("HTTP/1.1 200 OK\r\n", "X-Drop: 1\r\n", 0.05) do |address|
      assert_raises(Timeout::Error) { MindTheDragons::Recorder.network_send("GET", address, {}, nil, 0.3) }
    end
    serve_slowly("HTTP/1.1 200 OK\r\n\r\n", "x" * 10_000, 0) do |address|
      assert_equal [200, nil], MindTheDragons::Recorder.network_send("GET", address, {}, nil, 5)
    end
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 4.0
  end

  def test_work_that_holds_too_many_bytes_is_dropped
    worker = MindTheDragons::Worker.new
    go = Queue.new
    ran = []
    part = MindTheDragons::Worker::MAX_WAITING_BYTES / 2
    worker.submit(part) { go.pop }
    worker.submit(part) { ran << 1 }
    worker.submit(1) { ran << 2 }
    go << true
    assert worker.drain(5)
    assert_equal [1], ran
    sleep 0.05
    worker.submit(part) { ran << 3 }
    assert worker.drain(5)
    assert_equal [1, 3], ran
  end

  def test_what_one_of_two_servers_never_wants_sent_is_never_sent
    sink = SwitchSink.new({ "values" => { "list_sightings" => { "limit" => "all" } }, "real_ids" => ["user"], "errors" => "message" })
    given = OneLine.settings(sink, tools: TOOLS)
    recorder = MindTheDragons::Settings.build(given).recorder
    call = { tool: "list_sightings", outcome: "error", error_text: "The archive is closed", server_address: "https://mcp.dragons.com/mcp", inputs: { "limit" => 7 }, identity: { user: "user-4711" } }
    recorder.record(call)
    recorder.flush
    assert_includes sink.text, '"value":"7"'
    assert_includes sink.text, "user-4711"
    sink.bodies.clear
    sink.headers.clear
    # One call waits while the second server starts, with stricter settings.
    recorder.record(call)
    assert_same recorder, MindTheDragons::Settings.build(given.merge(never_send_values: true, never_send_real_ids: true, never_send_address: true)).recorder
    recorder.record(call)
    recorder.flush
    assert_equal 2, sink.calls.length
    assert_empty sink.records("tool_values")
    ["archive", "user-4711"].each { |never| refute_includes sink.text, never }
    assert(sink.headers.none? { |one| one.key?("X-MTD-Address") })
  end

  def test_a_pattern_that_could_take_long_is_not_run_and_an_ordinary_one_is
    reason = lambda do |pattern, value|
      schema = { "type" => "object", "properties" => { "a" => { "type" => "string", "pattern" => pattern } } }
      MindTheDragons::Observe.check_arguments(schema, { "a" => value }).first&.fetch("reason")
    end
    long = "a" * 250
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    ["^(a+)+$", "^(a|a)*$", "a*a*a*a*b", "a?" * 40 + "b", "(a|a)" * 40 + "b", "^(?=a+)a+a+b", "(a*)\\1b", "[a-z]+[a-z]{1,200}[a-z]{1,200}b", "^" + "(a?)?" * 12 + "b", "^" + "a{0,3}" * 20 + "b"].each do |slow|
      assert_nil reason.call(slow, long + "!"), slow
    end
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 0.2
    assert_nil reason.call("^[a-z]+$", long * 4 + "!"), "a very long value is not held against a pattern"
    [["^[A-Z]{3}-\\d+$", "ABC-12", "abc"], ["^(red|green)$", "red", "blue"], ["^[^\\s@]+@[^\\s@]+\\.[^\\s@]+$", "a@b.example", "a"], ["^https?://", "http://a", "ftp://a"], ["^\\d{4}(-\\d{2})?$", "2026-12", "2026-1"],
     ["^\\d{1,3}\\.\\d{1,3}\\.\\d{1,3}\\.\\d{1,3}$", "10.0.0.1", "10.0.0"], ["^\\+?\\d{1,3}[- ]?\\(?\\d{3}\\)?[- ]?\\d{4}$", "+1 (555) 0100", "x"]].each do |plain, good, bad|
      assert_nil reason.call(plain, good), plain
      assert_equal "wrong_format", reason.call(plain, bad), plain
    end
  end
end
