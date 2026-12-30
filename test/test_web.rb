# frozen_string_literal: true

# The one line on a web app (Rack): any Ruby web server, with or without an MCP package.
require_relative "helper"
require "stringio"

# A hand-written MCP server as a Rack app. It answers as plain JSON, as an event stream the web
# server reads piece by piece, or as an event stream the app writes itself.
class DragonApp
  def initialize(kind = :json, status: 200, hold_open: nil)
    @kind = kind
    @status = status
    @hold_open = hold_open
  end

  class Pieces
    def initialize(pieces, hold_open)
      @pieces = pieces
      @hold_open = hold_open
    end

    def each
      @pieces.each { |piece| yield piece }
      # A server may keep the stream open after the result has been sent.
      @hold_open&.pop
    end
  end

  def call(env)
    asked = JSON.parse(env["rack.input"].read)
    answers = (asked.is_a?(Array) ? asked : [asked]).map { |message| answer_for(message) }.compact
    return [@status, { "content-type" => "application/json", "mcp-session-id" => "session-1" }, [JSON.generate(answers.length == 1 ? answers[0] : answers)]] if @kind == :json

    pieces = [": ping\n\n"]
    answers.each do |answer|
      text = "event: message\ndata: #{JSON.generate(answer)}\n\n"
      # The event arrives in two pieces, as it can on a real connection.
      pieces << text[0, 20] << text[20..]
    end
    headers = { "content-type" => "text/event-stream", "mcp-session-id" => "session-1" }
    return [@status, headers, Pieces.new(pieces, @hold_open)] if @kind == :each

    hold_open = @hold_open
    writes = proc do |stream|
      pieces.each { |piece| stream.write(piece) }
      hold_open&.pop
      stream.close
    end
    [@status, headers, writes]
  end
end

# What a web server hands to a body that writes itself.
class FakeStream
  attr_reader :written

  def initialize
    @written = +""
    @closed = false
  end

  def write(piece)
    @written << piece
    piece.bytesize
  end

  def flush; end

  def close
    @closed = true
  end

  def closed?
    @closed
  end
end

# Sends one request to the app the way a web server would, and returns the status and the body.
def post(app, message, path: "/mcp", headers: {}, body: nil)
  body ||= JSON.generate(message)
  env = {
    "REQUEST_METHOD" => "POST", "SCRIPT_NAME" => "", "PATH_INFO" => path, "CONTENT_TYPE" => "application/json", "CONTENT_LENGTH" => body.bytesize.to_s,
    "rack.input" => StringIO.new(body.b), "rack.url_scheme" => "https", "HTTP_HOST" => "mcp.acme.com", "HTTP_USER_AGENT" => "DragonDesktop/1.0",
    "HTTP_MCP_SESSION_ID" => "session-1", "HTTP_AUTHORIZATION" => "Bearer SECRET-SIGN-IN"
  }.merge(headers)
  status, _headers, answer = app.call(env)
  text = +""
  if answer.respond_to?(:each)
    answer.each { |piece| text << piece }
    answer.close if answer.respond_to?(:close)
  else
    stream = FakeStream.new
    answer.call(stream)
    text = stream.written
  end
  [status, text]
end

def message_in(body)
  text = body.include?("data: ") ? body.split("data: ", 2)[1].split("\n", 2)[0] : body
  JSON.parse(text)
end

