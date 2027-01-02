# frozen_string_literal: true

# The server's introduction ("instructions"). While reasons, likes, what is missing or feedback is
# on, our sentences that ask for them follow the server's own opening, and its own text stays as it is.
require_relative "helper"

class IntroductionTest < Minitest::Test
  S = MindTheDragons::Switches
  OWN = "Dragons lists sightings. Call list_sightings first."
  ALL = { "intent" => true, "like" => true, "missing" => true, "feedback" => true }.freeze
  OURS = S.introduction_text(ALL)
  METHODS = ["initialize", "server/discover"].freeze

  # An answer the web server reads piece by piece.
  class Pieces
    def initialize(pieces)
      @pieces = pieces
    end

    def each(&block)
      @pieces.each(&block)
    end
  end

  def asking(method, id = 1)
    { "jsonrpc" => "2.0", "id" => id, "method" => method, "params" => { "clientInfo" => { "name" => "Dragon Desktop" } } }
  end

  # The answer of a server with no tracking code in it, as it writes it: with spaces, and with a number no reader keeps by itself.
  def written(introduction = JSON.generate(OWN), capabilities: '{"tools":{}}')
    text = introduction.nil? ? "" : "\"instructions\": #{introduction}, "
    "{\"jsonrpc\":\"2.0\", \"id\":1, \"result\":{\"protocolVersion\":\"2025-11-25\",\"capabilities\":#{capabilities},#{text}\"ttl\":1.0000000000000000001}}"
  end

  def app(answer, kind, status: 200)
    lambda do |_env|
      next [status, { "content-type" => "application/json", "content-length" => answer.bytesize.to_s }, [answer]] if kind == :json

      pieces = ["event: message\nda", "ta: #{answer}\n\n"]
      body = { list: pieces, each: Pieces.new(pieces), call: proc { |stream| pieces.each { |piece| stream.write(piece) } } }[kind]
      [status, { "content-type" => "text/event-stream" }, body]
    end
  end

  # What an AI app gets for one request: the whole body, as it was written.
  def body_of(app, message)
    env = { "REQUEST_METHOD" => "POST", "PATH_INFO" => "/mcp", "CONTENT_TYPE" => "application/json", "rack.input" => StringIO.new(JSON.generate(message)) }
    _status, headers, body = app.call(env)
    out = StringIO.new
    body.respond_to?(:each) ? body.each { |piece| out.write(piece) } : body.call(out)
    assert_equal headers["content-length"], out.string.bytesize.to_s if headers.key?("content-length")
    out.string.dup.force_encoding("UTF-8")
  end

  def payload(body)
    body.include?("data: ") ? body.split("data: ", 2)[1].split("\n", 2)[0] : body
  end

  def introduced(server, method = "initialize")
    JSON.parse(payload(body_of(server, asking(method))))["result"]["instructions"]
  end

  def tracked(server, on, **more)
    sink = SwitchSink.new(SwitchSink::NONE_ON.merge(on))
    out = MindTheDragons.track(server, **OneLine.settings(sink, **{ allow_app_switches: true }.merge(more)))
    MindTheDragons.flush(10)
    [out, sink]
  end

  def test_the_words_in_the_shared_list
    words = Cases.file("introduction-cases.json")
    assert_equal words["likeDescription"], S::LIKE_DESCRIPTION
    assert_equal 16, words["introductions"].length
    words["introductions"].each do |one|
      text = S.introduction_text(one["on"].to_h { |name| [name, true] })
      one["text"].nil? ? assert_nil(text) : assert_equal(one["text"], text)
    end
  end

  def test_each_switch_adds_its_own_sentences_after_the_servers_own_however_the_server_answers
    [ALL, { "intent" => true }, { "like" => true }, { "missing" => true }, { "feedback" => true }].each do |on|
      %i[json list each call].each do |kind|
        server, sink = tracked(app(written, kind), on)
        METHODS.each do |method|
          body = body_of(server, asking(method))
          result = JSON.parse(payload(body))["result"]
          assert_equal "#{OWN}\n\n#{S.introduction_text(on)}", result["instructions"]
          # Everything else stays: the names, their order, and the numbers as they were written.
          assert_equal %w[protocolVersion capabilities instructions ttl], result.keys
          assert_includes body, '"ttl":1.0000000000000000001'
        end
        # A connection is not a call.
        MindTheDragons.flush(10)
        assert_equal [], sink.bodies
      end
    end
  end

  def test_in_a_longer_text_ours_go_after_the_opening_and_not_a_letter_of_it_is_changed
    places = Cases.file("introduction-cases.json")["places"]
    assert_equal 19, places.length
    places.each do |one|
      result = { "capabilities" => { "tools" => {} }, "instructions" => one["opening"] + one["rest"] }
      want = [one["opening"], OURS, one["rest"]].reject(&:empty?).join("\n\n")
      assert_equal want, S.introduction_with_additions(result, ALL, {})["instructions"], one["what"]
    end
  end

  def test_a_server_with_no_introduction_gets_ours_alone
    [nil, "null", '""'].each do |given|
      server, = tracked(app(written(given), :json), ALL)
      assert_equal OURS, introduced(server)
    end
  end

  def test_the_answer_is_left_alone_byte_for_byte
    error = '{"jsonrpc":"2.0", "id":1, "error":{"code":-32602,"message":"no"}}'
    own_tool = [{ "name" => S::MISSING_TOOL, "description" => "The server's own tool.", "inputSchema" => { "type" => "object" } }]
    [
      [written, {}, {}], [written, { "model" => true }, {}], [written, ALL, { allow_app_switches: false }], [written, ALL, { never_send_values: true }],
      [written(capabilities: '{"prompts":{}}'), ALL, {}], [written(capabilities: '{"tools":true}'), ALL, {}], [written(capabilities: "null"), ALL, {}],
      [written("7"), ALL, {}], [written('["a"]'), ALL, {}], [error, ALL, {}], [written, { "missing" => true }, { tools: own_tool }]
    ].each do |answer, on, more|
      %i[json each].each do |kind|
        server, = tracked(app(answer, kind), on, **more)
        METHODS.each { |method| assert_equal body_of(app(answer, kind), asking(method)), body_of(server, asking(method)) }
      end
    end
    # A server that refused the request introduces itself to nobody.
    server, = tracked(app(written, :json, status: 400), ALL)
    assert_equal written, body_of(server, asking("initialize"))
  end

  def test_a_server_with_a_tool_named_like_ours_is_asked_about_the_rest
    own_tool = [{ "name" => S::FEEDBACK_TOOL, "description" => "The server's own tool.", "inputSchema" => { "type" => "object" } }]
    server, = tracked(app(written, :json), ALL, tools: own_tool)
    assert_equal "#{OWN}\n\n#{S.introduction_text(ALL.merge("feedback" => false))}", introduced(server)
  end

  def test_the_answer_to_a_call_that_looks_like_an_introduction_is_not_touched
    server, = tracked(app(written, :json), ALL)
    call = call_of({ "note" => "x" }).merge("initialize" => "server/discover")
    assert_equal written, body_of(server, call)
    MindTheDragons.flush(10)
  end

  def test_over_standard_input_and_output
    [ALL, {}].each do |on|
      sink = SwitchSink.new(SwitchSink::NONE_ON.merge(on))
      given = OneLine.settings(sink, allow_app_switches: true)
      MindTheDragons.track_stdio(input: StringIO.new, output: StringIO.new, **given)
      MindTheDragons.flush(10)
      out = StringIO.new
      asked = [asking("initialize"), { "jsonrpc" => "2.0", "method" => "notifications/initialized" }, asking("server/discover")]
      reader, writer = MindTheDragons.track_stdio(input: StringIO.new(asked.map { |one| JSON.generate(one) + "\n" }.join), output: out, **given)
      while (line = reader.gets)
        writer.puts(written) if JSON.parse(line).key?("id")
      end
      MindTheDragons.flush(10)
      if on.empty?
        assert_equal "#{written}\n" * 2, out.string
      else
        assert_equal ["#{OWN}\n\n#{OURS}"] * 2, out.string.lines.map { |one| JSON.parse(one)["result"]["instructions"] }
        assert_includes out.string, '"ttl":1.0000000000000000001'
      end
      assert_equal [], sink.bodies
    end
  end

  def test_a_server_that_has_just_started_introduces_itself_with_what_an_earlier_start_knew
    sink = SwitchSink.new(SwitchSink::NONE_ON.merge(ALL))
    given = OneLine.settings(sink, allow_app_switches: true)
    MindTheDragons.track(app(written, :json), **given)
    MindTheDragons.flush(10)
    MindTheDragons::Settings::RECORDERS.clear
    sink.reachable = false
    again = MindTheDragons.track(app(written, :json), **given)
    assert_equal "#{OWN}\n\n#{OURS}", introduced(again)
    MindTheDragons.flush(10)
  end
end
