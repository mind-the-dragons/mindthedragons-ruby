# frozen_string_literal: true

# The address to send to: what is made safe, what is refused, and what the log says.
require_relative "helper"

class EndpointTest < Minitest::Test
  R = MindTheDragons::Recorder
  CALL = call_of({ "start_date" => "2026-11-01" }).freeze
  ANSWER = JSON.generate(answer_for(CALL)).freeze

  # Stands in for the sending part: it keeps the address of every request and sends nothing.
  class Addresses
    attr_reader :seen

    def initialize
      @seen = []
    end

    def send_one(_method, address, _headers, _body, _timeout)
      @seen << address
      [200, "{}"]
    end
  end

  def app_with(**given)
    MindTheDragons.track(->(_env) { [200, { "content-type" => "application/json" }, [ANSWER]] }, **given)
  end

  def call(app)
    env = { "REQUEST_METHOD" => "POST", "PATH_INFO" => "/mcp", "CONTENT_TYPE" => "application/json", "rack.input" => StringIO.new(JSON.generate(CALL)) }
    out = +""
    app.call(env)[2].each { |piece| out << piece }
    out
  end

  def test_every_address_in_the_shared_list_of_cases
    cases = Cases.file("endpoint-cases.json")
    assert_operator cases.length, :>, 30
    told_about_endpoint do
      wrong = cases.reject { |one| R.clean_endpoint(one["given"]) == one["sendsTo"] }
      assert_equal [], wrong
      # Something that is not a text, text that is not valid, letters that only look plain, and a very long address.
      [7, :"https://ingest.test", "https://ingest.test\xFF", "http\u017F://ingest.test", "https://ingest.test".encode("UTF-16LE"), "https://#{"a" * 500}.test"].each { |given| assert_nil R.clean_endpoint(given) }
    end
  end

  def test_with_only_a_key_everything_goes_to_the_usual_address
    sink = OneLine.sink = Addresses.new
    app = app_with(key: "only-a-key", allow_app_switches: true)
    assert_equal ANSWER, call(app)
    own = MindTheDragons.create_recorder(key: "only-a-key")
    own.record(tool: "list_sightings", outcome: "success")
    assert MindTheDragons.flush(10)
    assert_equal ["#{R::DEFAULT_ENDPOINT}/v1/records", "#{R::DEFAULT_ENDPOINT}/v1/settings"], sink.seen.uniq.sort
  end

  def test_two_ways_to_write_one_address_share_a_recorder_and_what_is_remembered
    OneLine.sink = Addresses.new
    one, other = ["HTTP://ingest-same.test:80/", "ingest-same.test"].map { |given| MindTheDragons::Settings.build(key: "k", endpoint: given, allow_app_switches: true) }
    assert_same one.recorder, other.recorder
    assert_equal "https://ingest-same.test", one.recorder.endpoint
    MindTheDragons.flush(10)
  end

  def test_a_wrong_address_sends_nothing_never_breaks_the_server_and_the_log_says_so_once
    sink = OneLine.sink = Addresses.new
    said = told_about_endpoint do
      plain = ->(_env) {}
      assert_same plain, MindTheDragons.track(plain, key: "k", endpoint: "mtd_secret_key", allow_app_switches: true)
      2.times { assert_equal ANSWER, call(app_with(key: "k", endpoint: "mtd_secret_key", allow_app_switches: true)) }
      assert_equal ANSWER, call(MindTheDragons::Middleware.new(->(_env) { [200, {}, [ANSWER]] }, key: "k", endpoint: "mtd_secret_key"))
      input = StringIO.new
      assert_same input, MindTheDragons.track_stdio(input: input, output: StringIO.new, key: "k", endpoint: "mtd_secret_key")[0]
      own = MindTheDragons.create_recorder(key: "k", endpoint: "ftp://ingest.test")
      own.record(tool: "list_sightings", outcome: "success")
      own.refresh
      assert MindTheDragons.flush(10)
    end
    assert_equal [], sink.seen
    assert_equal "Mind the Dragons: the \"endpoint\" setting is not a web address, so nothing is sent. Leave it out, or use https://ingest.mindthedragons.com\n", said
  end

  def test_a_standard_error_that_is_closed_breaks_nothing
    told_about_endpoint do
      $stderr.close
      assert_nil R.clean_endpoint("mtd_secret_key")
      $stderr = StringIO.new
    end
  end

  def test_the_usual_address_and_a_wrong_one_need_a_key
    plain = ->(_env) {}
    said = told_about_endpoint do
      assert_same plain, MindTheDragons.track(plain)
      assert_same plain, MindTheDragons.track(plain, key: nil, endpoint: "mtd_secret_key")
    end
    assert_equal "", said
  end
end
