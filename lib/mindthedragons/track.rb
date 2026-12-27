# frozen_string_literal: true

module MindTheDragons
  # Tracks an MCP server. Give it one of these, and it hands the same kind of thing back:
  #
  # 1. A server of the fast-mcp package. The same server is handed back.
  # 2. A web app (Rack), such as a Rails or Sinatra app, or the app an MCP package makes.
  #    A wrapped app is handed back. Use that one from then on. It is the same as
  #    "use MindTheDragons::Middleware, ..." in front of the app.
  #
  # For a server over standard input and output, see track_stdio.
  #
  # Use one form for a server, never two: otherwise every call is recorded twice.
  # With no key or no endpoint it does nothing at all.
  def self.track(server, **options)
    settings = Settings.build(options)
    return server if settings.nil?

    if FastMcpServer.server?(server)
      FastMcpServer.track(server, settings)
      return server
    end
    return Middleware.new(server, **options) if server.respond_to?(:call) && !server.is_a?(Middleware)

    server
  rescue StandardError
    # A problem in our code must never reach the customer's server.
    server
  end

  # The recorder a server's own code uses: what it records is sent in the background.
  class OwnRecorder < Recorder
    def record(call = nil, **facts)
      super
      MindTheDragons.worker.send_soon(self)
      nil
    rescue StandardError
      nil
    end
  end

  # For a server the one line does not cover: a recorder that your own code tells about each tool call.
  #
  #   recorder = MindTheDragons.create_recorder(key: ..., endpoint: ..., tools: tools)
  #   recorder.record(tool: "list_sightings", outcome: "success", duration_ms: 12)
  #
  # record only adds to a list in memory. Sending happens in the background. With no key or no
  # endpoint it does nothing.
  def self.create_recorder(key: nil, endpoint: nil, tools: nil, id_secret: nil, never_send_values: false, never_send_real_ids: false,
                           never_send_address: false, timeout: 10.0)
    OwnRecorder.new(
      key || "", endpoint || "",
      tools: tools, timeout: timeout, never_send_values: never_send_values, id_secret: id_secret,
      never_send_real_ids: never_send_real_ids, never_send_address: never_send_address
    )
  end
end
