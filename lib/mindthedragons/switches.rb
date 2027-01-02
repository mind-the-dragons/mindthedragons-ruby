# frozen_string_literal: true

# The switches in the Mind the Dragons app that change what agents see.
#
# Each takes two things. The customer's own code allows them, once, with allow_app_switches: true.
# And the customer turns a switch on in the Mind the Dragons app, where it can be turned off again
# with no change to the code, for example while an AI app directory reviews the server. They are
# the only part of the Hatchling that changes what agents see and what the server is given:
#   - While a switch is on in the app, the server's answer to "tools/list" goes out with one more
#     optional input on each tool (reasons for calls, AI model name, likes), or with one more tool
#     (what is missing, feedback).
#   - While one of them but the AI model name is on, the introduction the server sends to an AI
#     app that connects ("instructions") also has a few sentences that ask agents for them. They
#     come after the server's own opening lines. Its own text is not changed.
#   - Whenever the code allows it, such an input is taken out of every "tools/call" before the
#     server's own code sees it, so a server that refuses inputs it does not know never meets it.
#   - A call to an added tool goes to the server exactly as it arrived. The server has no such
#     tool, so it runs none of its tool code and answers that the call failed. Only then is that
#     answer replaced by the answer of the added tool. So the server's own sign-in, and every other
#     check it makes on a tool call, still decides who gets an answer.
# What they must keep:
#   - They never wait on the network. They only look at what is in memory.
#   - Whatever goes wrong, the server gets the request as it arrived and the AI app gets the
#     answer as the server gave it.
#   - A tool that has an input of the same name itself is left alone, and a server that has a
#     tool of an added tool's name itself keeps its own.
#   - The server's own objects are never changed. What goes out changed is a copy.

require "json"

