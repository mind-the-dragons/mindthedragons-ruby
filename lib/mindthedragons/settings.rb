# frozen_string_literal: true

module MindTheDragons
  # What the "identify" setting is given about one call. Which parts are there depends on how the server is reached.
  #
  # headers: the headers of the HTTP request the call came in, with names in small letters. Empty for a call that did not come over HTTP.
  # env: for a server on the web, the Rack environment of the request.
  Seen = Struct.new(:headers, :env, keyword_init: true)

  # Says who the call under way is for, from inside a tool: MindTheDragons.identify(user: user.id, account: account.id).
  #
  # It only notes the IDs in memory. It adds no waiting and never raises. It adds to what the
  # "identify" setting says, and wins where both name the same ID. Each ID is scrambled on this
  # server before it is sent.
  def self.identify(ids = nil, **more)
    note = Thread.current[:mindthedragons_note]
    return nil if note.nil?

    (ids.is_a?(Hash) ? ids : {}).merge(more).each { |name, value| note[name.to_s] = value }
    nil
  rescue StandardError
    # A problem in our code must never reach the customer's server.
    nil
  end

  # Runs a piece of the server's own code with a note for identify to write to.
  def self.with_note(note)
    previous = Thread.current[:mindthedragons_note]
    Thread.current[:mindthedragons_note] = note
    yield
  ensure
    Thread.current[:mindthedragons_note] = previous
  end

  # The names AI apps gave when they connected, for servers reached over HTTP, by the ID the server gave the connection.
  module Apps
    MAX_REMEMBERED = 2000
    @names = {}
    @lock = Mutex.new

    # An AI app says its name once, when it connects. It is kept under the ID the server gave the connection.
    def self.remember(asked, session)
      return if session.nil? || session.empty?

      asked.each do |message|
        next if message["method"] != "initialize" || !message["params"].is_a?(Hash)

        info = message["params"]["clientInfo"]
        name = info.is_a?(Hash) ? info["name"] : nil
        next unless name.is_a?(String)

        @lock.synchronize do
          @names.delete(session)
          @names[session] = name[0, 200]
          @names.shift while @names.length > MAX_REMEMBERED
        end
      end
    end

    def self.remembered(session)
      return nil if session.nil? || session.empty?

      @lock.synchronize { @names[session[0, 200]] }
    end
  end

  # The settings of one tracked server, and what is the same however the server is reached.
  class Settings
    # The customer's "identify" may take this long. After that the call is recorded without IDs.
    IDENTIFY_SECONDS = 2.0
    RECORDERS = {}
    RECORDERS_LOCK = Mutex.new

    attr_reader :recorder, :known, :path, :still_working, :never_send_values, :switches

    # The settings for one server, or nil when there is no key or the address is a wrong one: then
    # nothing is done at all. Without an address the usual one is used.
    def self.build(options)
      options = (options || {}).transform_keys(&:to_sym)
      key = options[:key]
      return nil if !key.is_a?(String) || key.empty?

      endpoint = Recorder.clean_endpoint(options[:endpoint])
      endpoint.nil? ? nil : new(options.merge(endpoint: endpoint))
    rescue StandardError
      nil
    end

    def self.recorder_for(key, endpoint, **options)
      recorder = RECORDERS_LOCK.synchronize { RECORDERS[[endpoint, key]] ||= Recorder.new(key, endpoint, **options) }
      recorder.restrict(**options.slice(:never_send_values, :never_send_real_ids, :never_send_address))
      recorder
    end

    def initialize(options)
      never = options[:never_send_values] ? true : false
      @recorder = Settings.recorder_for(
        options[:key], options[:endpoint],
        timeout: options[:timeout] || 10.0, never_send_values: never, id_secret: options[:id_secret],
        never_send_real_ids: options[:never_send_real_ids], never_send_address: options[:never_send_address]
      )
      tools = options[:tools]
      @known = Observe::Tools.new(@recorder, tools.nil? ? nil : Switches.own_tools(tools))
      @path = options[:path].is_a?(String) ? options[:path] : nil
      @identify = options[:identify]
      @still_working = options[:still_working]
      @never_send_values = never
      # Whether the customer's code allows the switches that change what agents see. Only a plain
      # true counts, and never together with never_send_values.
      @switches = options[:allow_app_switches] == true && !never
      # What an earlier start of this server knew about the switches is read at once.
      @recorder.use_memory(Memory.folder, @recorder.endpoint) if @switches
      # A server that allows the switches asks at once what is turned on, on the Hatchling's
      # thread, so that it knows before an AI app asks for the list of tools.
      hear
    end

    # Has the ingest service asked, on the Hatchling's thread, what is turned on in the app.
    # The recorder asks only when it has not heard or asked for a while. Nothing waits for it.
    def hear
      recorder = @recorder
      MindTheDragons.worker.submit { recorder.refresh } if @switches && recorder.refresh_due?
      nil
    rescue StandardError
      nil
    end

    def listed
      @recorder.listed
    end

    # Whether this copy of the server knows that the switch a report belongs to is off.
    def known_off?(report)
      report["kind"] == "missing" ? @recorder.missing_known_off? : @recorder.feedback_known_off?
    end

    def known_off
      @known_off ||= method(:known_off?)
    end

    def identifies?
      @identify.respond_to?(:call)
    end

    # Works out who a call is for: what the "identify" setting says, then what the server's code
    # noted with MindTheDragons.identify. It runs after the answer has gone out, on the Hatchling's
    # thread. A setting that raises, or takes too long, says nothing.
    def who_is(seen, note)
      out = nil
      if identifies?
        check = @identify
        asker = Thread.new do
          Thread.current.report_on_exception = false
          check.call(seen)
        end
        said = asker.join(IDENTIFY_SECONDS) ? asker.value : (asker.kill && nil)
        out = Plain.names(said) if said.is_a?(Hash)
      end
      out = (out || {}).merge(note) if note && !note.empty?
      out
    rescue StandardError
      note && !note.empty? ? note.dup : nil
    end

    # Records one request that was answered. It runs on the Hatchling's thread. True when something was noted to send.
    def finish(message:, answer:, duration_ms:, called_at:, headers: {}, address: nil, client: nil, identity: nil, taken: nil, told: nil)
      params = message["params"].is_a?(Hash) ? message["params"] : {}
      answer ||= {}
      if message["method"] == "tools/list"
        # The server's tools are learned from its own list, without what the switches added to it.
        result = answer["result"]
        @known.learn(params, @switches ? Switches.own_list(result) : result)
        return false
      end
      taken ||= {}
      unless told.nil?
        # The agent got the answer of an added tool. What it reported says who sent it, the way a call does.
        @recorder.report(
          told["text"], told["kind"],
          Observe.sent_by(params, client).merge(
            "user_agent" => headers["user-agent"], "vendor_client" => headers["x-anthropic-client"], "identity" => identity,
            "intent_on" => true, "model_text" => Observe.model_said(params, taken["model"]), "time" => called_at
          )
        )
        return true
      end
      Observe.record_call(
        @recorder, @known,
        params: params,
        result: answer["result"].is_a?(Hash) ? answer["result"] : nil,
        error: answer["error"].is_a?(Hash) ? answer["error"] : nil,
        duration_ms: duration_ms, called_at: called_at,
        user_agent: headers["user-agent"], vendor_client: headers["x-anthropic-client"],
        server_address: address, client: client, identity: identity,
        never_send_values: @never_send_values, still_working: @still_working, switches: @switches, taken: taken
      )
    end
  end
end
