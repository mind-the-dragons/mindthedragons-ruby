# frozen_string_literal: true

# The one line on a server of the fast-mcp package. The package itself is not needed here: a
# small server with the same two methods stands in for it.
require_relative "helper"

module FastMcp
  class Server
    attr_accessor :transport
    attr_reader :sent

    def initialize
      @sent = []
      @transport = nil
    end

    def handle_request(json_str, headers: {})
      message = JSON.parse(json_str)
      answer = answer_for(message)
      return nil if answer.nil?

      # fast-mcp hands its answer on with names that are symbols.
      send_response(JSON.parse(JSON.generate(answer), symbolize_names: true))
    end

    def create_filtered_copy(_request)
      self.class.new
    end

    private

    def send_response(response)
      @sent << response
      response
    end
  end
end

class FastMcpTest < Minitest::Test
  S = MindTheDragons::Switches

  def ask(server, message, headers = { "user-agent" => "DragonDesktop/1.0", "host" => "mcp.acme.com", "x-forwarded-proto" => "https" })
    server.handle_request(JSON.generate(message), headers: headers)
  end

  def test_it_records_calls_and_hands_the_servers_own_answer_on
    sink = SwitchSink.new
    server = FastMcp::Server.new
    assert_same server, MindTheDragons.track(server, **OneLine.settings(sink, identify: ->(seen) { { account: seen.headers["host"] } }))
    plain = FastMcp::Server.new
    [HELLO, LIST, call_of({ "start_date" => "2026-11-01" }), call_of({ "start_date" => "11/01/2026", "limit" => 500 }, 2)].each do |message|
      assert_equal ask(plain, message), ask(server, message)
    end
    assert MindTheDragons.flush(10)
    assert_equal plain.sent, server.sent
    assert_equal %w[success invalid_arguments], sink.calls.map { |one| one["outcome"] }
    assert_equal "DragonDesktop/1.0", sink.calls[0]["user_agent"]
    assert_equal ["account"], sink.calls[0]["identity"].map { |one| one["name"] }
    assert_equal "https://mcp.acme.com/", sink.headers[-1]["X-MTD-Address"]
    ["2026-11-01", "SECRET-MESSAGE", "[1, 2, 3]"].each { |never| refute_includes sink.text, never }
    # A second line for the same server changes nothing: every call is still recorded once.
    MindTheDragons.track(server, **OneLine.settings(sink))
    ask(server, call_of({ "start_date" => "2026-11-01" }, 3))
    MindTheDragons.flush(10)
    assert_equal 3, sink.calls.length
  end

  # A server that says it has tools, and introduces itself.
  class Introducing < FastMcp::Server
    private

    def answer_for(message)
      { "jsonrpc" => "2.0", "id" => message["id"], "result" => { "capabilities" => { "tools" => { "listChanged" => true } }, "instructions" => "Ask for dragons." } }
    end
  end

  def test_the_servers_introduction_has_our_sentences_after_its_own_while_the_switches_are_on
    [SwitchSink::ALL_ON, SwitchSink::NONE_ON].each do |on|
      sink = SwitchSink.new(on)
      server = Introducing.new
      MindTheDragons.track(server, **OneLine.settings(sink, allow_app_switches: true))
      MindTheDragons.flush(10)
      want = on["intent"] ? "Ask for dragons.\n\n#{S.introduction_text(on)}" : "Ask for dragons."
      [HELLO, HELLO.merge("method" => "server/discover")].each do |message|
        ask(server, message)
        assert_equal want, MindTheDragons::Plain.of(server.sent[-1])["result"]["instructions"]
      end
      MindTheDragons.flush(10)
      assert_equal [], sink.bodies
    end
  end

  def test_the_switches_and_a_copy_of_the_server
    sink = SwitchSink.new(SwitchSink::ALL_ON)
    server = FastMcp::Server.new
    MindTheDragons.track(server, **OneLine.settings(sink, allow_app_switches: true))
    MindTheDragons.flush(10)
    copy = server.create_filtered_copy(nil)
    listed = ask(copy, LIST)
    names = listed["result"]["tools"].map { |tool| tool["name"] }
    assert_equal ["list_sightings", S::MISSING_TOOL, S::FEEDBACK_TOOL], names
    assert_includes JSON.generate(ask(copy, call_of({ "start_date" => "2026-11-01", LIKE => 1, INTENT => "To see what was seen." }, 2))), "[1, 2, 3]"
    told = ask(copy, named(S::FEEDBACK_TOOL, { "kind" => "problem", "feedback" => "list_sightings was slow." }, 3))
    assert_equal S::FEEDBACK_ANSWER, told["result"]["content"][0]["text"]
    assert MindTheDragons.flush(10)
    assert_equal [%w[given none yes]], sink.calls.map { |one| [one["intent"], one["model"], one["liked"]] }
    assert_equal [["problem", "list_sightings was slow."]], sink.records("agent_report").map { |one| [one["kind"], one["text"]] }
  end
end
