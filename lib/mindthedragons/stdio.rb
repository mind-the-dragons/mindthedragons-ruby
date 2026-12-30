# frozen_string_literal: true

# The one line for a server that is not reached over HTTP: one that talks over standard input
# and output, or over any other pair of a reader and a writer.
#
#   MindTheDragons.track_stdio(key: ENV["MINDTHEDRAGONS_KEY"], endpoint: "...")
#
# MCP writes one message on each line there. The reader and the writer that track_stdio puts in
# the place of standard input and output pass every line on as it is, and keep a copy of what
# went by. With the switches allowed, a line that holds something of ours is written out again
# without it.

module MindTheDragons
  module Stdio
    # A line longer than this is passed on and not looked at.
    MAX_LINE = 1024 * 1024

    # What is the same for the reader and the writer of one server.
    class Session
      Asked = Struct.new(:method, :params, :started, :called_at, :noted, :note)

      def initialize(settings)
        @settings = settings
        @lock = Mutex.new
        # The name the AI app gave when it connected, and the requests that wait for their answer,
        # by id. Both are only touched on the Hatchling's thread.
        @client = nil
        @waiting = {}
        # What the switches noted about requests whose answer has to be looked at before it goes out.
        @held = []
      end

      # Looks at one line the server is about to read, and gives the line to hand to the server.
      def took(line)
        return line if !line.is_a?(String) || line.bytesize > MAX_LINE

        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        called_at = Time.now
        bytes = line.b
        text = bytes.sub(/[\r\n]+\z/n, "")
        out = line
        noted = nil
        if @settings.switches
          @settings.hear
          stripped, noted = Switches.prepare(text, @settings.known.by_name)
          if stripped.bytesize != text.bytesize
            out = (stripped.b + bytes.byteslice(text.bytesize, bytes.bytesize - text.bytesize)).force_encoding(line.encoding)
            text = stripped.b
          end
          @lock.synchronize { @held << noted } if noted&.waits?(@settings.listed)
        end
        # The server's own code runs on this thread next, and may say who the call is for.
        note = {}
        Thread.current[:mindthedragons_note] = note
        MindTheDragons.worker.submit(text.bytesize) { saw_request(text, noted, started, called_at, note) }
        out
      rescue StandardError
        # Whatever goes wrong here, the server gets the line as it arrived.
        line
      end

      # Looks at one line the server wrote, and gives the line to send.
      def gave(line)
        finished = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        bytes = line.b
        text = bytes.sub(/[\r\n]+\z/n, "")
        return line if text.empty? || bytes.bytesize > MAX_LINE

        out = line
        # The line as the server wrote it is what is looked at afterwards.
        kept = text
        held = @lock.synchronize { @held.dup }
        unless held.empty?
          still = []
          held.each do |noted|
            changed_text, changed = noted.adjust(text, @settings.listed, @settings.known.by_name, @settings.known_off)
            if changed
              out = (changed_text.b + bytes.byteslice(kept.bytesize, bytes.bytesize - kept.bytesize)).force_encoding(line.encoding)
              text = changed_text.b
            end
            still << noted unless noted.done?
          end
          # Requests that arrived in the meantime are kept.
          @lock.synchronize { @held = still + @held.drop(held.length) }
        end
        MindTheDragons.worker.submit(kept.bytesize) { saw_answer(kept, finished) }
        out
      rescue StandardError
        # Whatever goes wrong here, the AI app gets the line as the server wrote it.
        line
      end

      private

      # Runs on the Hatchling's thread.
      def saw_request(text, noted, started, called_at, note)
        Observe.read_messages(text).each do |message|
          params = message["params"].is_a?(Hash) ? message["params"] : {}
          method = message["method"]
          if method == "initialize"
            # The AI app says its name once, when it connects.
            info = params["clientInfo"]
            @client = info["name"] if info.is_a?(Hash) && info["name"].is_a?(String)
            next
          end
          key = Observe.id_key(message["id"])
          next if key.empty? || !%w[tools/call tools/list].include?(method)

          # Past that many calls without an answer, the calls that wait are forgotten.
          @waiting = {} if @waiting.length >= 1000
          @waiting[key] = Asked.new(method, params, started, called_at, noted, note)
        end
      end

      # Runs on the Hatchling's thread.
      def saw_answer(text, finished)
        recorded = false
        Observe.read_messages(text).each do |answer|
          key = Observe.id_key(answer["id"])
          request = @waiting[key]
          next if key.empty? || request.nil? || !Observe.answer?(answer)

          @waiting.delete(key)
          taken, told = request.noted.nil? ? [{}, nil] : request.noted.about(key)
          identity = request.method == "tools/call" ? @settings.who_is(Seen.new(headers: {}, env: nil), request.note) : nil
          noted = @settings.finish(
            message: { "method" => request.method, "params" => request.params }, answer: answer,
            duration_ms: (finished - request.started) * 1000, called_at: request.called_at,
            client: @client, identity: identity, taken: taken, told: told
          )
          recorded = true if noted
        end
        MindTheDragons.worker.send_soon(@settings.recorder) if recorded
      end
    end

    # Everything the wrapped reader or writer has stays reachable.
    class Passing
      def initialize(io)
        @io = io
      end

      def respond_to_missing?(name, include_private = false)
        @io.respond_to?(name, include_private)
      end

      def method_missing(name, *arguments, **options, &block)
        return super unless @io.respond_to?(name)

        @io.public_send(name, *arguments, **options, &block)
      end
    end

    # The reader a server gets its messages from. It behaves like the reader it wraps.
    class Reader < Passing
      def initialize(io, session)
        super(io)
        @session = session
      end

      def gets(*arguments, **options)
        line = @io.gets(*arguments, **options)
        line.nil? ? nil : @session.took(line)
      end

      def readline(*arguments, **options)
        @session.took(@io.readline(*arguments, **options))
      end

      def each_line(*arguments, **options)
        return enum_for(:each_line, *arguments, **options) unless block_given?

        @io.each_line(*arguments, **options) { |line| yield @session.took(line) }
        self
      end
      alias each each_line

      def readlines(*arguments, **options)
        @io.readlines(*arguments, **options).map { |line| @session.took(line) }
      end
    end

    # The writer a server answers on. It behaves like the writer it wraps.
    class Writer < Passing
      def initialize(io, session)
        super(io)
        @session = session
        @lock = Mutex.new
        @partial = +"".b
        @encoding = nil
      end

      def write(*pieces)
        written = 0
        @lock.synchronize do
          # What was kept before has no line ending in it.
          searched = @partial.bytesize
          pieces.each do |piece|
            piece = piece.to_s
            written += piece.bytesize
            @encoding = piece.encoding
            @partial << piece.b
          end
          while (ending = @partial.index("\n".b, searched))
            line = @partial.byteslice(0, ending + 1)
            @partial = @partial.byteslice(ending + 1, @partial.bytesize - ending - 1)
            searched = 0
            @io.write(@session.gave(line.force_encoding(@encoding)))
          end
          # A line this long is not looked at. What has arrived of it goes out, and so does the rest.
          pass_partial if @partial.bytesize > MAX_LINE
        end
        written
      end

      def <<(piece)
        write(piece)
        self
      end

      def print(*pieces)
        write(*pieces.map(&:to_s)) unless pieces.empty?
        nil
      end

      def putc(sign)
        write(sign.is_a?(Integer) ? (sign & 0xff).chr : sign.to_s[0].to_s)
        sign
      end

      def puts(*pieces)
        return write("\n") && nil if pieces.empty?

        pieces.flatten.each do |piece|
          text = piece.to_s
          write(text.end_with?("\n") ? text : text + "\n")
        end
        nil
      end

      def printf(pattern, *arguments)
        write(Kernel.format(pattern, *arguments))
        nil
      end

      def syswrite(piece)
        write(piece)
      end

      def write_nonblock(piece, *_, **_options)
        write(piece)
      end

      def close(*arguments)
        @lock.synchronize { pass_partial }
        @io.close(*arguments)
      end

      private

      def pass_partial
        return if @partial.empty?

        @io.write(@partial.force_encoding(@encoding || Encoding::BINARY))
        @partial = +"".b
      end
    end
  end

  # Tracks a server that talks over standard input and output. Call it before your MCP package
  # starts reading. It puts a reader and a writer of its own in the place of $stdin and $stdout,
  # which behave exactly like them, and hands the pair back.
  #
  # For any other pair of a reader and a writer, pass them as input: and output:. Then nothing is
  # put in the place of $stdin and $stdout: give the pair that is handed back to your MCP package.
  #
  # With no key or no endpoint it changes nothing and hands back what it was given.
  def self.track_stdio(input: nil, output: nil, **options)
    reader = input || $stdin
    writer = output || $stdout
    settings = Settings.build(options)
    return [reader, writer] if settings.nil?
    return [reader, writer] if reader.is_a?(Stdio::Reader) || writer.is_a?(Stdio::Writer)

    session = Stdio::Session.new(settings)
    pair = [Stdio::Reader.new(reader, session), Stdio::Writer.new(writer, session)]
    $stdin = pair[0] if input.nil?
    $stdout = pair[1] if output.nil?
    pair
  rescue StandardError
    # A problem in our code must never reach the customer's server.
    [input || $stdin, output || $stdout]
  end
end
