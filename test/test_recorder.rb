# frozen_string_literal: true

# The recorder: what it keeps, what it sends, and what it never sends.
require_relative "helper"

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
    [["", "https://ingest.test"], ["k", "file:///etc/passwd"], ["k", ""]].each do |key, endpoint|
      silent = Sink.new
      none = MindTheDragons::Recorder.new(key, endpoint, send: silent.method(:send_one))
      none.record(tool: "list_sightings", outcome: "success")
      none.flush
      assert_equal [], silent.requests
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
end
