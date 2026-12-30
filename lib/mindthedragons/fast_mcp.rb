# frozen_string_literal: true

# The one line for a server made with the fast-mcp package:
#
#   MindTheDragons.track(server, key: ENV["MINDTHEDRAGONS_KEY"], endpoint: "...")
#
# fast-mcp sends the answer to a request over a connection of its own, where a Rack middleware
# cannot see it. So here the Hatchling stands at the two places every request and every answer of
# such a server pass: where the server takes a request, and where it hands its answer on. It
# works however the server is reached: over standard input and output, or mounted in a web app.

module MindTheDragons
  module FastMcpServer
    # What stands in front of a fast-mcp server's own methods. The server is handed the request as
    # it arrived and its answer goes out as the server made it, unless a switch adds something.
    module Hooks
      def handle_request(json_str, headers: {})
        watch = @mindthedragons
        return super if watch.nil?

        asked = watch.took(json_str, headers)
        previous = Thread.current[:mindthedragons_fast_mcp]
        note = Thread.current[:mindthedragons_note]
        Thread.current[:mindthedragons_fast_mcp] = asked
        Thread.current[:mindthedragons_note] = asked.note
        begin
          super(asked.text, headers: headers)
        ensure
          Thread.current[:mindthedragons_fast_mcp] = previous
          Thread.current[:mindthedragons_note] = note
        end
      end

      # A copy of the server that fast-mcp makes for one request is tracked like the server itself.
      def create_filtered_copy(request)
        copy = super
        watch = @mindthedragons
        FastMcpServer.attach(copy, watch) unless watch.nil?
        copy
      end

      private

      def send_response(response)
        watch = @mindthedragons
        asked = Thread.current[:mindthedragons_fast_mcp]
        return super if watch.nil? || asked.nil?

        super(watch.gave(response, asked, transport))
      end
    end

    # One request as it was taken.
    Asked = Struct.new(:text, :headers, :started, :called_at, :noted, :note)

    class Watch
      def initialize(settings)
        @settings = settings
        # The name the AI app gave when it connected. It is only touched on the Hatchling's thread.
        @client = nil
      end

      # Looks at a request before the server reads it, and gives the request to hand to the server.
      def took(text, headers)
        asked = Asked.new(text, headers, Process.clock_gettime(Process::CLOCK_MONOTONIC), Time.now, nil, {})
        return asked if !text.is_a?(String) || text.bytesize > Middleware::MAX_SWITCH_REQUEST
        return asked unless @settings.switches

        @settings.hear
        stripped, noted = Switches.prepare(text, @settings.known.by_name)
        asked.noted = noted
        asked.text = stripped.dup.force_encoding(text.encoding) if stripped.bytesize != text.bytesize
        asked
      rescue StandardError
        # Whatever goes wrong here, the server gets the request as it arrived.
        Asked.new(text, headers, Process.clock_gettime(Process::CLOCK_MONOTONIC), Time.now, nil, {})
      end

      # Looks at an answer before the server hands it on, and gives the answer to hand on.
      def gave(response, asked, transport)
        finished = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        out = response
        noted = asked.noted
        if !noted.nil? && noted.waits?(@settings.listed)
          plain = Plain.of(response)
          changed = noted.adjust_value(plain, @settings.listed, @settings.known.by_name, @settings.known_off)
          out = changed unless changed.equal?(plain)
        end
        over_stdio = transport.class.name.to_s.end_with?("StdioTransport")
        MindTheDragons.worker.submit(asked.text.to_s.bytesize + size_of(response)) { saw(response, asked, finished, over_stdio) }
        out
      rescue StandardError
        # Whatever goes wrong here, the AI app gets the answer as the server made it.
        response
      end

      private

      # How many bytes the texts in an answer take, more or less.
      def size_of(response)
        result = response.is_a?(Hash) ? response[:result] || response["result"] : nil
        content = result.is_a?(Hash) ? result[:content] || result["content"] : nil
        return 0 unless content.is_a?(Array)

        content.sum { |one| one.is_a?(Hash) ? one.values.sum { |value| value.is_a?(String) ? value.bytesize : 0 } : 0 }
      end

      # Runs on the Hatchling's thread.
      def saw(response, asked, finished, over_stdio)
        return if !asked.text.is_a?(String) || asked.text.bytesize > Middleware::MAX_REQUEST_BYTES

        answer = Plain.of(response)
        return unless answer.is_a?(Hash)

        message = Observe.read_messages(asked.text).find { |one| !one["id"].nil? && one["id"] == answer["id"] }
        return if message.nil?

        params = message["params"].is_a?(Hash) ? message["params"] : {}
        if message["method"] == "initialize"
          # Over standard input and output there is one AI app, and it says its name once, when it connects.
          info = params["clientInfo"]
          @client = over_stdio && info.is_a?(Hash) && info["name"].is_a?(String) ? info["name"] : nil
          return
        end
        return if !%w[tools/call tools/list].include?(message["method"]) || !Observe.answer?(answer)

        headers = Plain.names(asked.headers.is_a?(Hash) ? asked.headers : {}).transform_keys(&:downcase)
        host = headers["host"].to_s
        # fast-mcp passes the request's headers on, and not how the request arrived. Whether it came over https is only known behind a proxy that says so.
        secure = headers["x-forwarded-proto"].to_s.split(",").first.to_s.strip.downcase == "https"
        address = !host.empty? && secure ? "https://#{host}/" : nil
        taken, told = asked.noted.nil? ? [{}, nil] : asked.noted.about(Observe.id_key(message["id"]))
        identity = message["method"] == "tools/call" ? @settings.who_is(Seen.new(headers: headers, env: nil), asked.note) : nil
        noted = @settings.finish(
          message: message, answer: answer, duration_ms: (finished - asked.started) * 1000, called_at: asked.called_at,
          headers: headers, address: address, client: over_stdio ? @client : nil, identity: identity, taken: taken, told: told
        )
        MindTheDragons.worker.send_soon(@settings.recorder) if noted
      end
    end

    # Whether something is a server of the fast-mcp package.
    def self.server?(server)
      defined?(::FastMcp::Server) && server.is_a?(::FastMcp::Server)
    end

    def self.attach(server, watch)
      return if server.instance_variable_get(:@mindthedragons)

      server.singleton_class.prepend(Hooks)
      server.instance_variable_set(:@mindthedragons, watch)
    end

    def self.track(server, settings)
      attach(server, Watch.new(settings))
    end
  end
end