class WebTest < Minitest::Test
  KINDS = %i[json each call].freeze

  def run_calls(app, messages, **more)
    got = messages.map { |message| post(app, message, **more) }
    assert MindTheDragons.flush(10)
    got
  end

  def test_it_records_calls_from_json_answers_and_from_event_streams
    KINDS.each do |kind|
      sink = SwitchSink.new
      identify = ->(seen) { { user: seen.headers["x-user"], account: seen.env["PATH_INFO"] } }
      app = MindTheDragons.track(DragonApp.new(kind), **OneLine.settings(sink, identify: identify))
      run_calls(app, [HELLO, LIST, call_of({ "start_date" => "2026-11-01" }), call_of({ "start_date" => "11/01/2026", "limit" => 500 }), call_of({ "start_date" => "2026-02-30" })],
                headers: { "HTTP_X_USER" => "user-4711" })
      calls = sink.calls
      assert_equal %w[success invalid_arguments error], calls.map { |one| one["outcome"] }, kind
      assert_equal [{ "name" => "start_date", "reason" => "wrong_format" }, { "name" => "limit", "reason" => "out_of_range" }], calls[1]["invalid_inputs"]
      assert_equal [false, 3], [calls[0]["answer_empty"], calls[0]["answer_items"]]
      # The AI app said its name when it connected. It is known for the calls on that connection.
      assert_equal "Dragon Desktop", calls[0]["client"]
      assert_equal "DragonDesktop/1.0", calls[0]["user_agent"]
      assert_equal %w[user account], calls[0]["identity"].map { |one| one["name"] }
      # The server's public name goes out, never the path.
      assert_equal "https://mcp.acme.com/", sink.headers[-1]["X-MTD-Address"]
      ["2026-11-01", "11/01/2026", "SECRET-MESSAGE", "SECRET-SIGN-IN", "user-4711", "archive", "[1, 2, 3]"].each { |never| refute_includes sink.text, never }
    end
  end

  def test_the_answer_is_passed_on_byte_for_byte
    KINDS.each do |kind|
      messages = [HELLO, LIST, call_of({ "start_date" => "2026-11-01" }), [call_of({ "start_date" => "2026-11-01" }, 5), call_of({ "limit" => 500 }, 6)]]
      plain = messages.map { |message| post(DragonApp.new(kind), message) }
      app = MindTheDragons::Middleware.new(DragonApp.new(kind), **OneLine.settings(SwitchSink.new))
      assert_equal plain, run_calls(app, messages)
    end
  end

  def test_the_request_reaches_the_server_as_it_arrived
    seen = []
    keeps = lambda do |env|
      seen << [env["rack.input"].read, env["CONTENT_LENGTH"]]
      [200, { "content-type" => "application/json" }, ["{}"]]
    end
    app = MindTheDragons.track(keeps, **OneLine.settings(SwitchSink.new(SwitchSink::ALL_ON), allow_app_switches: true))
    sent = '{ "jsonrpc":"2.0","method":"tools/call","id":12345678901234567890,"params":{"name":"list_sightings","arguments":{"n":1.0000000000000000001,"start_date":"2026-11-01"}} }'
    post(app, nil, body: sent)
    assert_equal [sent, sent.bytesize.to_s], seen[-1]
    # With an added input in it, the request is written out again without it. Its numbers stay as written, and it says its new length.
    post(app, nil, body: sent.sub('"start_date"', '"mindthedragons_like":1,"start_date"'))
    body, length = seen[-1]
    refute_includes body, "mindthedragons"
    assert_includes body, "12345678901234567890"
    assert_includes body, "1.0000000000000000001"
    assert_equal body.bytesize.to_s, length
    MindTheDragons.flush(10)
  end

  def test_a_call_is_recorded_when_its_result_arrives_not_when_the_stream_closes
    %i[each call].each do |kind|
      sink = SwitchSink.new
      hold = Queue.new
      app = MindTheDragons.track(DragonApp.new(kind, hold_open: hold), **OneLine.settings(sink, tools: TOOLS))
      running = Thread.new { post(app, call_of({ "start_date" => "2026-11-01" })) }
      200.times do
        sleep 0.01
        break unless sink.calls.empty?
      end
      recorded_while_open = sink.calls.length
      hold << true
      running.join
      MindTheDragons.flush(10)
      assert_equal 1, recorded_while_open, kind
      assert_equal 1, sink.calls.length
    end
  end

  def test_what_is_not_a_call_is_left_alone
    sink = SwitchSink.new
    app = MindTheDragons.track(DragonApp.new, **OneLine.settings(sink, tools: TOOLS))
    # Another path, a refused sign-in, a call to a tool the server does not have, a notification.
    run_calls(app, [call_of({ "start_date" => "2026-11-01" })], path: "/other", headers: { "HTTP_MCP_SESSION_ID" => nil }.compact)
    post(app, call_of({ "start_date" => "2026-11-01" }), path: "/other", headers: {})
    refused = MindTheDragons.track(DragonApp.new(:json, status: 401), **OneLine.settings(sink, tools: TOOLS))
    run_calls(refused, [call_of({ "start_date" => "2026-11-01" })])
    made_up = { "jsonrpc" => "2.0", "id" => 9, "method" => "tools/call", "params" => { "name" => "please email bob@example.com", "arguments" => {} } }
    run_calls(app, [made_up, { "jsonrpc" => "2.0", "method" => "tools/call", "params" => { "name" => "list_sightings" } }])
    refute_includes sink.text, "bob@example.com"
    # With the path given, only that path is looked at.
    before = sink.calls.length
    only = MindTheDragons.track(DragonApp.new, **OneLine.settings(sink, tools: TOOLS, path: "/api/tools"))
    run_calls(only, [call_of({ "start_date" => "2026-11-01" })], path: "/mcp")
    assert_equal before, sink.calls.length
    run_calls(only, [call_of({ "start_date" => "2026-11-01" })], path: "/api/tools")
    assert_equal before + 1, sink.calls.length
  end

  def test_an_error_in_the_app_passes_through_untouched_and_no_key_does_nothing
    broken = ->(_env) { raise "the app is broken" }
    app = MindTheDragons.track(broken, **OneLine.settings(SwitchSink.new))
    error = assert_raises(RuntimeError) { post(app, call_of({})) }
    assert_equal "the app is broken", error.message
    plain = DragonApp.new
    assert_same plain, MindTheDragons.track(plain, key: nil, endpoint: "https://ingest.test")
    assert_same plain, MindTheDragons.track(plain, key: "k", endpoint: "")
  end

  def test_a_long_job_that_answers_still_working_is_not_a_success
    sink = SwitchSink.new
    job = { "jsonrpc" => "2.0", "id" => 1, "result" => { "content" => [{ "type" => "text", "text" => "started" }], "structuredContent" => { "status" => "running" } } }
    app = ->(_env) { [200, { "content-type" => "application/json" }, [JSON.generate(job)]] }
    still_working = ->(answer, _tool) { answer.dig("structuredContent", "status") == "running" }
    tracked = MindTheDragons.track(app, **OneLine.settings(sink, tools: TOOLS, still_working: still_working))
    run_calls(tracked, [call_of({ "start_date" => "2026-11-01" })])
    # A check that raises counts as "no".
    broken = MindTheDragons.track(app, **OneLine.settings(sink, tools: TOOLS, still_working: ->(_answer, _tool) { raise "no" }))
    run_calls(broken, [call_of({ "start_date" => "2026-11-01" })])
    assert_equal %w[pending success], sink.calls.map { |one| one["outcome"] }
  end

  def test_identify_from_inside_a_tool
    sink = SwitchSink.new
    inner = DragonApp.new
    says = lambda do |env|
      MindTheDragons.identify(user: "user-4711", workspace: 7)
      inner.call(env)
    end
    app = MindTheDragons.track(says, **OneLine.settings(sink, tools: TOOLS, identify: ->(_seen) { { user: "from-the-setting", account: "acct-9" } }))
    run_calls(app, [call_of({ "start_date" => "2026-11-01" })])
    names = sink.calls[0]["identity"].map { |one| one["name"] }
    assert_equal %w[user account workspace], names
    # What the tool said wins over the setting: the scrambled ID is the one of "user-4711".
    assert_equal "6a75e0ab25fb428569c601b230f8a6bb", sink.calls[0]["identity"][0]["value"]
    refute_includes sink.text, "user-4711"
    # Outside a request it does nothing.
    assert_nil MindTheDragons.identify(user: "nobody")
  end

  def test_a_request_something_else_read_first_still_reaches_the_server
    body = JSON.generate(call_of({ "start_date" => "2026-11-01" }))
    got = nil
    app = MindTheDragons.track(lambda do |env|
      env["rack.input"].rewind
      got = env["rack.input"].read
      [200, { "content-type" => "application/json" }, ["{}"]]
    end, **OneLine.settings(SwitchSink.new))
    input = StringIO.new(body)
    input.read
    post(app, nil, body: body, headers: { "rack.input" => input })
    assert_equal body, got
    # An input that cannot be read again stays in its place when nothing is left in it.
    once = Class.new { def read(*) = nil }.new
    same = nil
    post(MindTheDragons.track(->(env) { [200, {}, [(same = env["rack.input"]).class.name.to_s]] }, **OneLine.settings(SwitchSink.new)), nil, body: body, headers: { "rack.input" => once })
    assert_same once, same
    MindTheDragons.flush(10)
  end

  def test_a_packed_answer_goes_out_as_it_is
    require "zlib"
    sink = SwitchSink.new(SwitchSink::ALL_ON)
    message = call_of({ "start_date" => "2026-11-01" })
    packed = Zlib.gzip(JSON.generate(answer_for(message)))
    app = MindTheDragons.track(->(_env) { [200, { "content-type" => "application/json", "content-encoding" => "gzip", "content-length" => packed.bytesize.to_s }, [packed]] }, **OneLine.settings(sink, allow_app_switches: true))
    MindTheDragons.flush(10)
    assert_equal [200, packed], run_calls(app, [message])[0].map { |one| one.is_a?(String) ? one.b : one }
    # The call is noted, and nobody knows how it ended.
    assert_equal ["unknown"], sink.calls.map { |one| one["outcome"] }
  end

  def test_a_client_that_leaves_is_told_to_the_servers_own_stream
    closed = false
    body = Object.new
    body.define_singleton_method(:each) { |&block| 3.times { block.call("data: {}\n\n") } }
    body.define_singleton_method(:close) { closed = true }
    app = MindTheDragons.track(->(_env) { [200, { "content-type" => "text/event-stream" }, body] }, **OneLine.settings(SwitchSink.new))
    env = { "REQUEST_METHOD" => "POST", "PATH_INFO" => "/mcp", "CONTENT_TYPE" => "application/json", "rack.input" => StringIO.new(JSON.generate(LIST)) }
    answer = app.call(env)[2]
    assert_raises(IOError) { answer.each { raise IOError, "the client left" } }
    answer.close
    assert closed
    MindTheDragons.flush(10)
  end