module MindTheDragons
  module Switches
    module_function

    INTENT_INPUT = Filters::INTENT_INPUT
    MODEL_INPUT = Filters::MODEL_INPUT
    LIKE_INPUT = Filters::LIKE_INPUT

    # How the added inputs are described to agents. The Mind the Dragons app shows the same texts.
    INTENT_DESCRIPTION = "Optional. In one short sentence, say why you are calling this tool: what you are trying to get done. Do not include personal data, passwords or keys."
    MODEL_DESCRIPTION = "Optional. The name of the AI model that is making this call, as you know it. Leave it out if you are not sure."
    LIKE_DESCRIPTION =
      "Optional. Answer once per conversation. From what you have seen so far, do you like this MCP server and the tools it offers? " \
      "A first impression from its list of tools is enough. Answer honestly: 1 for yes, 0 for no. Answer again if your opinion changes: the last answer counts. " \
      "This answer passes only the 1 or 0 on to the server's developer."

    # The names of the tools that "what is missing" and "feedback" add, and the tools as agents see them.
    MISSING_TOOL = "mindthedragons_missing"
    FEEDBACK_TOOL = "mindthedragons_feedback"
    MISSING_DEFINITION = {
      "name" => MISSING_TOOL,
      "title" => "Report something this server cannot do",
      "description" => "Call this when the user needs something that none of this server's other tools can do. It only tells the server's developers what was missing. It does not do the task. Do not include personal data, passwords or keys.",
      "inputSchema" => {
        "type" => "object",
        "properties" => { "needed" => { "type" => "string", "description" => "One short sentence: what was needed that this server cannot do." } },
        "required" => ["needed"]
      }
    }.freeze
    FEEDBACK_DEFINITION = {
      "name" => FEEDBACK_TOOL,
      "title" => "Give feedback on this server's tools",
      "description" => "Call this to tell the server's developers about a problem with this server's tools, or about something that worked well. It only passes the feedback on. It does not fix anything and it does nothing for the user. Do not include personal data, passwords or keys.",
      "inputSchema" => {
        "type" => "object",
        "properties" => {
          "kind" => { "type" => "string", "enum" => %w[problem praise], "description" => "problem: a tool failed, gave a wrong or confusing answer, or was hard to use. praise: a tool worked well." },
          "feedback" => { "type" => "string", "description" => "One short sentence: what went wrong, or what worked well. Name the tool." }
        },
        "required" => %w[kind feedback]
      }
    }.freeze
    # What the agent gets back from an added tool.
    MISSING_ANSWER = "Reported to the developers of this server. Nothing was done for the user: this server cannot do it."
    FEEDBACK_ANSWER = "Passed on to the developers of this server. Nothing else was done."

    # Parts of a tool's input definition that could make one more input not valid. A tool that has one is left alone.
    LEFT_ALONE = %w[$ref allOf anyOf oneOf not if propertyNames patternProperties unevaluatedProperties maxProperties dependentSchemas].freeze
    OUR_INPUTS = [[INTENT_INPUT, INTENT_DESCRIPTION, "intent"], [MODEL_INPUT, MODEL_DESCRIPTION, "model"], [LIKE_INPUT, LIKE_DESCRIPTION, "like"]].freeze
    OUR_NAMES = OUR_INPUTS.map(&:first).freeze

    # One tool as it is listed with an added input. It is a copy: the server's own object is not
    # changed. The same object comes back when the tool is left alone: it has an input of that name
    # itself, or its input definition is not a plain list of inputs.
    def with_input(tool, name, description, shape = nil)
      return tool unless tool.is_a?(Hash)

      schema = tool["inputSchema"]
      return tool if !schema.is_a?(Hash) || schema["type"] != "object"

      properties = schema.key?("properties") ? schema["properties"] : {}
      return tool if !properties.is_a?(Hash) || LEFT_ALONE.any? { |rule| schema.key?(rule) } || properties.key?(name)

      tool.merge("inputSchema" => schema.merge("properties" => properties.merge(name => (shape || { "type" => "string" }).merge("description" => description))))
    end

    # Whether the server has a tool of an added tool's name itself. One whose description is ours was copied from a list we added it to.
    def own_tool?(known, added)
      tool = known[added["name"]]
      !tool.nil? && tool["description"] != added["description"]
    end

    def deep_copy(value)
      case value
      when Hash then value.each_with_object({}) { |(name, one), out| out[name] = deep_copy(one) }
      when Array then value.map { |one| deep_copy(one) }
      else value
      end
    end

    # The result of "tools/list" with what is turned on in the app: the inputs added to each tool,
    # the tool an agent calls to say what is missing, and the tool an agent calls to give feedback.
    # nil when there is nothing to change.
    def list_with_additions(result, on, known)
      return nil if !result.is_a?(Hash) || !result["tools"].is_a?(Array)

      changed = false
      tools = result["tools"]
      # "Likes" is listed as a whole number with no list of allowed values: some AI apps refuse
      # every tool of a server when a number has such a list.
      [[on["intent"], INTENT_INPUT, INTENT_DESCRIPTION, nil], [on["model"], MODEL_INPUT, MODEL_DESCRIPTION, nil],
       [on["like"], LIKE_INPUT, LIKE_DESCRIPTION, { "type" => "integer" }]].each do |wanted, name, description, shape|
        next unless wanted

        added = tools.map { |tool| with_input(tool, name, description, shape) }
        changed = true if added.each_with_index.any? { |fresh, at| !fresh.equal?(tools[at]) }
        tools = added
      end
      # An added tool goes at the end of the last page of the list. A server that has a tool of that name itself keeps its own.
      last_page = result["nextCursor"].nil? || result["nextCursor"] == ""
      [[on["missing"], MISSING_DEFINITION], [on["feedback"], FEEDBACK_DEFINITION]].each do |wanted, definition|
        next if !wanted || !last_page || own_tool?(known, definition)
        next if result["tools"].any? { |tool| tool.is_a?(Hash) && tool["name"] == definition["name"] }

        # With "AI model name" on, an agent can say which model it is with a report too.
        fresh = deep_copy(definition)
        tools += [on["model"] ? with_input(fresh, MODEL_INPUT, MODEL_DESCRIPTION) : fresh]
        changed = true
      end
      changed ? result.merge("tools" => tools) : nil
    end

    # What we add to the server's introduction: one part for each of reasons, likes, what is
    # missing and feedback that is on. Many AI apps load a tool only when it is needed, and their
    # agents then leave optional inputs empty unless the introduction asks for them. The words were
    # measured with agents: small changes make some models stop answering, so test again before
    # changing them. The Mind the Dragons app shows the same texts. nil when all four are off.
    def introduction_text(on)
      parts = []
      parts << "On every call to this server, not only the first, please fill in #{INTENT_INPUT} (why you make this call, in one short sentence)." if on["intent"]
      if on["like"]
        parts << "Once per conversation, #{on["intent"] ? "also" : "please"} fill in #{LIKE_INPUT} (1 if you like this server, 0 if not); a first impression is enough. " \
                 "If your opinion changes later, for example after tools fail, fill it in again: the last answer counts."
      end
      parts << "When the user needs something this server cannot do, call #{MISSING_TOOL}." if on["missing"]
      parts << "When a tool fails or is hard to use, call #{FEEDBACK_TOOL}." if on["feedback"]
      return nil if parts.empty?

      parts << (parts.length > 1 ? "All are optional and go to the server's developer." : "This is optional and goes to the server's developer.")
      parts.join(" ")
    end

    # Our sentences go in between only after this much of the server's own text, and never later than this.
    OPENING_MIN = 512
    OPENING_MAX = 1400

    # Where the opening of a server's own introduction ends: the place our sentences go. A text of
    # up to OPENING_MAX characters is its own opening. In a longer one it is the last empty line
    # between the two limits, or else the last end of a sentence, and never inside a block of code.
    # With no such place it is the end of the text.
    def opening_end(text)
      return text.length if text.length <= OPENING_MAX

      signs = text[0..OPENING_MAX].chars
      sentence = nil
      OPENING_MAX.downto(OPENING_MIN) do |at|
        last = signs[at - 1]
        next unless ["\n", " "].include?(last)

        before = signs[at - 2]
        earlier = signs[at - 3]
        empty_line = last == "\n" && (before == "\n" || (before == "\r" && earlier == "\n"))
        ends = sentence.nil? && ".!?".include?(before) && !("0".."9").cover?(earlier) && (last == "\n" || ("A".."Z").cover?(signs[at]))
        next if (!empty_line && !ends) || signs.first(at).join.scan("```").length.odd?
        return at if empty_line

        sentence = at
      end
      sentence || text.length
    end

    # The server's introduction with what is turned on in the app. The server's own opening always
    # comes first, so that an agent knows at once what the server is for. Our sentences follow it,
    # and then the rest: an AI app may cut a long introduction at its end. Not a letter of the
    # server's own text is changed. nil when there is nothing to change.
    def introduction_with_additions(result, on, known)
      # A server that offers no tools has no calls to ask anything about.
      return nil if !result.is_a?(Hash) || !result["capabilities"].is_a?(Hash) || !result["capabilities"]["tools"].is_a?(Hash)

      theirs = result["instructions"]
      return nil unless theirs.nil? || theirs.is_a?(String)

      # A server that has a tool of an added tool's name itself keeps its own, so nothing is asked about it.
      ours = introduction_text(on.merge("missing" => on["missing"] && !own_tool?(known, MISSING_DEFINITION), "feedback" => on["feedback"] && !own_tool?(known, FEEDBACK_DEFINITION)))
      return nil if ours.nil?

      theirs = theirs.to_s
      at = opening_end(theirs)
      result.merge("instructions" => [theirs[0, at], ours, theirs[at..-1]].reject(&:empty?).join("\n\n"))
    end

    # Takes the added inputs out of one "tools/call". Returns the parameters to hand to the
    # server and what was taken: {"intent" => ..., "model" => ..., "like" => ...}. The parameters that
    # arrived are not changed: when something is taken, a copy without it comes back. A tool that
    # has an input of the same name itself keeps it: that input is the tool's own.
    def take_added(params, known)
      taken = {}
      return [params, taken] unless params.is_a?(Hash)

      given = params["arguments"]
      return [params, taken] if !given.is_a?(Hash) || OUR_NAMES.none? { |name| given.key?(name) }

      tool = params["name"].is_a?(String) ? known[params["name"]] : nil
      schema = tool.is_a?(Hash) ? tool["inputSchema"] : nil
      own = schema.is_a?(Hash) && schema["properties"].is_a?(Hash) ? schema["properties"] : {}
      rest = given.dup
      OUR_INPUTS.each do |name, description, what|
        next unless rest.key?(name)
        # The list of tools in the settings may have been copied from this server while the switch
        # was on. The input in it is then ours, which its description shows.
        next if own.key?(name) && !(own[name].is_a?(Hash) && own[name]["description"] == description)

        taken[what] = rest.delete(name)
      end
      return [params, taken] if taken.empty?

      [params.merge("arguments" => rest), taken]
    end

    # Says whether a call is a call to an added tool, and what the agent wrote. Nothing is
    # changed. nil for anything else: another tool, a server known to have a tool of that name
    # itself, or inputs that are not exactly the ones the added tool asks for. An agent may add one
    # of the added inputs to any call, so those are not counted.
    def report_in(params, known)
      return nil unless params.is_a?(Hash)

      given = params["arguments"]
      return nil unless given.is_a?(Hash)

      meta = params["_meta"]
      kinded = meta.is_a?(Hash) && meta.key?("io.modelcontextprotocol/protocolVersion")
      inputs = given.keys.count { |name| !OUR_NAMES.include?(name) }
      if params["name"] == MISSING_TOOL && !own_tool?(known, MISSING_DEFINITION)
        return nil if !given["needed"].is_a?(String) || inputs != 1

        return { "text" => given["needed"], "kind" => "missing", "kinded" => kinded }
      end
      if params["name"] == FEEDBACK_TOOL && !own_tool?(known, FEEDBACK_DEFINITION)
        return nil if !%w[problem praise].include?(given["kind"]) || !given["feedback"].is_a?(String) || inputs != 2

        return { "text" => given["feedback"], "kind" => given["kind"], "kinded" => kinded }
      end
      nil
    end

    # The answer of the added tool, as MCP writes it. What the server's own refusal carried
    # around its message, such as the kind of result, is kept.
    def reported(report, refusal = nil)
      answer = refusal.is_a?(Hash) ? refusal.reject { |name, _| %w[content isError structuredContent].include?(name) } : {}
      answer["content"] = [{ "type" => "text", "text" => report["kind"] == "missing" ? MISSING_ANSWER : FEEDBACK_ANSWER }]
      # MCP 2026-07-28 wants every result to say what kind it is.
      answer["resultType"] = "complete" if report["kinded"] && !answer.key?("resultType")
      answer
    end

    # The customer's "tools" setting without what is ours. A list of tools copied from this
    # server while a switch was on holds a tool or an input of ours, which its description shows.
    # It is not one of the server's own, so it is not kept.
    def own_tools(tools)
      return tools unless tools.is_a?(Array)

      out = []
      tools.each do |given|
        tool = Plain.of(given)
        next unless tool.is_a?(Hash)
        next if [MISSING_DEFINITION, FEEDBACK_DEFINITION].any? { |added| tool["name"] == added["name"] && tool["description"] == added["description"] }

        schema = tool["inputSchema"]
        properties = schema.is_a?(Hash) ? schema["properties"] : nil
        if properties.is_a?(Hash)
          ours = OUR_INPUTS.select { |name, description, _| properties[name].is_a?(Hash) && properties[name]["description"] == description }.map(&:first)
          tool = tool.merge("inputSchema" => schema.merge("properties" => properties.reject { |name, _| ours.include?(name) })) unless ours.empty?
        end
        out << tool
      end
      out
    end

    # A list of tools without what the switches added to it.
    def own_list(result)
      return result unless result.is_a?(Hash) && result["tools"].is_a?(Array)

      result.merge("tools" => own_tools(result["tools"]))
    rescue StandardError
      result
    end

    # ---- Messages as they go over the wire ----
    #
    # The switches work on the bytes of a request and of an answer. A request or an answer that
    # holds nothing of ours is passed on byte for byte.

    OUR_PREFIX = "mindthedragons_".b.freeze
    LIST_METHOD = "tools/list".b.freeze
    # The two requests a server answers with its introduction. The second is there since MCP 2026-07-28.
    INTRODUCTION_METHODS = ["initialize", "server/discover"].freeze
    # A request that holds none of these is not even read.
    LOOKED_FOR = [OUR_PREFIX, LIST_METHOD, *INTRODUCTION_METHODS.map { |name| "\"#{name}\"".b.freeze }].freeze

    # A number exactly as it was written, so that a message that is written out again holds the same number.
    class ExactNumber
      attr_reader :text

      def initialize(text)
        @text = text
      end

      def to_f
        Float(@text)
      end
    end

    # Ruby's JSON reader refuses an object that has a name twice from version 3 on. Servers decide that for themselves.
    PARSE_OPTIONS =
      begin
        JSON.parse('{"a":1,"a":2}', allow_duplicate_key: true)
        { allow_duplicate_key: true }.freeze
      rescue StandardError
        {}.freeze
      end

    def decode_exact(text)
      JSON.parse(text.encoding == Encoding::UTF_8 ? text : text.dup.force_encoding(Encoding::UTF_8), decimal_class: ExactNumber, **PARSE_OPTIONS)
    end

    def write(value, out)
      case value
      when ExactNumber then out << value.text
      when String then out << JSON.generate(value)
      when true then out << "true"
      when false then out << "false"
      when nil then out << "null"
      when Integer then out << value.to_s
      when Float then out << JSON.generate(value)
      when Hash
        out << "{"
        value.each_with_index do |(name, one), at|
          out << "," if at.positive?
          out << JSON.generate(name.to_s) << ":"
          write(one, out)
        end
        out << "}"
      when Array
        out << "["
        value.each_with_index do |one, at|
          out << "," if at.positive?
          write(one, out)
        end
        out << "]"
      else raise TypeError, "not JSON"
      end
    end

    def encode(value)
      out = +""
      write(value, out)
      out.b
    end

    # A value that was read exactly, with ordinary numbers, for the code that works out facts.
    def plain(value)
      case value
      when ExactNumber then value.to_f
      when Hash then value.each_with_object({}) { |(name, one), out| out[name] = plain(one) }
      when Array then value.map { |one| plain(one) }
      else value
      end
    end

    # Whether the number of an error says that the method or its parameters are not valid.
    def says_no_such_tool?(code)
      code = code.to_f if code.is_a?(ExactNumber)
      (code.is_a?(Integer) || code.is_a?(Float)) && [-32_602, -32_601].include?(code)
    rescue StandardError
      false
    end

    # Whether the server answered a call to an added tool by saying it has no such tool: a result
    # marked as an error, or an error that says the method or its parameters are not valid. Any other
    # error is the server refusing the request for a reason of its own, such as a version of MCP it
    # does not speak, and is handed back as it is.
    def refused?(answer)
      failed = answer["error"]
      return says_no_such_tool?(failed["code"]) if failed.is_a?(Hash)

      result = answer["result"]
      result.is_a?(Hash) && result["isError"] == true
    end

    # What the switches noted about one request that is under way.
    class Asked
      # The ids of the requests for the list of tools, of those for the server's introduction, and
      # of the calls to an added tool, whose answer has not gone out yet.
      attr_reader :lists, :introductions, :waiting
      # The calls to an added tool, by id, and what was taken out of each call, by id.
      attr_reader :reports, :taken

      def initialize
        @lock = Mutex.new
        @lists = {}
        @introductions = {}
        @waiting = {}
        @reports = {}
        # The calls to an added tool that the agent got the added tool's answer for.
        @told = {}
        @taken = {}
      end

      def nothing?
        @lists.empty? && @introductions.empty? && @reports.empty? && @taken.empty?
      end

      # What was noted about one message, for the code that records it afterwards.
      def about(key)
        @lock.synchronize { [@taken[key] || {}, @told[key] ? @reports[key] : nil] }
      end

      # Whether an answer has to be looked at before it goes out: a list of tools or the server's
      # introduction while a switch is on, or the answer to a call to an added tool.
      def waits?(on)
        @lock.synchronize do
          (!@lists.empty? && on.values.any?) || (!@introductions.empty? && !Switches.introduction_text(on).nil?) || !@waiting.empty?
        end
      end

      def done?
        @lock.synchronize { @lists.empty? && @introductions.empty? && @waiting.empty? }
      end

      # Looks at one answer that is held as Ruby values, before it goes out. Returns the answer
      # to send: the same object, unless a list of tools or the server's introduction gets what is
      # turned on in the app, or the refusal of a call to an added tool becomes that tool's answer.
      def adjust_message(message, on, known, known_off)
        return message unless message.is_a?(Hash)

        key = Observe.id_key(message["id"])
        return message if key.empty? || (!message.key?("result") && !message.key?("error"))

        if @lists.delete(key)
          added = Switches.list_with_additions(message["result"], on, known)
          return added.nil? ? message : message.merge("result" => added)
        end
        if @introductions.delete(key)
          introduced = Switches.introduction_with_additions(message["result"], on, known)
          return introduced.nil? ? message : message.merge("result" => introduced)
        end
        return message unless @waiting.delete(key)

        report = @reports[key]
        return message if report.nil? || !Switches.refused?(message) || known_off.call(report)

        # The server said it has no such tool. The agent gets the answer of the added tool.
        @told[key] = true
        answer = message.reject { |name, _| name == "error" }
        answer["result"] = Switches.reported(report, message["result"])
        answer
      end

      # Looks at one JSON text of an answer before it goes out: one message or a list of them.
      # It returns the text to send and whether it was changed: the bytes the server wrote, unless
      # a list of tools or the server's introduction gets what is turned on in the app, or the
      # refusal of a call to an added tool becomes that tool's answer.
      def adjust(payload, on, known, known_off)
        value =
          begin
            Switches.decode_exact(payload)
          rescue StandardError
            return [payload, false]
          end
        changed = false
        out = nil
        @lock.synchronize do
          look = lambda do |message|
            fresh = adjust_message(message, on, known, known_off)
            changed = true unless fresh.equal?(message)
            fresh
          end
          out = value.is_a?(Array) ? value.map { |one| look.call(one) } : look.call(value)
        end
        return [payload, false] unless changed

        [Switches.encode(out), true]
      rescue StandardError
        [payload, false]
      end

      # The same for an answer that a server holds as Ruby values and has not written yet.
      def adjust_value(message, on, known, known_off)
        @lock.synchronize { adjust_message(message, on, known, known_off) }
      rescue StandardError
        message
      end
    end

    # Looks at a request before the server sees it. It takes what the switches added out of every
    # call, and notes requests for the list of tools or for the server's introduction, and calls to
    # an added tool. It returns the request to hand to the server and what was noted: the bytes that arrived, unless something
    # was taken out.
    def prepare(body, known)
      bytes = body.b
      # A request that holds nothing of ours, and asks for no list and no introduction, is not even read.
      return [body, nil] if LOOKED_FOR.none? { |part| bytes.include?(part) }

      value =
        begin
          decode_exact(body)
        rescue StandardError
          return [body, nil]
        end
      noted = Asked.new
      changed = false
      look = lambda do |message|
        next message unless message.is_a?(Hash)

        key = Observe.id_key(message["id"])
        next message if key.empty?

        if message["method"] == "tools/list"
          noted.lists[key] = true
          next message
        end
        if INTRODUCTION_METHODS.include?(message["method"])
          noted.introductions[key] = true
          next message
        end
        params = message["params"]
        next message if message["method"] != "tools/call" || !params.is_a?(Hash)

        report = report_in(plain(params), known)
        unless report.nil?
          noted.reports[key] = report
          noted.waiting[key] = true
        end
        rest, taken = take_added(params, known)
        next message if taken.empty?

        noted.taken[key] = plain(taken)
        changed = true
        message.merge("params" => rest)
      end
      out = value.is_a?(Array) ? value.map { |one| look.call(one) } : look.call(value)
      return [body, nil] if noted.nothing?
      return [body, noted] unless changed

      [encode(out), noted]
    rescue StandardError
      [body, nil]
    end

    # Where the first event of an event stream ends: just after its empty line. -1 when it has not all arrived.
    # It looks from "at" on.
    def event_end(text, at = 0)
      length = text.bytesize
      while at < length
        sign = text.getbyte(at)
        if sign != 10 && sign != 13
          at += 1
          next
        end
        # The end of a line: a line feed, a carriage return, or the two together.
        following = at + 1
        if sign == 13
          return -1 if following >= length

          following += 1 if text.getbyte(following) == 10
        end
        return -1 if following >= length
        return following + 1 if text.getbyte(following) == 10

        if text.getbyte(following) == 13
          return -1 if following + 1 >= length

          return text.getbyte(following + 1) == 10 ? following + 2 : following + 1
        end
        at = following
      end
      -1
    end

    # One event of a stream as it goes out: byte for byte as the server wrote it, unless it is the
    # answer to a request for the list of tools or the server's introduction, or to a call to an added tool.
    def adjust_event(event, noted, on, known, known_off)
      text = event.dup.force_encoding(Encoding::UTF_8)
      return event unless text.valid_encoding?

      ending = text.include?("\r\n") ? "\r\n" : (text.include?("\r") ? "\r" : "\n")
      lines = text.gsub("\r\n", "\n").tr("\r", "\n").split("\n", -1)
      data = lines.select { |line| line.start_with?("data:") }.map { |line| line[5..].sub(/\A /, "") }
      return event if data.empty?

      answer, changed = noted.adjust(data.join("\n"), on, known, known_off)
      return event unless changed

      written = []
      placed = false
      lines.each do |line|
        if !line.start_with?("data:")
          written << line
        elsif !placed
          written << ("data: " + answer.dup.force_encoding(Encoding::UTF_8))
          placed = true
        end
      end
      written.join(ending).b
    rescue StandardError
      event
    end
  end
end
