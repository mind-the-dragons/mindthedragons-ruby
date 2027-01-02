# frozen_string_literal: true

# The Mind the Dragons Hatchling for Ruby: the recorder.
#
# It keeps the facts of finished tool calls in a list in memory and sends them afterwards, on a
# thread of its own. Rules this file must keep:
#   - It never slows or breaks a tool call. record only adds to a list in memory. Sending
#     happens on another thread and gives up after a short time. Neither one ever raises.
#   - By default it sends no value an agent sent, and it never sends what a tool sent back. There
#     is one exception, and it is off until the customer turns it on in the Mind the Dragons app,
#     for one tool and one input: the value of that input is then sent, either on every call or
#     only when a call was rejected because of it. The ingest service says what is turned on in
#     its answer to each batch. Such a value goes through Filters.safe_value first, which leaves
#     out secrets. With never_send_values the customer's own code rules it out, whatever the app says.
#   - The name of an input is sent only when that name is in the tool's own definition.
#   - An ID the customer's code gives for a call (its user, its account, or an ID of the
#     customer's own naming) is scrambled here, with a secret that is on this server, before it is
#     sent. The ID itself is sent only for an ID the customer turned on in the Mind the Dragons
#     app, only when it is a plain ID, and never when it is an email address. never_send_real_ids
#     rules it out.
#   - It has no dependencies. It uses only what comes with Ruby.

require "digest"
require "json"
require "monitor"
require "securerandom"

