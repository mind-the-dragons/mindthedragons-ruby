# frozen_string_literal: true

# Works out the facts of one tool call from the request and the answer, as MCP writes them.
#
# Everything here runs after the answer has gone out, on the Hatchling's own thread. It reads
# inputs and outputs only in memory, on the customer's server, to work out facts: which tool,
# whether the call was rejected, and which input was not valid. Only those facts are handed on.

require "json"

module MindTheDragons
  module Observe
    module_function

    # Text that says there is nothing in it, once spaces are taken off.
    EMPTY_TEXT = ["", "[]", "{}", "null"].freeze
    # An answer's text up to this size is read as JSON to count its items. A larger one is not.
    MAX_COUNTED_TEXT = 100 * 1024
    # At most this many parts of an answer are looked at to work out its size. Past that, no facts are sent.
    MAX_PARTS_MEASURED = 10_000
    # The size of what an agent sent goes out rounded up to a whole number of these.
    INPUT_SIZE_STEP = 16
    # The most characters of a failed call's message that are handed to the recorder, which cuts and filters it.
    MAX_FAILURE = 1000
    MAX_MESSAGE = 4000

    class TooLarge < StandardError; end

    # The size of a value written as JSON, worked out without writing it, so that a very large
    # answer is never copied. nil past 10,000 parts. A list that is longer than the parts still
    # allowed is not walked at all, so the work stays small however large the value is.
    def size_of(value)
      parts = [0]
      measure(value, parts, 0)
    rescue TooLarge, SystemStackError
      nil
    end

    def measure(item, parts, depth)
      parts[0] += 1
      raise TooLarge if parts[0] > MAX_PARTS_MEASURED || depth > 200

      case item
      when String then Filters.utf16_length(item) + 2
      when true then 4
      when false then 5
      when Integer, Float then Filters.number_text(item).length
      when Array
        raise TooLarge if item.length > MAX_PARTS_MEASURED - parts[0]

        2 + [0, item.length - 1].max + item.sum { |one| measure(one, parts, depth + 1) }
      when Hash
        total = 2
        item.each_with_index do |(name, one), count|
          total += measure(one, parts, depth + 1) + Filters.utf16_length(name.to_s) + 3 + (count.positive? ? 1 : 0)
        end
        total
      else 4
      end
    end

    # How many items a value holds: the length of a list, or of the only list in an object.
    def items_in(value)
      return value.length if value.is_a?(Array)
      return nil unless value.is_a?(Hash)

      lists = value.values.grep(Array)
      lists.length == 1 ? lists[0].length : nil
    end

    # Facts about what a successful call sent back: whether the answer was empty, how many items
    # it held when that can be told, and its size. Only what MCP defines is looked at ("content" and
    # "structuredContent"), never words a server uses. Nothing of the answer itself is in them.
    def answer_facts(result)
      size = size_of(result)
      return nil if size.nil?

      content = result["content"].is_a?(Array) ? result["content"] : []
      structured = result["structuredContent"].is_a?(Hash) ? result["structuredContent"] : nil
      structured = nil if structured && structured.empty?
      items = structured ? items_in(structured) : nil
      texts = content.select { |part| part.is_a?(Hash) && part["type"] == "text" && part["text"].is_a?(String) }.map { |part| part["text"] }
      if items.nil? && content.length == 1 && texts.length == 1 && texts[0].length <= MAX_COUNTED_TEXT
        begin
          items = items_in(JSON.parse(texts[0]))
        rescue StandardError
          # Not JSON: the number of items is not known.
          items = nil
        end
      end
      nothing_in_content = texts.length == content.length && texts.all? { |text| text.length <= 64 && EMPTY_TEXT.include?(Filters.trim(text)) }
      facts = { "empty" => items == 0 || (nothing_in_content && structured.nil?), "bytes" => size }
      facts["items"] = items unless items.nil?
      facts
    rescue StandardError
      nil
    end

    # The size of what the agent sent as the tool's inputs. Only this number is handed on, never
    # an input. It is rounded up, because an exact size can tell two short values apart.
    def input_size(given)
      size = given.nil? ? nil : size_of(given)
      size.nil? ? nil : (size.to_f / INPUT_SIZE_STEP).ceil * INPUT_SIZE_STEP
    rescue StandardError
      nil
    end

    # The message a call that did not work answered with: the text the agent received. The
    # recorder filters it for secrets and sends it only while the customer has "error messages" on.
    def failure_text(error, result)
      return error["message"].is_a?(String) ? error["message"][0, MAX_FAILURE] : nil if error
      return nil if result.nil? || result["isError"] != true || !result["content"].is_a?(Array)

      text = +""
      result["content"].each do |part|
        next if !part.is_a?(Hash) || part["type"] != "text" || !part["text"].is_a?(String)

        text << (text.empty? ? "" : " ") << part["text"][0, MAX_FAILURE]
        break if text.length >= MAX_FAILURE
      end
      text.empty? ? nil : text[0, MAX_FAILURE]
    rescue StandardError
      nil
    end

    # What a call itself says about who sent it: the AI app's name, and the ID of the chat.
    def sent_by(params, connected)
      meta = params["_meta"].is_a?(Hash) ? params["_meta"] : nil
      info = meta ? meta["io.modelcontextprotocol/clientInfo"] : nil
      client = info.is_a?(Hash) && info["name"].is_a?(String) ? info["name"] : connected
      out = {}
      out["client"] = client unless client.nil?
      if meta
        # The ID of the chat, from the first known field that holds one. The recorder scrambles it.
        CHAT_SOURCES.each do |field|
          value = meta[field]
          next unless value.is_a?(String) && value.length <= 1024 && value.valid_encoding? && !Filters.trim(value).empty?

          out["chat"] = value
          out["chat_source"] = field
          break
        end
      end
      out
    end

    # The name of the model that made a call. An app that names its model on the call itself knows
    # it for certain, so that name goes before the one the agent wrote. Only that name is read.
    def model_said(params, written)
      meta = params["_meta"]
      turn = meta.is_a?(Hash) ? meta["x-codex-turn-metadata"] : nil
      named = turn.is_a?(Hash) ? turn["model"] : nil
      named.is_a?(String) && named.length <= 1024 && named.valid_encoding? && !Filters.trim(named).empty? ? named : written
    end

    # MCP's own way for a server to say "this is a long job": the answer is a task, not the
    # tool's result. nil for any other answer.
    def task_outcome(result)
      task = result["task"].is_a?(Hash) ? result["task"] : nil
      return nil unless result["resultType"] == "task" || (task && task["taskId"].is_a?(String))

      status = task && !task["status"].nil? ? task["status"] : result["status"]
      case status
      when "completed" then "success"
      when "failed" then "error"
      when "cancelled" then "cancelled"
      when "input_required" then "input_required"
      else "pending"
      end
    end

    # ---- Checking what an agent sent against the tool's own definition ----

    DATE = /\A[0-9]{4}-[0-9]{2}-[0-9]{2}\z/.freeze
    DATE_TIME = /\A[0-9]{4}-[0-9]{2}-[0-9]{2}[Tt][0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]+)?([Zz]|[+-][0-9]{2}:[0-9]{2})\z/.freeze
    # A pattern of a tool's definition is run only when it cannot take long, whatever an agent sends:
    # no group that repeats, nothing that looks back or ahead, and not too many ways to match the
    # same text.
    LOOKS_BACK = /\\[1-9gk]/.freeze
    # What is escaped, and what stands between square brackets, matches one character.
    ONE_CHARACTER = /\\.|\[(?:\\.|[^\]\\])*\]/m.freeze
    NOT_GREEDY = /([*+?}])\?/.freeze
    SPECIAL_GROUP = /\(\?|\)[*+{]/.freeze
    REPEATS = /[*+?]|\{[0-9]*,[0-9]*\}/.freeze
    MAX_PATTERN_VALUE = 256
    # The most work a pattern may take: three parts of open length, or many short ones.
    MAX_PATTERN_WORK = MAX_PATTERN_VALUE**3
    # From Ruby 3.2 on, a pattern can be given a time limit.
    QUICK_ONLY = Regexp.respond_to?(:timeout)

    def pattern_quick?(pattern)
      return false if pattern.length > 200 || pattern.match?(LOOKS_BACK)

      shape = pattern.gsub(ONE_CHARACTER, "x").gsub("(?:", "(").gsub(NOT_GREEDY, "\\1")
      return false if shape.match?(SPECIAL_GROUP)

      choices = shape.count("|") + 1
      work = choices**(2 * [shape.count("("), 1].max)
      # A pattern that may start anywhere in the value is tried at each place.
      work *= MAX_PATTERN_VALUE if choices > 1 || !shape.start_with?("^")
      shape.scan(REPEATS) do |part|
        least, most = part.delete("{}").split(",")
        lengths = part == "?" ? 2 : (most ? most.to_i - least.to_i + 1 : MAX_PATTERN_VALUE)
        work *= [lengths**2, MAX_PATTERN_VALUE].min
      end
      work <= MAX_PATTERN_WORK
    end

    def type_of(value)
      case value
      when nil then "null"
      when true, false then "boolean"
      when Integer then "integer"
      when Float then value.finite? && value == value.floor ? "integer" : "number"
      when String then "string"
      when Array then "array"
      else "object"
      end
    end

    def number?(value)
      value.is_a?(Integer) || value.is_a?(Float)
    end

    # Whether two plain values are the same value: 1 is not true, and 1 is 1.0.
    def same?(option, value)
      return option == value if [true, false].include?(option) || [true, false].include?(value)
      return option == value if number?(option) && number?(value)
      return option == value if option.is_a?(String) && value.is_a?(String)

      option.nil? && value.nil?
    end

    # A pattern of a tool's definition, as JSON Schema means it: "^" and "$" are the ends of the text.
    def pattern_matches?(pattern, value)
      # What is escaped, and what stands between "[" and "]", is left as it is.
      source = pattern.gsub(/\\.|\[(?:\\.|[^\]\\])*\]|\^|\$/m) { |sign| { "^" => "\\A", "$" => "\\z" }.fetch(sign, sign) }
      (QUICK_ONLY ? Regexp.new(source, timeout: 0.05) : Regexp.new(source)).match?(value)
    end

    def breaks(rule, value)
      actual = type_of(value)
      allowed = rule["type"].is_a?(String) ? [rule["type"]] : (rule["type"].is_a?(Array) ? rule["type"] : nil)
      return "wrong_type" if allowed && !allowed.include?(actual) && !(actual == "integer" && allowed.include?("number"))
      return "not_allowed_value" if rule["enum"].is_a?(Array) && rule["enum"].none? { |option| same?(option, value) }
      return "not_allowed_value" if rule.key?("const") && !rule["const"].nil? && !rule["const"].is_a?(Hash) && !rule["const"].is_a?(Array) && !same?(rule["const"], value)

      if value.is_a?(String)
        return "wrong_format" if rule["format"] == "date" && !value.match?(DATE)
        return "wrong_format" if rule["format"] == "date-time" && !value.match?(DATE_TIME)

        pattern = rule["pattern"]
        if pattern.is_a?(String) && pattern_quick?(pattern) && value.length <= MAX_PATTERN_VALUE
          begin
            return "wrong_format" unless pattern_matches?(pattern, value)
          rescue StandardError, RegexpError
            # A pattern we cannot run is skipped.
            nil
          end
        end
        length = Filters.utf16_length(value)
        return "out_of_range" if number?(rule["minLength"]) && length < rule["minLength"]
        return "out_of_range" if number?(rule["maxLength"]) && length > rule["maxLength"]
      end
      if number?(value)
        return "out_of_range" if number?(rule["minimum"]) && value < rule["minimum"]
        return "out_of_range" if number?(rule["maximum"]) && value > rule["maximum"]
        return "out_of_range" if number?(rule["exclusiveMinimum"]) && value <= rule["exclusiveMinimum"]
        return "out_of_range" if number?(rule["exclusiveMaximum"]) && value >= rule["exclusiveMaximum"]
      end
      if value.is_a?(Array)
        return "out_of_range" if number?(rule["minItems"]) && value.length < rule["minItems"]
        return "out_of_range" if number?(rule["maxItems"]) && value.length > rule["maxItems"]
      end
      nil
    end

    # Checks arguments against a tool's input definition and lists the top-level inputs that
    # break it. It covers the common rules: required, type, enum, const, format (date, date-time),
    # pattern, and the limits on numbers, text length and list length. A rule it does not know is
    # skipped, so it never reports a problem it is not sure about. It returns names and reasons,
    # never values.
    def check_arguments(input_schema, arguments)
      return [] unless input_schema.is_a?(Hash)

      given = arguments.is_a?(Hash) ? arguments : {}
      properties = input_schema["properties"].is_a?(Hash) ? input_schema["properties"] : {}
      problems = []
      (input_schema["required"].is_a?(Array) ? input_schema["required"] : []).each do |name|
        problems << { "name" => name, "reason" => "missing" } if name.is_a?(String) && !given.key?(name)
      end
      given.each do |name, value|
        unless properties.key?(name)
          # An input the tool does not have. Its name could be anything, so the recorder counts it and never sends it.
          problems << { "name" => name, "reason" => "other" } if input_schema["additionalProperties"] == false
          next
        end
        rule = properties[name]
        next unless rule.is_a?(Hash)

        reason = breaks(rule, value)
        problems << { "name" => name, "reason" => reason } if reason
      end
      problems
    end

    NAME_PART = /[A-Za-z0-9_$]/.freeze

    # Whether a text appears in the message on its own: "list" does not appear on its own in "list_briefs".
    def stands_alone?(message, text)
      at = message.index(text)
      until at.nil?
        before = text[0].match?(NAME_PART) && at.positive? && message[at - 1].match?(NAME_PART)
        ending = at + text.length
        after = text[-1].match?(NAME_PART) && ending < message.length && message[ending].match?(NAME_PART)
        return true if !before && !after

        at = message.index(text, at + 1)
      end
      false
    end

    # Finds the input a server's rejection is about, from the server's own message. It is only
    # used when the server itself said the inputs were not valid.
    #
    # - When the message mentions the name of exactly one input, that is the input.
    # - When it mentions no input by name and quotes the value of exactly one, that is the input.
    # - In every other case it names nothing. It does not guess.
    #
    # The message and the values are read here, on the customer's server. Only names and reasons
    # are returned, never a value or any of the message.
    def named_by_server(message, arguments)
      return [] if !arguments.is_a?(Hash) || !message.is_a?(String) || message.empty? || !message.valid_encoding?

      message = message[0, MAX_MESSAGE]
      # A short name or value such as "a" or "no" would be found in almost any sentence, so it proves nothing.
      mentioned = arguments.keys.select { |name| name.is_a?(String) && name.length >= 3 && stands_alone?(message, name) }
      quoted = arguments.select do |_name, value|
        value.is_a?(String) && value.valid_encoding? && Filters.trim(value).length >= 3 && value.length <= 500 && stands_alone?(message, Filters.trim(value))
      end.keys
      return [{ "name" => mentioned[0], "reason" => quoted.include?(mentioned[0]) ? "not_allowed_value" : "other" }] if mentioned.length == 1
      return [{ "name" => quoted[0], "reason" => "not_allowed_value" }] if mentioned.empty? && quoted.length == 1

      []
    rescue StandardError
      []
    end

    # ---- One call ----

    # The tool definitions a recorder knows, by tool name, as the server lists them.
    class Tools
      attr_reader :by_name

      def initialize(recorder, given = nil)
        @recorder = recorder
        @fixed = !given.nil?
        @by_name = {}
        (given || []).each do |tool|
          plain = Plain.of(tool)
          @by_name[plain["name"]] = plain if plain.is_a?(Hash) && plain["name"].is_a?(String)
        end
        recorder.set_tools(@by_name.values) if @fixed
      end

      # Learns the tool definitions from the server's own answer to "tools/list".
      def learn(params, result)
        listed = result.is_a?(Hash) ? result["tools"] : nil
        return if !listed.is_a?(Array) || @fixed

        known = params.is_a?(Hash) && !params["cursor"].nil? ? @by_name.dup : {}
        listed.each { |tool| known[tool["name"]] = tool if tool.is_a?(Hash) && tool["name"].is_a?(String) }
        @by_name = known
        @recorder.set_tools(known.values)
      end
    end

    # Works out the facts of one tool call and hands them to the recorder. False when nothing was recorded.
    def record_call(recorder, tools, params:, result:, error:, duration_ms:, called_at:, user_agent: nil, vendor_client: nil,
                    server_address: nil, client: nil, identity: nil, never_send_values: false, still_working: nil, switches: false, taken: nil)
      name = params["name"]
      return false unless name.is_a?(String)

      tool = tools.by_name[name]
      arguments = params["arguments"]
      # A failed call to a tool we do not know may be a call to a tool the server does not have. Its
      # name is then something an agent made up, and that must not be sent. So it is left out. A
      # failed call to a real tool is recorded once the server's tools are known.
      return false if tool.nil? && (!error.nil? || (!result.nil? && result["isError"] == true))

      outcome = "unknown"
      invalid = []
      if !error.nil?
        outcome = "error"
        if error["code"] == -32_602
          outcome = "invalid_arguments"
          invalid = tool ? check_arguments(tool["inputSchema"], arguments) : []
          # The inputs fit the tool's definition, and the server still rejected them. The server's
          # own message usually says which input it was.
          invalid = named_by_server(error["message"], arguments) if invalid.empty?
        end
      elsif !result.nil?
        if result["isError"] == true
          # The tool says it failed. It counts as rejected inputs only when the inputs break the tool's own definition.
          invalid = tool ? check_arguments(tool["inputSchema"], arguments) : []
          outcome = invalid.empty? ? "error" : "invalid_arguments"
        else
          outcome = task_outcome(result) || (says_still_working?(still_working, result, name) ? "pending" : "success")
        end
      end

      facts = { "tool" => name, "outcome" => outcome, "duration_ms" => duration_ms, "input_bytes" => input_size(arguments), "time" => called_at }
      if outcome == "invalid_arguments"
        facts["failure_kind"] = "validation"
        facts["invalid_inputs"] = invalid
      end
      unless never_send_values
        # What the agent sent stays in the recorder's memory. A value goes out only for an input
        # the customer turned on in the app, after the filter for secrets.
        facts["inputs"] = arguments
        facts["error_text"] = failure_text(error, result) if %w[error invalid_arguments].include?(outcome)
      end
      facts["answer"] = answer_facts(result) if outcome == "success" && !result.nil?
      facts["user_agent"] = user_agent
      facts["vendor_client"] = vendor_client
      facts["server_address"] = server_address if server_address && !server_address.empty?
      facts.merge!(sent_by(params, client))
      facts["identity"] = identity if identity && !identity.empty?
      if switches
        # With the switches allowed, the recorder marks the call and sends what the agent added,
        # but only what the service says the customer has turned on in the app.
        taken ||= {}
        facts["intent_on"] = true
        facts["intent_text"] = taken["intent"]
        facts["model_text"] = model_said(params, taken["model"])
        facts["like_text"] = taken["like"]
      end
      recorder.record(facts)
      true
    end

    # Asks the customer's own check, when there is one. A check that raises counts as "no".
    def says_still_working?(check, result, tool)
      return false unless check.respond_to?(:call)

      check.call(result, tool) == true
    rescue StandardError
      false
    end

    # ---- Reading what went by ----

    # Reads JSON-RPC messages from a JSON text: one message or a list of them.
    def read_messages(text)
      value = JSON.parse(text.encoding == Encoding::UTF_8 ? text : text.dup.force_encoding(Encoding::UTF_8))
      (value.is_a?(Array) ? value : [value]).grep(Hash)
    rescue StandardError
      []
    end

    # Reads the JSON-RPC messages of the complete events of an event stream.
    def read_events(text)
      text = text.dup.force_encoding(Encoding::UTF_8) unless text.encoding == Encoding::UTF_8
      text = text.scrub("") unless text.valid_encoding?
      out = []
      events = text.split(/\r?\n\r?\n/, -1)
      # What comes after the last empty line is an event that has not all arrived.
      events[0...-1].each do |event|
        data = event.split(/\r?\n/, -1).select { |line| line.start_with?("data:") }.map { |line| line[5..].sub(/\A /, "") }.join("\n")
        out.concat(read_messages(data)) unless data.empty?
      end
      out
    rescue StandardError
      []
    end

    def answer?(message)
      message.key?("result") || message.key?("error")
    end

    # The id of a message, written so that the id of a request and of its answer compare as equal.
    def id_key(given)
      case given
      when Integer then "n:" + given.to_s
      when Float then "n:" + Filters.number_text(given)
      when String then "s:" + given
      else
        given.is_a?(Switches::ExactNumber) ? "n:" + Filters.number_text(given.to_f) : ""
      end
    rescue StandardError
      ""
    end
  end
end
