# frozen_string_literal: true

# The Mind the Dragons Hatchling for Ruby: the one line for a server on the web.
#
#   use MindTheDragons::Middleware, key: ENV["MINDTHEDRAGONS_KEY"], endpoint: "..."
#
# It is a Rack middleware, so it works with every Ruby web server and framework: Rails, Sinatra,
# Hanami, or a plain Rack app. It listens to what the server is asked and what it answers. The
# server's own code does not change.
#
# Rules this file must keep:
#   - It adds no waiting to the server's answer. While a call is under way it only notes the time
#     and keeps hold of what went by. Everything else happens afterwards, on a thread of the
#     Hatchling's own: reading the request and the answer, working out the facts, and sending them.
#   - It never changes the request, the answer, or an error the server raises. The one exception
#     is what the switches in the Mind the Dragons app add, which the customer's own code has to
#     allow first with allow_app_switches: true (see switches.rb). Without it, a request reaches
#     the server byte for byte and an answer goes out byte for byte.
#   - It reads inputs and outputs only in memory, on the customer's server, to work out facts:
#     which tool, whether the call was rejected, and which input was not valid. Only those facts
#     are sent. By default no value is sent. What a tool sends back is never sent.
#   - A problem in this file must never reach the customer's server. Every step is guarded.

require "stringio"