module MindTheDragons
  OUTCOMES = %w[success pending input_required invalid_arguments error timeout cancelled unknown].freeze
  FAILURE_KINDS = %w[validation permission timeout rate_limited upstream_4xx upstream_5xx cancelled internal].freeze
  # Why an input was not valid. A fixed list. Anything else is sent as "other".
  INVALID_REASONS = %w[missing wrong_type not_allowed_value wrong_format out_of_range other].freeze
  # The fields of a call's "_meta" in which AI apps send the ID of the chat a call belongs to.
  CHAT_SOURCES = ["openai/session", "com.anthropic/session", "vscode.conversationId", "gen_ai.conversation.id", "sessionId"].freeze
  MAX_OWN_IDS = 3

  # Plain values, as JSON holds them: the names of every object as text.
  module Plain
    module_function

    def of(value, depth = 0)
      return nil if depth > 64

      case value
      when Hash then value.each_with_object({}) { |(name, one), out| out[name.to_s] = of(one, depth + 1) }
      when Array then value.map { |one| of(one, depth + 1) }
      when Symbol then value.to_s
      when String, Integer, Float, true, false, nil then value
      else
        value.respond_to?(:to_h) ? of(value.to_h, depth + 1) : nil
      end
    end

    # One level only: the names of an object as text.
    def names(value)
      value.is_a?(Hash) ? value.transform_keys(&:to_s) : value
    end
  end

  # Writes a value as JSON with the names of every object in alphabetical order, so the same definition always gives the same text.
  def self.stable_json(value)
    case value
    when Array then "[" + value.map { |item| stable_json(item) }.join(",") + "]"
    when Hash
      named = value.transform_keys(&:to_s)
      "{" + named.keys.sort.map { |name| JSON.generate(name) + ":" + stable_json(named[name]) }.join(",") + "}"
    when String then JSON.generate(value)
    when Symbol then JSON.generate(value.to_s)
    when true, false, Integer, Float
      text = Filters.number_text(value)
      %w[NaN Infinity -Infinity].include?(text) ? "null" : text
    else "null"
    end
  end

  # A fingerprint of one tool definition: the first 16 hex characters of its SHA-256.
  def self.tool_version(definition)
    Digest::SHA256.hexdigest(stable_json(definition))[0, 16]
  end

  # Keeps the facts of tool calls in memory and sends them to Mind the Dragons.
  #
  # Make one with MindTheDragons.create_recorder. record never raises and never waits on the network.
  class Recorder
    # The name a chat's ID is scrambled under. It is not a name an ID of the customer's can have.
    CHAT_NAME = "(chat)"
    FORMAT_VERSION = 1
    MAX_QUEUE = 1000
    MAX_BATCH = 200
    PAUSE_ASK_EVERY_MS = 60 * 60 * 1000
    MAX_PAUSE_MS = 32 * 24 * 60 * 60 * 1000
    MAX_INVALID_INPUTS = 20
    MAX_VALUES = 20
    # What the ingest service said is turned on is trusted for this long.
    SETTINGS_FRESH_MS = 60_000
    REMEMBERED_MS = 30 * 24 * 60 * 60 * 1000
    MAX_REPORTS = 100
    ASK_BEFORE_SENDING_MS = 3000
    ASK_EVERY_MS = 30_000
    MAX_REQUEST_CHARACTERS = 200_000
    MAX_ANSWER_BYTES = 64 * 1024
    SAFE_NAME = /\A[A-Za-z0-9_.$-]{1,64}\z/.freeze
    SAFE_TOOL = /\A[A-Za-z0-9_.-]{1,128}\z/.freeze
    ID_NAME = /\A[A-Za-z][A-Za-z0-9_]{0,31}\z/.freeze
    MAX_ID_LENGTH = 512
    MAX_NAMES = 50
    NAMES_AGAIN_MS = 24 * 60 * 60 * 1000
    MAX_REMEMBERED_IDS = 5000
    # The largest size and number of items sent. Anything larger is sent as this.
    MAX_ANSWER_FACT = 1_000_000_000
    NEVER = -Float::INFINITY
    # Where records go when the customer's code gives no address. It is the same for every server.
    DEFAULT_ENDPOINT = "https://ingest.mindthedragons.com"
    WEB_ADDRESS = %r{\A(?:(https?)://)?([a-z0-9-]+(?:\.[a-z0-9-]+)*|\[::1\])(:[0-9]{1,5})?(/[a-z0-9._~%/-]*)?\z}i.freeze
    # The only hosts that may be reached over "http://": a stand-in on this same computer.
    THIS_COMPUTER = ["localhost", "127.0.0.1", "[::1]"].freeze

    KnownTool = Struct.new(:definition, :inputs, :required, :version)
    # One call that waits in memory for the next batch.
    Queued = Struct.new(
      :id, :time, :tool, :outcome, :failure_kind, :duration_ms, :answer, :input_bytes, :client, :user_agent, :vendor_client,
      :known, :invalid, :not_in_definition, :given, :sent, :version, :identity, :new_user, :intent, :intent_text, :model,
      :model_name, :liked, :error_text, :chat, :chat_value, :ids,
      keyword_init: true
    )
    # A report from an agent that waits for the next batch, with who sent it.
    Reported = Struct.new(:id, :time, :kind, :text, :client, :user_agent, :vendor_client, :identity, :new_user, :model, :model_name, :chat, :chat_value, :ids, keyword_init: true)

    attr_reader :endpoint

    def initialize(key, endpoint = nil, tools: nil, timeout: 10.0, never_send_values: false, id_secret: nil, never_send_real_ids: false,
                   never_send_address: false, send: nil, now: nil, wall: nil)
      @key = key.is_a?(String) ? key : ""
      base = Recorder.clean_endpoint(endpoint)
      # Without a usable address nothing leaves this server.
      @usable = !@key.empty? && !base.nil?
      base = base.to_s
      @endpoint = base
      @address = base + "/v1/records"
      @settings_address = base + "/v1/settings"
      @timeout = number?(timeout) && timeout.positive? ? timeout.to_f : 10.0
      @send = send || Recorder.method(:default_send)
      # A clock that only goes forward, in milliseconds, and the clock on the wall, in milliseconds since 1970.
      @now = now || -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) * 1000 }
      @wall = wall || -> { Time.now.to_f * 1000 }
      # Anything but a plain "no" rules values out, so a setting read from the environment as the text "true" or "1" works as meant.
      @no_values = never_send_values ? true : false
      @no_real_ids = never_send_real_ids ? true : false
      @no_address = never_send_address ? true : false
      # IDs are scrambled with a secret that is on this server: the customer's own, or the server's key.
      @id_secret = id_secret.is_a?(String) && !id_secret.empty? ? id_secret : @key
      @scrambled = {}
      # The real IDs that were sent, and when, so the same one is not sent with every call.
      @names_sent = {}
      @real_ids = {}
      # What the customer turned on in the app: for each tool, for each input, when its value is sent.
      @turned_on = {}
      @turned_on_at = NEVER
      @intent_on = @missing_on = @feedback_on = @model_on = @like_on = @errors_on = false
      @known = false
      @known_at = NEVER
      @asked_at = NEVER
      @ask_failed_at = NEVER
      @tools = {}
      @queue = []
      @reports = []
      @dropped = 0
      # The address this server was last reached at, in its safe form. It goes out with each batch.
      @reached_at = nil
      # The service can say that the server's plan takes no more records until a moment. Until then nothing is sent.
      @paused_until = 0.0
      @pause_asked_at = NEVER
      # Where the switches are remembered between one start and the next, and what was last written there.
      @memory_file = nil
      @remembered_text = ""
      @remembered_at = NEVER
      # One lock for what is kept in memory, and one so that only one batch is on its way at a time.
      @lock = Monitor.new
      @sending = Mutex.new
      set_tools(tools || [])
    end

    @told_about_endpoint = false
    @telling = Mutex.new

    # The address to send to, made safe: "https://" is added when it is missing, "http://" becomes
    # "https://", and nothing given means the usual address. The key goes out with every request, so
    # it never travels unprotected. Only a stand-in on this same computer may be reached over "http://".
    #
    # An address that cannot be used gives nil: then nothing is sent, and the log says so once.
    def self.clean_endpoint(given)
      return DEFAULT_ENDPOINT if given.nil?

      # Only plain letters: with "i", Ruby takes some letters of other alphabets for an "s" or a "k".
      text = given.is_a?(String) && given.ascii_only? ? given.strip : nil
      return DEFAULT_ENDPOINT if text == ""

      parts = !text.nil? && text.length <= 500 ? WEB_ADDRESS.match(text) : nil
      host = parts ? parts[2] : ""
      here = THIS_COMPUTER.include?(host.downcase)
      return tell_about_endpoint if parts.nil? || (!here && !host.include?("."))

      plain = parts[1].to_s.downcase == "http"
      # Port 80 is the port of "http://". It means nothing once the address is "https://".
      port = plain && !here && parts[3] == ":80" ? "" : parts[3].to_s
      "#{plain && here ? "http" : "https"}://#{host}#{port}#{parts[4].to_s.sub(%r{/+\z}, "")}"
    end

    # Says once, on standard error, that the address cannot be used. It never repeats what was
    # given, because that could be the key, put in the wrong place. Standard output is never
    # written to: it can be the connection to the AI app. Returns nil, and never raises.
    def self.tell_about_endpoint
      first = @telling.synchronize { !@told_about_endpoint && (@told_about_endpoint = true) }
      $stderr.write("Mind the Dragons: the \"endpoint\" setting is not a web address, so nothing is sent. Leave it out, or use #{DEFAULT_ENDPOINT}\n") if first
      nil
    rescue StandardError
      nil
    end
    private_class_method :tell_about_endpoint

    # Sends one request with what comes with Ruby. Returns the status and at most 64 KB of the answer.
    def self.default_send(method, address, headers, body, timeout)
      require "net/http"
      require "timeout"
      require "uri"
      uri = URI(address)
      http = Net::HTTP.new(uri.host, uri.port)
      http.use_ssl = uri.scheme == "https"
      http.open_timeout = timeout
      http.read_timeout = timeout
      http.write_timeout = timeout if http.respond_to?(:write_timeout=)
      http.max_retries = 0 if http.respond_to?(:max_retries=)
      request = (method == "GET" ? Net::HTTP::Get : Net::HTTP::Post).new(uri.request_uri, headers)
      request.body = body if body
      status = 0
      read = +""
      # The time counts for the whole request, so that an answer that comes in drops is given up on too.
      Timeout.timeout(timeout) do
        http.start do
          http.request(request) do |response|
            status = response.code.to_i
            return [status, nil] unless (200..299).cover?(status)

            response.read_body do |piece|
              read << piece
              return [status, nil] if read.bytesize > MAX_ANSWER_BYTES
            end
          end
        end
      end
      [status, read]
    end

    # ---- What the server's code calls ----

    # Call again whenever the server's tool definitions change.
    def set_tools(tools)
      known = {}
      (tools.is_a?(Array) ? tools : []).each do |given|
        definition = Plain.of(given)
        next unless definition.is_a?(Hash) && definition["name"].is_a?(String)

        schema = definition["inputSchema"].is_a?(Hash) ? definition["inputSchema"] : {}
        properties = schema["properties"]
        required = schema["required"]
        known[definition["name"]] = KnownTool.new(
          definition,
          properties.is_a?(Hash) ? properties.keys.grep(String) : [],
          required.is_a?(Array) ? required.grep(String) : [],
          nil
        )
      end
      @lock.synchronize { @tools = known }
      nil
    rescue StandardError
      # A problem in our code must never reach the customer's server.
      nil
    end

    # Adds one call to the list in memory. Fast, and never raises.
    #
    # The facts: tool, outcome, and optionally failure_kind, invalid_inputs, inputs, identity,
    # duration_ms, answer, input_bytes, client, user_agent, vendor_client, server_address, time.
    def record(call = nil, **facts)
      @lock.synchronize { keep((call.is_a?(Hash) ? Plain.names(call) : {}).merge(Plain.names(facts))) }
      nil
    rescue StandardError
      @lock.synchronize { @dropped += 1 }
      nil
    end

    # Two servers can share one recorder. What either of them never wants sent is never sent for both.
    def restrict(never_send_values: false, never_send_real_ids: false, never_send_address: false)
      @lock.synchronize do
        @no_values = true if never_send_values
        @no_real_ids = true if never_send_real_ids
        @no_address = true if never_send_address
        @reached_at = nil if @no_address
      end
    end

    # How many records were given up on since the start.
    def dropped
      @dropped
    end

    # Whether the service has paused this server: its plan takes no more records for now.
    def paused?
      @wall.call < @paused_until
    end

    # Whether anything waits in memory to be sent.
    def waiting?
      !@queue.empty? || !@reports.empty?
    end

    # Notes what an agent reported through an added tool. Fast, and never raises.
    def report(text, kind = "missing", seen = nil)
      @lock.synchronize do
        return if @no_values || @reports.length >= MAX_REPORTS || !%w[missing problem praise].include?(kind)

        safe = Filters.safe_reason(text)
        return if safe.nil?

        seen = Plain.names(seen || {})
        moment = seen["time"].is_a?(Time) ? seen["time"] : Time.at(@wall.call / 1000.0)
        one = Reported.new(
          id: SecureRandom.uuid, time: moment, kind: kind, text: safe,
          client: Filters.strip_spaces(Filters.header_text(seen["client"]))[0, 100],
          user_agent: Filters.header_text(seen["user_agent"]),
          vendor_client: Filters.header_text(seen["vendor_client"]),
          identity: safe_identity(seen["identity"]),
          new_user: Filters.new_user?(Plain.names(seen["identity"]), moment.to_f * 1000),
          chat: clean_chat(seen["chat"], seen["chat_source"])
        )
        if seen["intent_on"] == true
          one.model = "none"
          model_text = seen["model_text"]
          if model_text.is_a?(String) && said_something?(model_text)
            one.model_name = Filters.model_name(model_text)
            one.model = one.model_name.nil? ? "removed" : "given"
          end
        end
        @reports << one
      end
      nil
    rescue StandardError
      nil
    end

    # ---- What the switches in the app say ----

    def intent_listed?
      @intent_on && !@no_values && knows?
    end

    def model_listed?
      @model_on && !@no_values && knows?
    end

    def like_listed?
      @like_on && !@no_values && knows?
    end

    def missing_listed?
      @missing_on && !@no_values && knows?
    end

    def missing_known_off?
      !@missing_on && knows?
    end

    def feedback_listed?
      @feedback_on && !@no_values && knows?
    end

    def feedback_known_off?
      !@feedback_on && knows?
    end

    # What a list of tools goes out with, by the name of each switch.
    def listed
      { "intent" => intent_listed?, "model" => model_listed?, "like" => like_listed?, "missing" => missing_listed?, "feedback" => feedback_listed? }
    end

    # ---- What a server remembers about the switches between one start and the next ----
    #
    # A server that has just started does not know which switches are on in the Mind the Dragons
    # app until the ingest service has answered once. A server that is started for each chat, as
    # one over standard input and output is, would then never list what a switch adds. So a server
    # that allows the switches keeps which of them are on in a small file in the cache folder of
    # the computer it runs on, and a server that starts reads it at once. The file holds six
    # yes-or-no values and a time, and nothing else. What it says counts for 30 days at most, and
    # what the service says replaces it.

    # Says where the switches are remembered, and reads what an earlier start knew. It is
    # called once, when the server is given to the one line, never during a call. Never raises.
    def use_memory(folder, endpoint)
      return if folder.nil? || folder.to_s.empty? || @no_values

      # The name holds a fingerprint of the server's key, so that it cannot be guessed and holds nothing of the key.
      name = Digest::SHA256.hexdigest("mindthedragons-settings-v1\n" + endpoint + "\n" + @key)[0, 32]
      @lock.synchronize do
        @memory_file = File.join(folder.to_s, "switches-" + name + ".json")
        return if @known

        text = File.open(@memory_file, "rb") { |file| file.read(1001) }
        return if text.nil? || text.bytesize > 1000

        said = JSON.parse(text)
        at = said.is_a?(Hash) ? said["at"] : nil
        return if !number?(at) || at <= 0

        # What is remembered is not used when it is too old or says it is from the future.
        age = @wall.call - at
        return unless age >= -5 * 60 * 1000 && age <= REMEMBERED_MS

        @intent_on = said["intent"] == true
        @model_on = said["model"] == true
        @like_on = said["like"] == true
        @missing_on = said["missing"] == true
        @feedback_on = said["feedback"] == true
        @errors_on = said["errors"] == true
        @known = true
        @known_at = at
      end
      nil
    rescue StandardError, SystemCallError
      # Nothing is remembered. The server then lists nothing until it has heard from the service.
      nil
    end

    # Whether refresh would ask now. It only looks at what is in memory.
    def refresh_due?
      @usable && @now.call - @turned_on_at >= ASK_EVERY_MS && @now.call - @asked_at >= ASK_EVERY_MS
    end

    # Asks the ingest service what is turned on, unless it said so or was asked a short while ago. Never raises.
    def refresh
      return unless refresh_due?

      @asked_at = @now.call
      ask(@timeout * 1000)
      nil
    rescue StandardError
      nil
    end

    # Sends what is in the list. It waits on the network, so it runs on the Hatchling's own
    # thread. A server's code only calls it where the platform stops all work once an answer is
    # out, or before the program ends. Never raises.
    def flush
      @sending.synchronize { send_waiting }
      nil
    rescue StandardError
      nil
    end

    private

    def number?(value)
      value.is_a?(Integer) || value.is_a?(Float)
    end

    # A size or a count as it is sent: a whole number from 0 up, and never more than a billion.
    def fact(value)
      return nil unless number?(value)
      return nil if value.is_a?(Float) && !(value.finite? && value == value.floor)

      value >= 0 ? [value.to_i, MAX_ANSWER_FACT].min : nil
    end

    def iso(moment)
      moment.getutc.strftime("%Y-%m-%dT%H:%M:%S.%LZ")
    end

    def json(value)
      JSON.generate(value)
    end

    def said_something?(text)
      !Filters.strip_spaces(text[0, 2 * Filters::MAX_LOOKED_AT].gsub(Filters::SPACE_LIKE, " ")).empty?
    rescue StandardError
      false
    end

    # Reads the ID of a call's chat: text of 512 characters at most, from one of the known fields.
    def clean_chat(chat, source)
      return nil if !chat.is_a?(String) || !chat.valid_encoding? || Filters.utf16_length(chat) > 2 * MAX_ID_LENGTH
      return nil if !source.is_a?(String) || !CHAT_SOURCES.include?(source)

      text = Filters.trim(chat)
      !text.empty? && Filters.utf16_length(text) <= MAX_ID_LENGTH ? [text, source] : nil
    rescue StandardError
      nil
    end

    # Reads who a call is for from what the customer's code gave: "user" and "account" first,
    # then up to three IDs of the customer's own naming. An ID is text or a number. A name that says
    # it holds something private, such as "email" or "token", is left out, and so is an empty or very
    # long ID, the date an account was created, and any text that is written as a date.
    def clean_identity(given)
      return nil unless given.is_a?(Hash)

      given = Plain.names(given)
      out = []
      take = lambda do |name|
        raw = given[name]
        raw = raw.to_s if raw.is_a?(Symbol)
        if raw.is_a?(String)
          return false if !raw.valid_encoding? || Filters.utf16_length(raw) > 2 * MAX_ID_LENGTH
        elsif !number?(raw) || (raw.is_a?(Float) && !raw.finite?)
          return false
        end
        return false if !name.match?(ID_NAME) || Filters.private_name?(name) || Filters.says_when_created?(name)

        text = Filters.trim(raw.is_a?(String) ? raw : Filters.number_text(raw))
        return false if text.empty? || Filters.utf16_length(text) > MAX_ID_LENGTH
        # A date is not an ID. This catches a creation date given under a name of the customer's own.
        return false if raw.is_a?(String) && Filters.looks_like_date?(text)

        out << [name, text]
        true
      end
      %w[user account].each { |name| take.call(name) if given.key?(name) }
      own = 0
      given.each_key do |name|
        break if own >= MAX_OWN_IDS

        own += 1 if !%w[user account].include?(name) && take.call(name)
      end
      out.empty? ? nil : out
    end

    def safe_identity(given)
      clean_identity(given)
    rescue StandardError
      nil
    end

    # ---- Keeping a call ----

    def settings_fresh?
      @now.call - @turned_on_at <= SETTINGS_FRESH_MS
    end

    # Whether this copy knows which settings are on, and came to know it in the last 30 days.
    def knows?
      @known && (@wall.call - @known_at).abs <= REMEMBERED_MS
    end

    def keep(call)
      @reached_at = Filters.public_address(call["server_address"]) || @reached_at if call["server_address"] && !@no_address
      if @queue.length >= MAX_QUEUE
        @dropped += 1
        return
      end
      # A tool's name is sent as it is. Text that is not a plain name could be something an agent
      # wrote, so such a call is not recorded at all.
      tool = call["tool"]
      tool = tool.to_s if tool.is_a?(Symbol)
      return if !tool.is_a?(String) || !tool.valid_encoding? || !tool.match?(SAFE_TOOL)

      outcome = call["outcome"]
      outcome = outcome.to_s if outcome.is_a?(Symbol)
      return unless OUTCOMES.include?(outcome)

      known = @tools[tool]
      invalid = []
      not_in_definition = 0
      (call["invalid_inputs"].is_a?(Array) ? call["invalid_inputs"] : []).each do |given|
        item = Plain.names(given)
        name = item.is_a?(Hash) ? item["name"] : nil
        name = name.to_s if name.is_a?(Symbol)
        # Only a name that the tool's own definition contains is kept. Anything else could be text an agent wrote.
        allowed = !known.nil? && name.is_a?(String) && known.inputs.include?(name) && name.match?(SAFE_NAME)
        if !allowed || invalid.length >= MAX_INVALID_INPUTS
          not_in_definition += 1
          next
        end
        reason = item["reason"].to_s
        invalid << { "name" => name, "reason" => INVALID_REASONS.include?(reason) ? reason : "other" }
      end

      moment = call["time"].is_a?(Time) ? call["time"] : Time.at(@wall.call / 1000.0)
      failure_kind = call["failure_kind"].is_a?(Symbol) ? call["failure_kind"].to_s : call["failure_kind"]
      identity = Plain.names(call["identity"])
      item = Queued.new(
        id: SecureRandom.uuid, time: moment, tool: tool, outcome: outcome,
        failure_kind: FAILURE_KINDS.include?(failure_kind) ? failure_kind : nil,
        duration_ms: call["duration_ms"],
        answer: call["answer"].is_a?(Hash) ? Plain.names(call["answer"]) : nil,
        input_bytes: call["input_bytes"], client: call["client"], user_agent: call["user_agent"], vendor_client: call["vendor_client"],
        known: known, invalid: invalid, not_in_definition: not_in_definition,
        # The call's inputs are not kept with the facts. Only the small copy made by keep_inputs is.
        given: keep_inputs(tool, call["inputs"], known),
        sent: {},
        identity: safe_identity(identity),
        new_user: Filters.new_user?(identity, moment.to_f * 1000),
        chat: clean_chat(call["chat"], call["chat_source"])
      )

      # The message of a call that did not work is kept only after the filter for secrets, and not
      # at all once this copy knows that "error messages" is off, which it is unless the customer turned it on.
      error_text = call["error_text"]
      if !@no_values && error_text.is_a?(String) && error_text.valid_encoding? && !Filters.trim(error_text).empty? && (@errors_on || !knows?)
        item.error_text = Filters.safe_reason(error_text)
      end

      # What the switches in the app add. Each is kept only when the customer's code allows them.
      if call["intent_on"] == true && !@no_values
        item.intent = "none"
        intent_text = call["intent_text"]
        if intent_text.is_a?(String) && intent_text.valid_encoding? && !Filters.trim(intent_text).empty?
          item.intent_text = Filters.safe_reason(intent_text)
          item.intent = item.intent_text.nil? ? "removed" : "given"
        end
        item.model = "none"
        model_text = call["model_text"]
        if model_text.is_a?(String) && said_something?(model_text)
          item.model_name = Filters.model_name(model_text)
          item.model = item.model_name.nil? ? "removed" : "given"
        end
        item.liked = Filters.like_answer(call["like_text"]) || "none"
      end
      @queue << item
    end

    # Keeps a small copy of what the agent sent, in memory, until the batch has gone out.
    #
    # Only inputs that the tool's own definition contains are kept, only text, numbers and true
    # or false, a few of them, and a long text is cut. Nothing is kept when the customer's code
    # rules values out, when the tool's definition is not known, or when the service said moments
    # ago that nothing is on for this tool.
    def keep_inputs(tool, given, known)
      return nil if @no_values || known.nil? || !given.is_a?(Hash)
      return nil if settings_fresh? && !@turned_on.key?(tool)

      kept = {}
      given.each do |name, value|
        break if kept.length >= MAX_VALUES

        name = name.to_s if name.is_a?(Symbol)
        next if !name.is_a?(String) || !known.inputs.include?(name) || !name.match?(SAFE_NAME)

        if value.is_a?(String)
          kept[name] = value[0, 2 * Filters::MAX_LOOKED_AT]
        elsif value == true || value == false || number?(value)
          kept[name] = value
        end
      end
      kept.empty? ? nil : kept
    end

    # Reads what is turned on from an answer of the ingest service. An answer without that part changes nothing.
    def take_settings(answer)
      settings = answer.is_a?(Hash) ? answer["settings"] : nil
      return unless settings.is_a?(Hash)

      listed = settings["values"]
      real = settings["real_ids"]
      return if !listed.is_a?(Hash) && !real.is_a?(Array)

      @lock.synchronize do
        # The answer says what is on. Whatever it does not list is off: values and real IDs alike.
        @real_ids = {}
        (real.is_a?(Array) ? real : []).each { |name| @real_ids[name] = true if name.is_a?(String) && name.match?(ID_NAME) }
        turned_on = {}
        (listed.is_a?(Hash) ? listed : {}).each do |tool, inputs|
          turned_on[tool] = (inputs.is_a?(Hash) ? inputs : {}).select { |_name, mode| %w[all rejected].include?(mode) }
        end
        @turned_on = turned_on
        @intent_on = settings["intent"] == true
        @missing_on = settings["missing"] == true
        @feedback_on = settings["feedback"] == true
        @model_on = settings["model"] == true
        @like_on = settings["like"] == true
        # A word and not a yes or no: only the word this code knows turns it on.
        @errors_on = settings["errors"] == "message"
        # A moment the service names, never one further away than a little over a month: an
        # answer that is wrong cannot silence a server for good.
        pause = parse_moment(settings["pause_until"])
        was_paused = @wall.call < @paused_until
        @paused_until = pause.nil? ? 0.0 : [pause, @wall.call + MAX_PAUSE_MS].min
        @pause_asked_at = @now.call if @wall.call < @paused_until && !was_paused
        @turned_on_at = @now.call
        @known = true
        @known_at = @wall.call
      end
    end

    # The service says the server's key is not valid. Nothing a switch adds is listed any more.
    def forget
      @lock.synchronize do
        @errors_on = @intent_on = @model_on = @like_on = @missing_on = @feedback_on = false
        @known = true
        @known_at = @wall.call
      end
    end

    # Writes which switches are on to the file, after the service said so. It writes when
    # something changed, and otherwise once an hour. Never raises.
    def remember
      file = @memory_file
      return if file.nil? || @no_values

      said = { "intent" => @intent_on, "model" => @model_on, "like" => @like_on, "missing" => @missing_on, "feedback" => @feedback_on, "errors" => @errors_on }
      text = JSON.generate(said)
      return if text == @remembered_text && @now.call - @remembered_at < 60 * 60 * 1000

      folder = File.dirname(file)
      Dir.mkdir(folder, 0o700) unless File.directory?(folder)
      # Written under another name first, so that a server that starts never reads half a file.
      draft = file + ".tmp"
      File.write(draft, JSON.generate(said.merge("at" => @wall.call.to_i)))
      File.rename(draft, file)
      # Noted only once it is written, so that a write that failed is tried again.
      @remembered_text = text
      @remembered_at = @now.call
    rescue StandardError, SystemCallError
      nil
    end

    def headers
      { "Authorization" => "Bearer " + @key, "X-MTD-SDK" => SDK + "/" + VERSION, "User-Agent" => SDK + "/" + VERSION }
    end

    # Asks the service once what is turned on. Never raises, and notes when it got no usable answer.
    def ask(within_ms)
      before = @turned_on_at
      begin
        status, body = @send.call("GET", @settings_address, headers, nil, [0.1, within_ms / 1000.0].max)
        if (200..299).cover?(status)
          settings = read_json(body)
          unless settings.nil?
            take_settings({ "settings" => settings })
            remember
          end
        elsif [401, 403].include?(status)
          # The key is not valid any more, for example because the server was removed in the app.
          forget
          remember
        end
      rescue StandardError
        # Nothing is known. What was known before stays until it is too old to trust.
        nil
      end
      @ask_failed_at = @now.call if @turned_on_at == before
    end

    # ---- Sending ----

    def hmac_hex(secret, text)
      key = secret.b
      key = Digest::SHA256.digest(key) if key.bytesize > 64
      key = key.ljust(64, "\0".b)
      inner = Digest::SHA256.digest(key.unpack("C*").map { |byte| byte ^ 0x36 }.pack("C*") + text.b)
      Digest::SHA256.hexdigest(key.unpack("C*").map { |byte| byte ^ 0x5c }.pack("C*") + inner)
    end

    # Scrambles one ID: a keyed fingerprint (HMAC-SHA-256) of the ID and its name, cut to 32 hex
    # characters. The same ID always gives the same text, and the text cannot be turned back into
    # the ID without the secret.
    def scramble(name, value)
      what = name + "\0" + value
      known = @scrambled[what]
      return known unless known.nil?

      text = hmac_hex(@id_secret, "mindthedragons-id-v1\0" + what)[0, 32]
      @scrambled.clear if @scrambled.length >= MAX_REMEMBERED_IDS
      @scrambled[what] = text
    end

    # Scrambles the IDs of one call. If that fails, the call goes out without them. An ID is never sent in its place.
    def scramble_ids(item)
      if item.identity
        begin
          item.ids = item.identity.map { |name, value| { "name" => name, "value" => scramble(name, value) } }
        rescue StandardError
          item.identity = nil
          item.ids = nil
        end
      end
      return unless item.chat

      begin
        item.chat_value = scramble(CHAT_NAME, item.chat[0])
      rescue StandardError
        item.chat = nil
      end
    end

    # The values of one call that may be sent now and have not been sent yet: an input the
    # customer turned on for every call, or one turned on for rejected calls when this call was
    # rejected because of it. Nothing is sent on what the service said a while ago. Each value
    # goes through the filter for secrets.
    def values_of(item)
      out = []
      return out if @no_values || item.given.nil? || !settings_fresh?

      modes = @turned_on[item.tool]
      return out if modes.nil? || modes.empty?

      item.given.each do |name, raw|
        next if item.sent[name]

        mode = modes[name]
        reason = item.invalid.find { |one| one["name"] == name }&.fetch("reason")
        # "other" means the input was only mentioned in the server's message. That is enough to
        # count the call against the input, and not enough to send its value as the rejected one.
        rejected = !reason.nil? && reason != "other"
        next if mode != "all" && !(mode == "rejected" && rejected)

        item.sent[name] = true
        value = Filters.safe_value(name, raw)
        next if value.nil?

        one = { "name" => name, "value" => value }
        one["rejected"] = true if rejected
        out << one
      end
      out
    end

    def definition_of(item)
      return nil if item.known.nil? || item.version.nil?

      [item.version, {
        "v" => FORMAT_VERSION, "type" => "tool_definition", "id" => "def-" + item.version, "time" => iso(item.time), "tool" => item.tool,
        "tool_version" => item.version,
        "inputs" => item.known.inputs.select { |name| name.match?(SAFE_NAME) },
        "required" => item.known.required.select { |name| name.match?(SAFE_NAME) }
      }]
    end

    def values_record(item, prefix, values)
      record = { "v" => FORMAT_VERSION, "type" => "tool_values", "id" => prefix + "-" + item.id, "time" => iso(item.time), "tool" => item.tool }
      record["tool_version"] = item.version if item.version
      record["call_id"] = item.id
      record["values"] = values
      [record, definition_of(item)]
    end

    # The real IDs of a batch that may be sent now: for an ID the customer turned on in the app,
    # when the service said so moments ago, when it is a plain ID, and when it was not sent in the
    # last day. Each goes next to its scrambled form.
    def names_of(batch)
      out = []
      return out if @no_real_ids || @real_ids.empty? || !settings_fresh?

      taken = {}
      batch.each do |item|
        (item.identity || []).each_with_index do |(name, real), at|
          value = item.ids && at < item.ids.length ? item.ids[at]["value"] : nil
          next if value.nil? || !@real_ids[name] || !Filters.plain_id?(real)

          what = name + "\0" + value
          sent_at = @names_sent[what]
          next if taken[what] || (!sent_at.nil? && @now.call - sent_at < NAMES_AGAIN_MS)

          taken[what] = true
          out << { "name" => name, "value" => value, "real" => real }
        end
      end
      out
    end

    def names_records(names)
      names.each_slice(MAX_NAMES).map do |some|
        [{ "v" => FORMAT_VERSION, "type" => "identity_names", "id" => "idn-" + SecureRandom.uuid, "time" => iso(Time.at(@wall.call / 1000.0)), "names" => some }, nil]
      end
    end

    # Notes which real IDs were sent. A real ID whose name the service no longer lists was not kept, so it is not noted.
    def remember_names(names)
      @names_sent.clear if @names_sent.length + names.length > MAX_REMEMBERED_IDS
      names.each do |one|
        @names_sent[one["name"] + "\0" + one["value"]] = @now.call if @real_ids[one["name"]] && settings_fresh?
      end
    end

    # Sends one request. Two tries: the second covers a service that was still starting.
    def post_once(records)
      body = json({ "records" => records })
      sent_with = headers.merge("Content-Type" => "application/json")
      sent_with["X-MTD-Address"] = @reached_at if @reached_at
      2.times do
        status, answer = @send.call("POST", @address, sent_with, body, @timeout)
        if (200..299).cover?(status)
          said = read_json(answer)
          unless said.nil?
            take_settings(said)
            remember
          end
          return true
        end
        # A refusal such as a wrong key will not change on a second try.
        return false if status < 500 && status != 429
      rescue StandardError
        # Try once more.
        nil
      end
      false
    end

    # Sends records in requests that stay under the ingest service's limits. Every request
    # starts with the tool definitions its records need, because the service checks input names
    # against them. Each record keeps its id, so a request that arrives twice is counted once.
    def post(outgoing)
      records = []
      definitions = {}
      size = 0
      outgoing.each do |record, definition|
        needed = definition && !definitions[definition[0]] ? definition : nil
        added = json(record).length + (needed ? json(needed[1]).length : 0)
        if !records.empty? && (records.length >= MAX_BATCH || size + added > MAX_REQUEST_CHARACTERS)
          return false unless post_once(records)

          records = []
          definitions = {}
          size = 0
          needed = definition
        end
        if needed
          definitions[needed[0]] = true
          records << needed[1]
        end
        records << record
        size += added
      end
      records.empty? || post_once(records)
    end

    def send_waiting
      batch = told = nil
      @lock.synchronize do
        batch = @queue
        @queue = []
        told = @reports
        @reports = []
      end
      return if batch.empty? && told.empty?
      return unless @usable

      # Paused by the service: nothing is sent.
      if @wall.call < @paused_until
        if @now.call - @pause_asked_at >= PAUSE_ASK_EVERY_MS
          @pause_asked_at = @now.call
          ask([@timeout * 1000, ASK_BEFORE_SENDING_MS].min)
        end
        return if @wall.call < @paused_until
      end
      begin
        # What a switch in the app adds is sent only when the service said moments ago that the
        # customer has it turned on. This runs after the answer has gone out, so asking first
        # makes nothing wait. It is not asked again when a question got no usable answer a
        # short while ago.
        wanted = !told.empty? || batch.any? { |item| !item.intent.nil? || (@errors_on && !item.error_text.nil?) }
        if !settings_fresh? && @now.call - @ask_failed_at >= ASK_EVERY_MS && wanted
          @asked_at = @now.call
          ask([@timeout * 1000, ASK_BEFORE_SENDING_MS].min)
        end
        fresh = settings_fresh? && !@no_values
        with_intent = @intent_on && fresh
        with_model = @model_on && fresh
        with_like = @like_on && fresh
        with_errors = @errors_on && fresh
        outgoing = []
        batch.each do |item|
          # The definition of each tool goes along with every request that has a record about it.
          unless item.known.nil?
            item.known.version ||= MindTheDragons.tool_version(item.known.definition)
            item.version = item.known.version
          end
          scramble_ids(item)
          record = { "v" => FORMAT_VERSION, "type" => "tool_call", "id" => item.id, "time" => iso(item.time), "tool" => item.tool }
          record["tool_version"] = item.version if item.version
          record["outcome"] = item.outcome
          record["failure_kind"] = item.failure_kind if item.failure_kind
          record["invalid_inputs"] = item.invalid unless item.invalid.empty?
          record["invalid_inputs_not_in_definition"] = item.not_in_definition if item.not_in_definition.positive?
          if number?(item.duration_ms) && item.duration_ms.to_f.finite?
            record["duration_ms"] = [0, (item.duration_ms + 0.5).floor].max
          end
          # What a successful call sent back: only whether it was empty, how many items, and its size.
          answer = item.answer
          if item.outcome == "success" && answer && [true, false].include?(answer["empty"]) && !fact(answer["bytes"]).nil?
            record["answer_empty"] = answer["empty"]
            record["answer_bytes"] = fact(answer["bytes"])
            record["answer_items"] = fact(answer["items"]) unless fact(answer["items"]).nil?
          end
          # The size of what the agent sent. Never what it sent.
          record["input_bytes"] = fact(item.input_bytes) unless fact(item.input_bytes).nil?
          client = Filters.strip_spaces(Filters.header_text(item.client))
          record["client"] = client[0, 100] unless client.empty?
          record["user_agent"] = Filters.header_text(item.user_agent) unless Filters.header_text(item.user_agent).empty?
          record["vendor_client"] = Filters.header_text(item.vendor_client) unless Filters.header_text(item.vendor_client).empty?
          record["identity"] = item.ids if item.ids
          # "New" is said about the user, so it goes out only with the user's scrambled ID.
          if [true, false].include?(item.new_user) && item.ids && item.ids.any? { |one| one["name"] == "user" }
            record["new_user"] = item.new_user
          end
          # Which chat the call belongs to, when the AI app says so: the scrambled ID and the field it came in.
          if item.chat && item.chat_value
            record["chat"] = item.chat_value
            record["chat_source"] = item.chat[1]
          end
          if with_intent && item.intent
            record["intent"] = item.intent
            record["intent_text"] = item.intent_text if item.intent == "given" && !item.intent_text.nil?
          end
          if with_model && item.model
            record["model"] = item.model
            record["model_name"] = item.model_name if item.model == "given" && !item.model_name.nil?
          end
          record["liked"] = item.liked if with_like && item.liked
          # With "error messages" on: the message a call that did not work answered with, after the filter for secrets.
          record["error_text"] = item.error_text if with_errors && !item.error_text.nil? && item.outcome != "success"
          outgoing << [record, definition_of(item)]
          values = values_of(item)
          outgoing << values_record(item, "val", values) unless values.empty?
        end
        # What agents reported through an added tool, when the service said moments ago that the
        # customer has the switch for that kind of report turned on. Otherwise it is thrown away here.
        if fresh
          told.each do |one|
            next if one.kind == "missing" ? !@missing_on : !@feedback_on

            scramble_ids(one)
            report = { "v" => FORMAT_VERSION, "type" => "agent_report", "id" => one.id, "time" => iso(one.time), "kind" => one.kind, "text" => one.text }
            report["client"] = one.client unless one.client.to_s.empty?
            report["user_agent"] = one.user_agent unless one.user_agent.to_s.empty?
            report["vendor_client"] = one.vendor_client unless one.vendor_client.to_s.empty?
            report["identity"] = one.ids if one.ids
            report["new_user"] = one.new_user if [true, false].include?(one.new_user) && one.ids && one.ids.any? { |id| id["name"] == "user" }
            if one.chat && one.chat_value
              report["chat"] = one.chat_value
              report["chat_source"] = one.chat[1]
            end
            if with_model && one.model
              report["model"] = one.model
              report["model_name"] = one.model_name if one.model == "given" && !one.model_name.nil?
            end
            outgoing << [report, nil]
          end
        end
        # Real IDs the customer turned on, when the service said so moments ago.
        names = names_of(batch)
        outgoing.concat(names_records(names))
        raise "not accepted" unless post(outgoing)

        remember_names(names)
      rescue StandardError
        # We give up on this batch. We do not promise that every record arrives.
        @lock.synchronize { @dropped += batch.length }
        return
      end
      # The answer may have said that the server is paused. Then nothing more is sent.
      return if @wall.call < @paused_until

      begin
        # The answer just said what is turned on. A value that was not sent with its call,
        # because this copy had not heard yet or had heard too long ago, is sent now. So a
        # server never has to ask first, and nothing is sent on a guess.
        late = []
        batch.each do |item|
          values = values_of(item)
          late << values_record(item, "va2", values) unless values.empty?
        end
        names = names_of(batch)
        late.concat(names_records(names))
        remember_names(names) if !late.empty? && post(late)
      rescue StandardError
        # The calls themselves were recorded. Values and real IDs that could not be sent are given up on.
        nil
      end
    end

    # Reads an answer of the ingest service as JSON. nil when it is empty, too large or cannot be read.
    def read_json(body)
      return nil if body.nil? || body.empty? || body.bytesize > MAX_ANSWER_BYTES

      JSON.parse(body.dup.force_encoding(Encoding::UTF_8))
    rescue StandardError
      nil
    end

    MOMENT = /\A([0-9]{4})-([0-9]{2})-([0-9]{2})T([0-9]{2}):([0-9]{2}):([0-9]{2})(?:\.([0-9]+))?(Z|[+-][0-9]{2}:[0-9]{2})\z/.freeze

    # Reads a moment the service names, such as "2027-01-01T00:00:00Z", in milliseconds since 1970.
    def parse_moment(text)
      return nil if !text.is_a?(String) || text.length > 40

      parts = MOMENT.match(text)
      return nil unless parts

      year, month, day, hour, minute, second = (1..6).map { |at| parts[at].to_i }
      moment = Time.utc(year, month, day, hour, minute, [second, 59].min).to_f * 1000
      moment += ((parts[7] || "") + "000")[0, 3].to_i
      zone = parts[8]
      moment -= (zone[0] == "-" ? -1 : 1) * (zone[1, 2].to_i * 60 + zone[4, 2].to_i) * 60_000 unless zone == "Z"
      moment
    rescue StandardError
      nil
    end
  end
end
