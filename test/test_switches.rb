# frozen_string_literal: true

# The switches: what is added to a list of tools, and what is taken out of a call.
require_relative "helper"

class SwitchesTest < Minitest::Test
  S = MindTheDragons::Switches
  ON = { "intent" => true, "model" => true, "like" => true, "missing" => true, "feedback" => true }.freeze
  OFF = { "intent" => false, "model" => false, "like" => false, "missing" => false, "feedback" => false }.freeze

  def test_what_is_added_to_a_list_of_tools
    result = { "tools" => TOOLS }
    assert_nil S.list_with_additions(result, OFF, {})
    added = S.list_with_additions(result, ON, {})
    assert_equal ["list_sightings", S::MISSING_TOOL, S::FEEDBACK_TOOL], added["tools"].map { |tool| tool["name"] }
    assert_equal %w[start_date limit] + [INTENT, MODEL, LIKE], added["tools"][0]["inputSchema"]["properties"].keys
    # The server's own objects are not changed.
    assert_equal %w[start_date limit], TOOLS[0]["inputSchema"]["properties"].keys
    refute S::MISSING_DEFINITION["inputSchema"]["properties"].key?(MODEL)
    # An added tool goes on the last page only.
    more = S.list_with_additions(result.merge("nextCursor" => "page-2"), ON, {})
    assert_equal ["list_sightings"], more["tools"].map { |tool| tool["name"] }
  end

  def test_a_tool_or_an_input_of_the_servers_own_is_left_alone
    own_input = { "name" => "note", "inputSchema" => { "type" => "object", "properties" => { LIKE => { "type" => "string", "description" => "Mine." } } } }
    any_of = { "name" => "pick", "inputSchema" => { "type" => "object", "properties" => {}, "anyOf" => [{ "required" => ["a"] }] } }
    not_an_object = { "name" => "odd", "inputSchema" => { "type" => "string" } }
    own_tool = { "name" => S::MISSING_TOOL, "description" => "My own tool.", "inputSchema" => { "type" => "object", "properties" => {} } }
    known = { S::MISSING_TOOL => own_tool, "note" => own_input }
    assert_nil S.list_with_additions({ "tools" => [own_input, any_of, not_an_object] }, { "like" => true }, known)
    # The server's own tool of that name is listed once, and it is the server's own.
    added = S.list_with_additions({ "tools" => [own_input, own_tool] }, { "missing" => true, "like" => true }, known)
    assert_equal ["note", S::MISSING_TOOL], added["tools"].map { |tool| tool["name"] }
    assert_equal "My own tool.", added["tools"][1]["description"]
    assert_same own_input, added["tools"][0]
    # The tool's own input stays in the call, and a call to the server's own tool is not a report.
    params = { "name" => "note", "arguments" => { LIKE => "yes", INTENT => "why" } }
    rest, taken = S.take_added(params, known)
    assert_equal({ "intent" => "why" }, taken)
    assert_equal({ LIKE => "yes" }, rest["arguments"])
    assert_equal({ LIKE => "yes", INTENT => "why" }, params["arguments"])
    assert_nil S.report_in({ "name" => S::MISSING_TOOL, "arguments" => { "needed" => "A map." } }, known)
    assert_equal "missing", S.report_in({ "name" => S::MISSING_TOOL, "arguments" => { "needed" => "A map.", MODEL => "x" } }, {})["kind"]
    assert_nil S.report_in({ "name" => S::MISSING_TOOL, "arguments" => { "needed" => "A map.", "more" => 1 } }, {})
  end

  def test_a_list_of_tools_copied_while_a_switch_was_on_is_read_as_the_servers_own
    copied = S.list_with_additions({ "tools" => TOOLS }, ON, {})["tools"]
    own = S.own_tools(copied)
    assert_equal ["list_sightings"], own.map { |tool| tool["name"] }
    assert_equal %w[start_date limit], own[0]["inputSchema"]["properties"].keys
    # Given with symbols, as Ruby code writes them.
    assert_equal ["list_sightings"], S.own_tools([{ name: "list_sightings", inputSchema: { type: "object", properties: {} } }]).map { |tool| tool["name"] }
  end

  def test_the_answer_of_an_added_tool
    assert_equal({ "content" => [{ "type" => "text", "text" => S::MISSING_ANSWER }] }, S.reported({ "kind" => "missing" }))
    kept = S.reported({ "kind" => "praise", "kinded" => true }, { "isError" => true, "content" => [], "_meta" => { "a" => 1 } })
    assert_equal({ "_meta" => { "a" => 1 }, "content" => [{ "type" => "text", "text" => S::FEEDBACK_ANSWER }], "resultType" => "complete" }, kept)
    assert S.refused?({ "error" => { "code" => -32_602 } })
    assert S.refused?({ "error" => { "code" => -32_601.0 } })
    assert S.refused?({ "result" => { "isError" => true } })
    refute S.refused?({ "error" => { "code" => -32_000 } })
    refute S.refused?({ "result" => { "content" => [] } })
  end

  def test_where_an_event_ends_and_an_event_that_is_changed_keeps_its_other_lines
    assert_equal(-1, S.event_end("data: {}\n".b))
    assert_equal 10, S.event_end("data: {}\n\nrest".b)
    assert_equal 12, S.event_end("data: {}\r\n\r\nrest".b)
    assert_equal(-1, S.event_end("data: {}\r\n\r".b))
    body, noted = S.prepare(JSON.generate(LIST), {})
    assert_equal JSON.generate(LIST), body
    event = "event: message\r\nid: 7\r\ndata: #{JSON.generate(answer_for(LIST))}\r\n\r\n".b
    out = S.adjust_event(event, noted, ON, {}, ->(_report) { false }).force_encoding("UTF-8")
    assert out.start_with?("event: message\r\nid: 7\r\ndata: {")
    assert out.end_with?("\r\n\r\n")
    assert_includes out, S::FEEDBACK_TOOL
    # A second time there is nothing left to look at: the event goes out as it is.
    assert_same event, S.adjust_event(event, noted, ON, {}, ->(_report) { false })
  end

  def test_a_request_that_cannot_be_read_is_handed_on_as_it_is
    ["tools/list but not json", '{"method":"tools/list","id":1', "\xFF tools/list".b, ""].each do |body|
      out, noted = S.prepare(body, {})
      assert_same body, out
      assert_nil noted
    end
  end
end
