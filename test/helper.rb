# frozen_string_literal: true

require "json"
require "stringio"
require "tmpdir"
require "minitest/autorun"

$LOAD_PATH.unshift(File.expand_path("../lib", __dir__))
require "mindthedragons"

# The switches are remembered in a folder of the tests' own, never in this computer's cache folder.
MindTheDragons::Memory.folder = Dir.mktmpdir("mindthedragons-test")

module Cases
  HERE = File.expand_path(__dir__)

  # The lists of cases that every Hatchling and the ingest service share.
  def self.of(name)
    file(name)["cases"]
  end

  # Everything in one of those lists.
  def self.file(name)
    [File.join(HERE, "cases", name), File.expand_path("../../#{name}", HERE)].each do |path|
      return JSON.parse(File.read(path, encoding: "UTF-8")) if File.exist?(path)
    end
    raise "no list of cases named #{name}"
  end
end

# Stands in for the ingest service. It keeps every request and answers what a test tells it to.
class Sink
  attr_reader :requests
  attr_accessor :answer, :status, :clock

  def initialize(answer: nil, status: 200)
    @requests = []
    @answer = answer || {}
    @status = status
    @clock = 0.0
  end

  def send_one(method, address, headers, body, _timeout)
    @requests << { "method" => method, "address" => address, "headers" => headers, "body" => body ? JSON.parse(body) : nil }
    [@status, JSON.generate(@answer)]
  end

  def records(kind = nil)
    out = @requests.select { |request| request["body"] }.flat_map { |request| request["body"]["records"] }
    out.select { |record| kind.nil? || record["type"] == kind }
  end

  def text
    JSON.generate(@requests.map { |request| request["body"] })
  end

  def recorder(**options)
    MindTheDragons::Recorder.new("test-key-not-real", "https://ingest.test", send: method(:send_one), now: -> { @clock }, **options)
  end
end

# Stands in for the ingest service for a server that is given to the one line. It says which
# switches are on, and keeps what it is sent.
class SwitchSink
  ALL_ON = { "values" => {}, "real_ids" => [], "intent" => true, "model" => true, "like" => true, "missing" => true, "feedback" => true }.freeze
  NONE_ON = { "values" => {}, "real_ids" => [] }.freeze

  attr_reader :bodies, :headers
  attr_accessor :on, :reachable

  def initialize(on = NONE_ON)
    @bodies = []
    @headers = []
    @on = on
    @reachable = true
  end

  def send_one(method, _address, headers, body, _timeout)
    return [500, nil] unless @reachable
    return [200, JSON.generate(@on)] if method == "GET"

    @bodies << JSON.parse(body)
    @headers << headers
    [200, JSON.generate({ "settings" => @on })]
  end

  def records(kind)
    @bodies.flat_map { |body| body["records"] }.select { |record| record["type"] == kind }
  end

  def calls
    records("tool_call")
  end

  def text
    JSON.generate(@bodies)
  end
end

module OneLine
  @count = 0
  @sink = nil

  class << self
    attr_accessor :sink
  end

  # The settings for one test: a key, an address of its own, and the sink in the place of the network.
  def self.settings(sink, **more)
    @count += 1
    @sink = sink
    { key: "test-key-not-real", endpoint: "https://ingest-#{@count}.test" }.merge(more)
  end
end

# Every recorder made by the one line sends to the sink of the test that made it, so no test
# reaches the real service, also not one that gives no address.
# The one that uses the network keeps another name, for its own test.
MindTheDragons::Recorder.singleton_class.send(:alias_method, :network_send, :default_send)
MindTheDragons::Recorder.singleton_class.send(:remove_method, :default_send)
MindTheDragons::Recorder.singleton_class.send(:define_method, :default_send) do |*arguments|
  OneLine.sink.send_one(*arguments)
end

TOOLS = [{ "name" => "list_sightings", "inputSchema" => { "type" => "object", "properties" => { "start_date" => { "type" => "string", "pattern" => "^\\d{4}-\\d{2}-\\d{2}$" }, "limit" => { "type" => "integer", "maximum" => 50 } }, "required" => ["start_date"] } }].freeze

# A hand-written MCP server: it answers the way MCP writes it.
def answer_for(message)
  method = message["method"]
  params = message["params"] || {}
  return nil unless message.key?("id")

  id = message["id"]
  case method
  when "initialize"
    { "jsonrpc" => "2.0", "id" => id, "result" => { "protocolVersion" => "2025-11-25", "capabilities" => {}, "serverInfo" => { "name" => "dragons", "version" => "1" } } }
  when "tools/list"
    { "jsonrpc" => "2.0", "id" => id, "result" => { "tools" => TOOLS } }
  when "tools/call"
    arguments = params["arguments"] || {}
    if params["name"] != "list_sightings"
      { "jsonrpc" => "2.0", "id" => id, "result" => { "isError" => true, "content" => [{ "type" => "text", "text" => "Unknown tool" }] } }
    elsif arguments.keys.any? { |name| name.start_with?("mindthedragons_") }
      # Like a server that refuses inputs it does not know.
      { "jsonrpc" => "2.0", "id" => id, "error" => { "code" => -32_602, "message" => "unknown input" } }
    elsif arguments.fetch("limit", 0) > 50 || arguments["start_date"].to_s.include?("/")
      { "jsonrpc" => "2.0", "id" => id, "error" => { "code" => -32_602, "message" => "Invalid arguments SECRET-MESSAGE" } }
    elsif arguments["start_date"] == "2026-02-30"
      { "jsonrpc" => "2.0", "id" => id, "result" => { "isError" => true, "content" => [{ "type" => "text", "text" => "The archive is closed" }] } }
    else
      { "jsonrpc" => "2.0", "id" => id, "result" => { "content" => [{ "type" => "text", "text" => "[1, 2, 3]" }] } }
    end
  end
end

# What goes to standard error while something runs, when the address has not been complained about yet.
def told_about_endpoint
  MindTheDragons::Recorder.instance_variable_set(:@told_about_endpoint, false)
  kept = $stderr
  $stderr = StringIO.new
  yield
  $stderr.string
ensure
  $stderr = kept
end

def call_of(arguments, id = 1)
  { "jsonrpc" => "2.0", "id" => id, "method" => "tools/call", "params" => { "name" => "list_sightings", "arguments" => arguments } }
end

def named(name, arguments, id = 1)
  { "jsonrpc" => "2.0", "id" => id, "method" => "tools/call", "params" => { "name" => name, "arguments" => arguments } }
end

LIST = { "jsonrpc" => "2.0", "id" => 0, "method" => "tools/list" }.freeze
HELLO = { "jsonrpc" => "2.0", "id" => 0, "method" => "initialize", "params" => { "protocolVersion" => "2025-11-25", "capabilities" => {}, "clientInfo" => { "name" => "Dragon Desktop", "version" => "1" } } }.freeze
INTENT = "mindthedragons_intent"
MODEL = "mindthedragons_model"
LIKE = "mindthedragons_like"
