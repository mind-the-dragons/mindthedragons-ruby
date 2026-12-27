# Changes

## 0.1.0

The first version.

- The one line for a server on the web: `MindTheDragons::Middleware`, a Rack middleware for Rails, Sinatra or any other Rack app, with the official MCP package or a server you wrote yourself.
- The one line for a server over standard input and output: `MindTheDragons.track_stdio`.
- The one line for a server made with fast-mcp: `MindTheDragons.track`.
- The plain function, `MindTheDragons.create_recorder`, for every other server.
- `identify`, as a setting and from inside a tool, to say who a call is for. IDs are scrambled on the server before they are sent.
- `allow_app_switches: true` allows the switches in the app that add an input or a tool: likes, reasons for calls, AI model name, what is missing and feedback.
- By default no input value and nothing a tool sent back leaves the server.