module MindTheDragons
  class Middleware
    # A request larger than this is not recorded. An answer is read up to this size.
    MAX_REQUEST_BYTES = 256 * 1024
    MAX_ANSWER_BYTES = 2 * 1024 * 1024
    # A request up to this size is read before the server runs. A larger one is passed on as it arrived.
    MAX_SWITCH_REQUEST = 1024 * 1024

    def initialize(app, options = nil, **more)
      @app = app
      @settings = Settings.build((options.is_a?(Hash) ? options : {}).merge(more))
    end

    def call(env)
      exchange = start(env)
      return @app.call(env) if exchange.nil?

      status, headers, body = MindTheDragons.with_note(exchange.note) { @app.call(env) }
      exchange.answered(status, headers, body)
    end

    private

    # The request as it will be looked at, or nil for a request that is not looked at.
    def start(env)
      return nil if @settings.nil? || !watched?(env)

      exchange = Exchange.new(@settings, env)
      exchange.read_request ? exchange : nil
    rescue StandardError
      nil
    end

    def watched?(env)
      return false if env["REQUEST_METHOD"] != "POST" || !env["CONTENT_TYPE"].to_s.downcase.include?("application/json")

      path = env["SCRIPT_NAME"].to_s + env["PATH_INFO"].to_s
      return path == @settings.path unless @settings.path.nil?

      path.sub(%r{/+\z}, "").end_with?("/mcp") || env.key?("HTTP_MCP_METHOD") || env.key?("HTTP_MCP_PROTOCOL_VERSION") ||
        env.key?("HTTP_MCP_SESSION_ID") || env["HTTP_ACCEPT"].to_s.downcase.include?("text/event-stream")
    end

    # What is left of a request that was too large to look at: the part that was read, then the rest.
    class Replay
      def initialize(read, rest)
        @read = StringIO.new(read)
        @rest = rest
      end

      def read(length = nil, buffer = nil)
        out = @read.read(length)
        if length.nil?
          out = (out || +"") + (@rest.read || "")
        elsif out.nil? || out.bytesize < length
          more = @rest.read(length - (out ? out.bytesize : 0))
          out = out.nil? ? more : out + (more || "")
          out = nil if out && out.empty? && length.positive?
        end
        return out if buffer.nil?

        buffer.replace(out || "")
        out.nil? ? nil : buffer
      end

      def gets(*arguments)
        line = @read.gets(*arguments)
        return @rest.gets(*arguments) if line.nil?
        return line if line.end_with?("\n")

        line + (@rest.gets(*arguments) || "")
      end

      def each
        while (line = gets)
          yield line
        end
      end

      def close
        @rest.close if @rest.respond_to?(:close)
      end
    end

    # One HTTP request and its answer, as they went by.
    class Exchange
      attr_reader :note

      def initialize(settings, env)
        @settings = settings
        @env = env
        @started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        @called_at = Time.now
        # What the server's own code says with MindTheDragons.identify while this request is under way.
        @note = {}
        @asked = nil
        @status = 0
        @stream = false
        @packed = false
        @session = ""
        @answer = +"".b
        @answer_size = 0
        @buffer_lock = Mutex.new
        @lock = Mutex.new
        @recorded = false
        # What the switches noted about the request, and the answer while it is held back to be looked at.
        @switched = nil
        @holding = false
        @held = +"".b
        # How much of what is held was already searched for the end of an event.
        @searched = 0
        @finished = false
      end

      # Reads the request before the server does, and puts it back for the server to read. The web
      # server has the whole request by then, so this adds no waiting. With the switches allowed,
      # what a switch added to a call is taken out here. False when the request is not looked at.
      def read_request
        input = @env["rack.input"]
        return false if input.nil?

        declared = @env["CONTENT_LENGTH"].to_s
        return false if declared.match?(/\A[0-9]+\z/) && declared.to_i > MAX_SWITCH_REQUEST

        # Something before this may have read the request already. Where it can be, it is read again from its start.
        begin
          input.rewind if input.respond_to?(:rewind)
        rescue StandardError
          nil
        end
        given = (input.read(MAX_SWITCH_REQUEST + 1) || +"").b
        # With nothing left to read, what the server gets stays in its place.
        return false if given.empty?

        if given.bytesize > MAX_SWITCH_REQUEST
          # Too large to look at: handed on exactly as it arrived, and not recorded.
          @env["rack.input"] = Replay.new(given, input)
          return false
        end
        stripped = given
        if @settings.switches
          begin
            @settings.hear
            stripped, @switched = Switches.prepare(given, @settings.known.by_name)
            @holding = !@switched.nil? && @switched.waits?(@settings.listed)
          rescue StandardError
            stripped = given
            @switched = nil
            @holding = false
          end
        end
        @asked = stripped if stripped.bytesize <= MAX_REQUEST_BYTES
        @env["rack.input"] = StringIO.new(stripped)
        # The request is handed on without what was taken out, and says its new length.
        @env["CONTENT_LENGTH"] = stripped.bytesize.to_s if stripped.bytesize != given.bytesize && @env.key?("CONTENT_LENGTH")
        !@asked.nil? || !@switched.nil?
      end

      # Takes the server's answer and gives the answer to hand to the web server.
      def answered(status, headers, body)
        @status = status.to_i
        type = header(headers, "content-type").downcase
        @stream = type.include?("text/event-stream")
        @session = header(headers, "mcp-session-id")[0, 200]
        # The server packed the answer (gzip, for example). Its bytes are passed on and not looked at.
        packed = header(headers, "content-encoding").strip.downcase
        @packed = !packed.empty? && packed != "identity"
        if @holding
          # An answer is only ever changed when the server sent it as plain JSON or as a stream, not
          # packed, and with a status that says the request itself was taken: 200, or the 400 or 404
          # some servers give a call to a tool they do not have. Anything else goes out as it is.
          @holding = false unless !@packed && (@status == 200 || (!@stream && [400, 404].include?(@status)))
        end
        return whole(status, headers, body, type) if @holding && !@stream && (body.respond_to?(:to_ary) || body.respond_to?(:each))

        @holding = false unless @stream
        passed_on(status, headers, body)
      rescue StandardError
        [status, headers, body]
      end

      # One piece of the answer as the server wrote it. Returns what goes out now.
      def through(piece)
        piece = piece.to_s
        out = piece
        if @holding
          # A stream goes out event by event, each one as soon as it is complete.
          @held << piece.b
          out = +"".b
          on = @settings.listed
          known = @settings.known.by_name
          while @holding
            ending = Switches.event_end(@held, @searched)
            # What was searched is not searched again. The end of an event has four signs at most.
            @searched = ending.negative? ? [@held.bytesize - 3, 0].max : 0
            break if ending.negative?

            event = @held.byteslice(0, ending)
            @held = @held.byteslice(ending, @held.bytesize - ending)
            out << Switches.adjust_event(event, @switched, on, known, @settings.known_off)
            @holding = false if @switched.done?
          end
          if !@holding || @held.bytesize > MAX_ANSWER_BYTES
            out << @held
            @held = +"".b
            @holding = false
          end
        end
        # The answer as the server wrote it is what is looked at afterwards.
        gave(piece)
        out
      rescue StandardError
        @holding = false
        left = @held
        @held = +"".b
        left.empty? ? piece.to_s : left
      end

      # The end of the answer. Returns what was still held back.
      def finish
        left = @held
        @held = +"".b
        @holding = false
        unless @finished
          @finished = true
          done
        end
        left
      rescue StandardError
        +""
      end

      private

      def header(headers, name)
        return "" unless headers.respond_to?(:each)

        headers.each do |key, value|
          return (value.is_a?(Array) ? value.join(", ") : value.to_s) if key.to_s.downcase == name
        end
        ""
      rescue StandardError
        ""
      end

      # The headers with another length, when they say one.
      def with_length(headers, length)
        out = headers.dup
        headers.each_key { |key| out[key] = length.to_s if key.to_s.downcase == "content-length" }
        out
      end

      # An answer that is not a stream, looked at as a whole before it goes out.
      def whole(status, headers, body, type)
        pieces =
          if body.respond_to?(:to_ary)
            body.to_ary
          else
            read = []
            begin
              body.each { |piece| read << piece }
            ensure
              body.close if body.respond_to?(:close)
            end
            read
          end
        text = pieces.join.b
        @holding = false
        gave(text)
        begin
          bare = text.strip
          if type.include?("json") && !bare.empty? && text.bytesize <= MAX_ANSWER_BYTES
            # A server that refused the request lists nothing. Only the refusal of a call to an added tool is looked at.
            answer, changed = @switched.adjust(bare, @status == 200 ? @settings.listed : {}, @settings.known.by_name, @settings.known_off)
            if changed
              # The agent gets the answer of the added tool, so the request counts as taken.
              status = 200 if status.to_i != 200
              headers = with_length(headers, answer.bytesize)
              text = answer
            end
          end
        rescue StandardError
          nil
        end
        finish
        [status, headers, [text]]
      end

      # An answer that is passed on piece by piece, with a copy kept of what went by.
      def passed_on(status, headers, body)
        # A length that is said ahead cannot be kept when a piece changes.
        @holding = false if @holding && !header(headers, "content-length").empty? && !body.respond_to?(:to_ary)
        hijack = headers.respond_to?(:[]) ? headers["rack.hijack"] : nil
        if hijack.respond_to?(:call)
          headers = headers.dup
          headers["rack.hijack"] = CallBody.new(hijack, self)
          return [status, headers, body]
        end
        if body.respond_to?(:to_ary)
          pieces = body.to_ary
          before = pieces.sum { |piece| piece.to_s.bytesize }
          out = pieces.map { |piece| through(piece) }
          left = finish
          out << left unless left.empty?
          after = out.sum(&:bytesize)
          return [status, headers, pieces] if after == before && out.length == pieces.length && out.each_with_index.all? { |piece, at| piece.equal?(pieces[at]) || piece == pieces[at] }

          [status, after == before ? headers : with_length(headers, after), out]
        elsif body.respond_to?(:each)
          [status, headers, EachBody.new(body, self)]
        elsif body.respond_to?(:call)
          [status, headers, CallBody.new(body, self)]
        else
          [status, headers, body]
        end
      end

      # Keeps a copy of a piece of the answer, and has it looked at when it can hold a result.
      def gave(piece)
        return if @recorded || @asked.nil? || @packed || piece.empty?

        now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        @buffer_lock.synchronize do
          if @answer_size <= MAX_ANSWER_BYTES
            @answer_size += piece.bytesize
            @answer << piece.b if @answer_size <= MAX_ANSWER_BYTES
          end
        end
        # A server may keep a streamed answer open after the result has been sent. The call is over
        # when the result arrives, so a piece of the stream that can hold a result is looked at then.
        return unless @stream && (piece.include?('"result"') || piece.include?('"error"'))

        MindTheDragons.worker.submit(size) { look(now, false) }
      rescue StandardError
        nil
      end

      def done
        return if @recorded || @asked.nil? || @status.zero?

        now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        MindTheDragons.worker.submit(size) { look(now, true) }
      end

      # How many bytes are kept of the request and the answer.
      def size
        @asked.bytesize + @answer.bytesize
      end

      def request_headers
        out = {}
        @env.each do |name, value|
          next unless name.is_a?(String) && value.is_a?(String)

          if name.start_with?("HTTP_")
            out[name[5..].downcase.tr("_", "-")] = value
          elsif name == "CONTENT_TYPE"
            out["content-type"] = value
          end
        end
        out
      end

      # Runs on the Hatchling's thread.
      def look(finished, last)
        @lock.synchronize do
          return if @recorded

          asked = Observe.read_messages(@asked)
          headers = request_headers
          Apps.remember(asked, @session)
          sent = asked.select { |message| %w[tools/call tools/list].include?(message["method"]) && !message["id"].nil? }
          # Not a request we record, or the server refused it before any tool ran (for example, no sign-in).
          if sent.empty? || [401, 403].include?(@status)
            @recorded = true
            return
          end
          text = @buffer_lock.synchronize { @answer.dup }
          answers = (@stream ? Observe.read_events(text + (last ? "\n\n" : "")) : Observe.read_messages(text)).select { |message| Observe.answer?(message) }
          answer_to = ->(message) { answers.find { |answer| answer["id"] == message["id"] && answer["id"].class == message["id"].class } }
          return if !last && !sent.all? { |message| answer_to.call(message) }

          @recorded = true
          # The server refused the request itself, with an HTTP status from 400 to 499. Then no
          # tool ran. Only a message that still got an answer with its own id counts.
          calls = (400..499).cover?(@status) ? sent.select { |message| answer_to.call(message) } : sent
          return if calls.empty?

          host = headers["host"].to_s
          address = host.empty? ? nil : "#{@env["rack.url_scheme"] || "http"}://#{host}#{@env["SCRIPT_NAME"]}#{@env["PATH_INFO"]}"
          client = Apps.remembered(headers["mcp-session-id"])
          identity = nil
          identity = @settings.who_is(Seen.new(headers: headers, env: @env), @note) if calls.any? { |message| message["method"] == "tools/call" }
          recorded = false
          calls.each do |message|
            taken, told = @switched.nil? ? [{}, nil] : @switched.about(Observe.id_key(message["id"]))
            noted = @settings.finish(
              message: message, answer: answer_to.call(message), duration_ms: (finished - @started) * 1000, called_at: @called_at,
              headers: headers, address: address, client: client, identity: identity, taken: taken, told: told
            )
            recorded = true if noted
          end
          MindTheDragons.worker.send_soon(@settings.recorder) if recorded
        end
      end
    end

    # An answer the web server reads piece by piece.
    class EachBody
      def initialize(body, exchange)
        @body = body
        @exchange = exchange
      end

      def each
        MindTheDragons.with_note(@exchange.note) do
          @body.each do |piece|
            out = @exchange.through(piece)
            yield out unless out.empty?
          end
        end
        left = @exchange.finish
        yield left unless left.empty?
      end

      def close
        @body.close if @body.respond_to?(:close)
      ensure
        @exchange.finish
      end
    end

    # An answer the server writes itself, to a stream the web server hands it.
    class CallBody
      def initialize(body, exchange)
        @body = body
        @exchange = exchange
      end

      def call(stream)
        tapped = Stream.new(stream, @exchange)
        MindTheDragons.with_note(@exchange.note) { @body.call(tapped) }
      ensure
        tapped&.finish
      end
    end

    # The stream a server writes its answer to. It behaves like the stream it wraps.
    class Stream
      def initialize(stream, exchange)
        @stream = stream
        @exchange = exchange
      end

      def write(*pieces)
        written = 0
        pieces.each do |piece|
          piece = piece.to_s
          written += piece.bytesize
          out = @exchange.through(piece)
          @stream.write(out) unless out.empty?
        end
        written
      end

      def <<(piece)
        write(piece)
        self
      end

      def close(*arguments)
        finish
        @stream.close(*arguments)
      end

      def close_write(*arguments)
        finish
        @stream.close_write(*arguments)
      end

      # Sends what was still held back. It does nothing the second time.
      def finish
        left = @exchange.finish
        @stream.write(left) unless left.empty?
      rescue StandardError
        nil
      end

      def respond_to_missing?(name, include_private = false)
        @stream.respond_to?(name, include_private)
      end

      def method_missing(name, *arguments, **options, &block)
        return super unless @stream.respond_to?(name)

        @stream.public_send(name, *arguments, **options, &block)
      end
    end
  end
end