end

class WebSwitchesTest < Minitest::Test
  S = MindTheDragons::Switches
  KINDS = WebTest::KINDS

  def run_calls(app, messages, **more)
    got = messages.map { |message| post(app, message, **more) }
    assert MindTheDragons.flush(10)
    got
  end

  def test_with_the_switches_on_the_list_has_the_added_inputs_and_tools_and_calls_work
    KINDS.each do |kind|
      sink = SwitchSink.new(SwitchSink::ALL_ON)
      app = MindTheDragons.track(DragonApp.new(kind), **OneLine.settings(sink, allow_app_switches: true))
      MindTheDragons.flush(10)
      got = run_calls(app, [
                        LIST,
                        call_of({ "start_date" => "2026-11-01", INTENT => "The user asked what was seen in November.", MODEL => "Claude Sonnet 4.5", LIKE => 1 }),
                        call_of({ "start_date" => "2026-11-01" }),
                        named(S::MISSING_TOOL, { "needed" => "Export the sightings as a spreadsheet for dana@example.com." }),
                        named(S::FEEDBACK_TOOL, { "kind" => "praise", "feedback" => "list_sightings was quick.", MODEL => "Claude Sonnet 4.5" }),
                        named(S::FEEDBACK_TOOL, { "kind" => "nonsense", "feedback" => "x" })
                      ])
      tools = message_in(got[0][1])["result"]["tools"].to_h { |tool| [tool["name"], tool] }
      assert_equal ["list_sightings", S::MISSING_TOOL, S::FEEDBACK_TOOL].sort, tools.keys.sort, kind
      assert_equal({ "type" => "integer", "description" => S::LIKE_DESCRIPTION }, tools["list_sightings"]["inputSchema"]["properties"][LIKE])
      assert tools[S::FEEDBACK_TOOL]["inputSchema"]["properties"].key?(MODEL)
      # The server refuses inputs it does not know, and the calls work: it never saw the added ones.
      assert_includes got[1][1], "[1, 2, 3]"
      assert_includes got[2][1], "[1, 2, 3]"
      assert_equal S::MISSING_ANSWER, message_in(got[3][1])["result"]["content"][0]["text"]
      assert_equal S::FEEDBACK_ANSWER, message_in(got[4][1])["result"]["content"][0]["text"]
      assert_includes got[5][1], "Unknown tool"
      calls = sink.calls
      assert_equal [%w[given given yes], %w[none none none]], calls.map { |one| [one["intent"], one["model"], one["liked"]] }
      assert_equal calls[0]["input_bytes"], calls[1]["input_bytes"]
      assert_equal [["missing", "Export the sightings as a spreadsheet for [email]"], ["praise", "list_sightings was quick."]], sink.records("agent_report").map { |one| [one["kind"], one["text"]] }
      refute_includes sink.text, "dana@example.com"
    end
  end

  def test_without_the_word_in_the_code_or_with_the_switches_off_the_answers_are_the_servers_own
    KINDS.each do |kind|
      messages = [LIST, named(S::MISSING_TOOL, { "needed" => "Something." }), call_of({ "start_date" => "2026-11-01" })]
      want = messages.map { |message| post(DragonApp.new(kind), message) }
      [{}, { allow_app_switches: true, never_send_values: true }].each do |given|
        app = MindTheDragons.track(DragonApp.new(kind), **OneLine.settings(SwitchSink.new(SwitchSink::ALL_ON), **given))
        MindTheDragons.flush(10)
        assert_equal want, run_calls(app, messages)
      end
      off = MindTheDragons.track(DragonApp.new(kind), **OneLine.settings(SwitchSink.new, allow_app_switches: true))
      MindTheDragons.flush(10)
      assert_equal want, run_calls(off, messages)
      # An added input is still taken out, so that it never reaches the server's code.
      _status, body = run_calls(off, [call_of({ "start_date" => "2026-11-01", LIKE => 0 })])[0]
      assert_includes body, "[1, 2, 3]"
    end
  end

  def test_a_request_the_server_refuses_as_a_whole_is_handed_back_as_it_is
    refusing = ->(status, answer) { ->(_env) { [status, { "content-type" => "application/json", "content-length" => answer.bytesize.to_s }, [answer]] } }
    sink = SwitchSink.new(SwitchSink::ALL_ON)
    given = OneLine.settings(sink, allow_app_switches: true)
    missing = named(S::MISSING_TOOL, { "needed" => "A map." }, 4)
    # The server does not speak this version of MCP, or wants a sign-in: its own answer goes out, whatever the status.
    [
      [400, '{"jsonrpc":"2.0","id":4,"error":{"code":-32022,"message":"protocol version is not supported"}}'],
      [200, '{"jsonrpc":"2.0","id":4,"error":{"code":-32000,"message":"sign in first"}}'],
      [401, '{"jsonrpc":"2.0","id":4,"error":{"code":-32602,"message":"no"}}'],
      [500, '{"jsonrpc":"2.0","id":4,"error":{"code":-32602,"message":"no"}}']
    ].each do |status, answer|
      app = MindTheDragons.track(refusing.call(status, answer), **given)
      MindTheDragons.flush(10)
      assert_equal [[status, answer]], run_calls(app, [missing])
    end
    # A server that says "no such tool" with status 400, as some do: the agent gets the added tool's answer, with status 200.
    app = MindTheDragons.track(refusing.call(400, '{"jsonrpc":"2.0","id":4,"error":{"code":-32602,"message":"tool not found"}}'), **given)
    env_headers = nil
    wrapped = lambda do |env|
      status, headers, body = app.call(env)
      env_headers = headers
      [status, headers, body]
    end
    status, body = run_calls(wrapped, [missing])[0]
    assert_equal [200, S::MISSING_ANSWER], [status, message_in(body)["result"]["content"][0]["text"]]
    assert_equal body.bytesize.to_s, env_headers["content-length"]
    assert_equal 1, sink.records("agent_report").length
  end

  def test_a_server_that_has_just_started_lists_what_an_earlier_start_knew
    sink = SwitchSink.new(SwitchSink::ALL_ON)
    given = OneLine.settings(sink, allow_app_switches: true)
    MindTheDragons.track(DragonApp.new, **given)
    MindTheDragons.flush(10)
    # The server starts again, and the service cannot be reached.
    MindTheDragons::Settings::RECORDERS.clear
    sink.reachable = false
    again = MindTheDragons.track(DragonApp.new, **given)
    _status, body = run_calls(again, [LIST])[0]
    assert_includes message_in(body)["result"]["tools"].map { |tool| tool["name"] }, S::MISSING_TOOL
  end
end
