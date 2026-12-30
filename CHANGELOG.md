# Changes

## 0.1.1

- `track_stdio`: the reader and the writer take every argument that Ruby's own take, such as `gets(chomp: true)`. Before, that raised an error.
- A request that something before the Hatchling had already read still reaches your server whole.
- When an AI app hangs up on a streamed answer, your server's own stream is told.
- Sending gives up in time, also when the answer of our service arrives very slowly.
- An answer that your server packs itself (gzip, for example) always goes out exactly as your server wrote it. How such a call ended is recorded as unknown.
- A large streamed answer or a long line that your server writes in many small pieces no longer takes extra time.
- What waits to be looked at now also has a limit in size (32 MB), so a rush of large answers cannot fill your server's memory. Calls past that are not recorded.
- A pattern in a tool's definition that could take long to check is no longer run.
- An email address, a phone number or a card number is now also recognised when it is written with full-width letters, Arabic digits, other kinds of dashes or characters nobody sees. Bank account numbers are left out too.
- Two servers in one program that use the same key follow the strictest settings of the two: what one of them never sends (`never_send_values`, `never_send_real_ids`, `never_send_address`) is not sent for the other either.

## 0.1.0

The first version.

- The one line for a server on the web: `MindTheDragons::Middleware`, a Rack middleware for Rails, Sinatra or any other Rack app, with the official MCP package or a server you wrote yourself.
- The one line for a server over standard input and output: `MindTheDragons.track_stdio`.
- The one line for a server made with fast-mcp: `MindTheDragons.track`.
- The plain function, `MindTheDragons.create_recorder`, for every other server.
- `identify`, as a setting and from inside a tool, to say who a call is for. IDs are scrambled on the server before they are sent.
- `allow_app_switches: true` allows the switches in the app that add an input or a tool: likes, reasons for calls, AI model name, what is missing and feedback.
- By default no input value and nothing a tool sent back leaves the server.
