# frozen_string_literal: true

# The one line for a server over standard input and output.
require_relative "helper"
require "stringio"

class StdioTest < Minitest::Test
  S = MindTheDragons::Switches

  # Runs a hand-written server over a reader and a writer: it reads a line, answers, and reads the next.
  def serve(reader, writer)
    while (line = reader.gets)
      asked = JSON.parse(line)
      MindTheDragons.identify(user: "user-4711") if asked.is_a?(Hash) && asked["method"] == "tools/call"
      answers = (asked.is_a?(Array) ? asked : [asked]).map { |message| answer_for(message) }.compact
      next if answers.empty?

      writer.puts(JSON.generate(answers.length == 1 ? answers[0] : answers))
      writer.flush
    end
  end

  def lines_for(messages)
    messages.map { |message| message.is_a?(String) ? message : JSON.generate(message) }.join("\n") + "\n"
  end

  def run_server(messages, **given)
    out = StringIO.new
    reader, writer = MindTheDragons.track_stdio(input: StringIO.new(lines_for(messages)), output: out, **given)
    serve(reader, writer)
    assert MindTheDragons.flush(10)
    out.string
  end

  def test_it_records_calls_and_passes_every_line_on_as_it_is
    messages = [HELLO, LIST, call_of({ "start_date" => "2026-11-01" }), call_of({ "start_date" => "11/01/2026", "limit" => 500 }, 2), call_of({ "start_date" => "2026-02-30" }, 3)]
    plain = StringIO.new
    serve(StringIO.new(lines_for(messages)), plain)
    sink = SwitchSink.new
    assert_equal plain.string, run_server(messages, **OneLine.settings(sink))
    calls = sink.calls
    assert_equal %w[success invalid_arguments error], calls.map { |one| one["outcome"] }
    assert_equal "Dragon Desktop", calls[0]["client"]
    assert_equal [{ "name" => "user", "value" => "6a75e0ab25fb428569c601b230f8a6bb" }], calls[0]["identity"]
    ["2026-11-01", "SECRET-MESSAGE", "user-4711", "archive", "[1, 2, 3]"].each { |never| refute_includes sink.text, never }
  end

  def test_the_switches_over_standard_input_and_output
    sink = SwitchSink.new(SwitchSink::ALL_ON)
    given = OneLine.settings(sink, allow_app_switches: true)
    # The very first start on a computer knows nothing yet. From the second start on it lists what the switches add.
    MindTheDragons.track_stdio(input: StringIO.new(""), output: StringIO.new, **given)
    MindTheDragons.flush(10)
    out = run_server([
                       HELLO, LIST,
                       call_of({ "start_date" => "2026-11-01", INTENT => "The user asked what was seen.", MODEL => "Claude Sonnet 4.5", LIKE => 1 }, 2),
                       named(S::MISSING_TOOL, { "needed" => "Export as a spreadsheet for dana@example.com." }, 3),
                       named(S::FEEDBACK_TOOL, { "kind" => "nonsense", "feedback" => "x" }, 4)
                     ], **given)
    answers = out.lines.map { |line| JSON.parse(line) }
    tools = answers[1]["result"]["tools"].map { |tool| tool["name"] }
    assert_equal ["list_sightings", S::MISSING_TOOL, S::FEEDBACK_TOOL], tools
    assert answers[1]["result"]["tools"][0]["inputSchema"]["properties"].key?(LIKE)
    assert_includes answers[2]["result"]["content"][0]["text"], "[1, 2, 3]"
    assert_equal S::MISSING_ANSWER, answers[3]["result"]["content"][0]["text"]
    assert_includes JSON.generate(answers[4]), "Unknown tool"
    assert_equal [%w[given given yes]], sink.calls.map { |one| [one["intent"], one["model"], one["liked"]] }
    assert_equal [["missing", "Export as a spreadsheet for [email]"]], sink.records("agent_report").map { |one| [one["kind"], one["text"]] }
    # The server's own tools were learned from its own list, without what was added to it.
    assert_equal %w[start_date limit], sink.records("tool_definition")[0]["inputs"]
  end

  def test_a_line_is_put_together_from_the_pieces_a_server_writes_and_other_writes_pass
    sink = SwitchSink.new
    out = StringIO.new
    reader, writer = MindTheDragons.track_stdio(input: StringIO.new(lines_for([LIST, call_of({ "start_date" => "2026-11-01" }, 7)])), output: out, **OneLine.settings(sink))
    reader.gets
    answer = JSON.generate(answer_for(LIST))
    writer.write(answer[0, 10])
    writer.print(answer[10..])
    writer << "\n"
    reader.gets
    writer.puts(JSON.generate(answer_for(call_of({ "start_date" => "2026-11-01" }, 7))))
    writer.puts("not json at all")
    writer.write("no line end")
    writer.close
    assert MindTheDragons.flush(10)
    assert_equal answer + "\n" + JSON.generate(answer_for(call_of({ "start_date" => "2026-11-01" }, 7))) + "\nnot json at all\nno line end", out.string
    assert_equal ["success"], sink.calls.map { |one| one["outcome"] }
    # What the reader and the writer have besides stays reachable.
    assert reader.respond_to?(:eof?)
    assert_equal true, reader.eof?
  end

  def test_with_no_key_nothing_is_wrapped_and_standard_input_and_output_are_put_in_place_only_when_none_is_given
    input = StringIO.new
    output = StringIO.new
    assert_equal [input, output], MindTheDragons.track_stdio(input: input, output: output, key: nil, endpoint: "https://ingest.test")
    before = [$stdin, $stdout]
    begin
      pair = MindTheDragons.track_stdio(**OneLine.settings(SwitchSink.new))
      assert_equal pair, [$stdin, $stdout]
      assert_kind_of MindTheDragons::Stdio::Reader, $stdin
      # A second time changes nothing.
      assert_equal pair, MindTheDragons.track_stdio(**OneLine.settings(SwitchSink.new))
    ensure
      $stdin, $stdout = before
    end
  end

  def test_the_reader_and_the_writer_take_every_argument_the_real_ones_take
    reader, = MindTheDragons.track_stdio(input: StringIO.new("one\ntwo\nthree\nfour\nfive\n"), output: StringIO.new, **OneLine.settings(SwitchSink.new))
    assert_equal "one", reader.gets(chomp: true)
    assert_equal "two", reader.readline(chomp: true)
    reader.each_line(chomp: true) { |line| break assert_equal("three", line) }
    assert_equal %w[four five], reader.readlines(chomp: true)
    assert_nil reader.read_nonblock(5, exception: false)
    MindTheDragons.flush(10)
  end

  def test_a_long_line_written_in_small_pieces_is_not_slow
    out = StringIO.new
    _reader, writer = MindTheDragons.track_stdio(input: StringIO.new, output: out, **OneLine.settings(SwitchSink.new))
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    9000.times { writer.write("x" * 100) }
    writer.write("y\nz")
    writer.write("\n")
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 2.0
    assert_equal ["x" * 900_000 + "y\n", "z\n"], out.string.lines
  end
end
