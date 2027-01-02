# Mind the Dragons Hatchling for Ruby

[Mind the Dragons](https://mindthedragons.com) shows the owner of an MCP server how AI apps use its tools: which tools are called, how often a call is rejected or fails, which input was not valid, and which AI apps the calls come from.

The Hatchling is the part that runs on your server. It is one line in your code and has no dependencies.

- **It never slows or breaks a tool call.** It looks at each call after the answer has been handed back, on a thread of its own.
- **It sends no input values and nothing a tool sent back**, unless you turn that on yourself.
- **With no key it does nothing.**

## Install

```sh
bundle add mindthedragons
```

Without Bundler: `gem install mindthedragons`.

Your server's key comes from Mind the Dragons when you add your server. That is all the Hatchling needs: it knows the address to send to. Keep the key in a secret named `MINDTHEDRAGONS_KEY`. Never write it into your code.

## The one line

There is one line for each way a Ruby MCP server is reached. The settings are the same for all of them. Your server's own code does not change.

**A server on the web.** The Hatchling is a Rack middleware, so it works with Rails, Sinatra, Hanami or a plain Rack app, and with whatever serves MCP inside it: the official MCP package (`mcp`), or a server you wrote yourself.

In a Rails app, in `config/application.rb`:

```ruby
config.middleware.use MindTheDragons::Middleware, key: ENV["MINDTHEDRAGONS_KEY"]
```

In a `config.ru`, before `run`:

```ruby
require "mcp"
require "mindthedragons"

server = MCP::Server.new(name: "my-server", tools: [ListSightings])
transport = MCP::Server::Transports::StreamableHTTPTransport.new(server)

use MindTheDragons::Middleware, key: ENV["MINDTHEDRAGONS_KEY"]
run transport
```

**A server over standard input and output**, with the official MCP package or any other. Add the line before the server starts reading:

```ruby
require "mcp"
require "mindthedragons"

server = MCP::Server.new(name: "my-server", tools: [ListSightings])

MindTheDragons.track_stdio(key: ENV["MINDTHEDRAGONS_KEY"])

transport = MCP::Server::Transports::StdioTransport.new(server)
transport.open
```

It puts a reader and a writer of its own in the place of `$stdin` and `$stdout`. They pass every line on as it is.

**A server made with fast-mcp.** Give the server to `track`, after it is made. It works however the server is reached: over standard input and output, or mounted in a web app.

```ruby
require "fast_mcp"
require "mindthedragons"

server = FastMcp::Server.new(name: "my-server", version: "1.0.0")
server.register_tool(ListSightings)

MindTheDragons.track(server, key: ENV["MINDTHEDRAGONS_KEY"])

server.start
```

Use one form for a server, never two: otherwise every call is recorded twice.

**Anything else:** see [The plain function](#the-plain-function).

## What it works out by itself

From each request and answer:

1. Which tool was called, how long it took and how it ended.
2. The tool definitions, from your server's own answer to `tools/list`. You can also pass them in with the `tools` setting.
3. For a rejected call, which input was not valid and why. Only the name of the input is sent, never its value or the server's message.
4. Whether a call started a long job and answered "still working". See [Long jobs](#long-jobs).
5. Which AI app made the call, when the app says so.

## How it adds no waiting

1. While a call is under way, it only notes the time and keeps hold of what went by.
2. Everything else happens afterwards, on a thread of the Hatchling's own: reading the request and the answer, working out the facts, and sending them.
3. Sending is tried twice, with 10 seconds for each try, and then given up. A batch that cannot be sent is dropped. Nothing in the Hatchling ever raises into your server.
4. On a platform that stops all work once an answer is out, call `MindTheDragons.flush` before your code returns. It waits until everything is sent, for at most five seconds.

## What it sends

1. **Tool call:** the time, the tool's name, a fingerprint of the tool's definition, how long the call took and how it ended. For a rejected call, the names of the inputs that were not valid with a reason for each. The reason comes from a fixed list: missing, wrong type, not an allowed value, wrong format, out of range, other.
2. **Sizes, not contents:** the size in bytes of what the agent sent and of what the tool sent back, whether the answer was empty, and how many items it held when that can be told.
3. **Which AI app:** the app's name when it says one, and two request headers, `User-Agent` and `X-Anthropic-Client`. No other header is ever sent.
4. **The chat a call belongs to**, when the AI app sends an ID for it. The ID is scrambled on your server first.
5. **Tool definition:** the tool's name, the fingerprint, and the names of its inputs and which are required. No descriptions.
6. **Your server's public name**, such as `https://mcp.acme.com/`, so that the server is known in the app. Never the path. It is only known when the request reached your server over https. `never_send_address: true` rules it out.
7. **Who a call is for**, only when your code says it, scrambled. See below.

The name of an input is sent only when your tool's own definition contains that name.

## Who a call is for

Optional, and recommended. With it you can see the numbers for one user, one account, or an ID of your own naming, such as a project. MCP has no user ID and every server keeps it somewhere else, so your code says where yours is. There are two ways.

From inside a tool, at the moment your code knows it:

```ruby
MindTheDragons.identify(user: user.id, account: user.account_id)
```

Or with one setting, for a server on the web:

```ruby
who = lambda do |seen|
  user = seen.env["myapp.user"]
  { user: user.id, account: user.account_id } if user
end

use MindTheDragons::Middleware, key: ENV["MINDTHEDRAGONS_KEY"], identify: who
```

1. `MindTheDragons.identify` only notes the IDs in memory. It adds no waiting and never raises. It wins where both ways name the same ID.
2. The `identify` setting runs after the answer has been handed back, on the Hatchling's thread. If it raises, or takes longer than two seconds, the call is recorded without IDs.
3. It is given one object. `seen.headers` holds the headers of the HTTP request, with names in small letters. `seen.env` is the Rack environment of the request, where sign-in middleware keeps the signed-in user. For a server over standard input and output both are empty.
4. `user` and `account` are the two names every screen knows. Up to three more names are your own, for example `project`. Use your own ID for a user, not an email address. Never give a key, a token or a session ID as an ID.
5. **Every ID is scrambled on your server before it is sent** (HMAC-SHA-256, cut to 32 hex characters). The secret is your server's key, or `id_secret` if you set one. Mind the Dragons cannot turn a scrambled ID back.
6. Real IDs are off by default. You can turn them on in the app for one name, such as "user". Only a plain ID is then sent as it is, never an email address. `never_send_real_ids: true` rules it out, whatever is turned on in the app.
7. To tell new users from existing ones, add when the user's account was created: `{ user: user.id, user_created: user.created_at }`. The date never leaves your server. Only "new: yes or no" does.

## Long jobs

Some tools start a job that takes minutes and answer "still working". That answer is not a success and not a failure.

1. A server that uses MCP's own tasks needs no setting.
2. A server with its own "still working" answer adds one setting:

```ruby
still_working = ->(answer, _tool) { answer.dig("structuredContent", "status") == "running" }

use MindTheDragons::Middleware, key: ENV["MINDTHEDRAGONS_KEY"], still_working: still_working
```

It is given the tool's answer as MCP writes it, with names as text, and the tool's name. It runs after the answer has been handed back. Only the yes or no is used. Nothing from the answer is sent.

## Switches in the app

Some things are turned on in the Mind the Dragons app, with no change to your code. Each is off until you turn it on.

**Values agents send.** On the page of a tool you choose, input by input: don't collect values (the default), collect values of rejected calls, or collect values of every call. A value goes through a filter for secrets on your server before it leaves: an input whose name says it is private is never sent, a value that looks like a key, a token or a sign-in is not sent, email addresses and long numbers inside a text are replaced by a marker, and the text is cut to 200 characters. A filter cannot recognise every secret. `never_send_values: true` rules all of this out.

**Error messages.** The message a failed call answered with, after the same filter. `never_send_values: true` rules it out too.

**Real IDs.** See [Who a call is for](#who-a-call-is-for).

**What agents see.** "Likes", "Reasons for calls", "What is missing", "Feedback" and "AI model name" add an optional input or a tool to your server, so your code has to allow them first, once:

```ruby
use MindTheDragons::Middleware, key: ENV["MINDTHEDRAGONS_KEY"], allow_app_switches: true
```

The same word works with `track_stdio` and with `track`. Without it nothing in the Hatchling ever touches a request or an answer. With it:

1. While a switch is on in the app, your server's list of tools goes out with what the switch adds. While "Likes", "Reasons for calls", "What is missing" or "Feedback" is on, your server's introduction (`instructions`) also has a short text that asks agents for it, after your own opening lines. Your own text is not changed. It is a copy: your own tools are not changed.
2. What a switch adds to a call is taken out before your tool's code sees it.
3. A call to an added tool goes to your server first, so your own sign-in still decides who gets an answer. Your server has no such tool and says so, and only then does the agent get the added tool's answer. An answer in which your server refuses the request for another reason goes out as it is.
4. It never waits on the network. Everything it adds has a name that starts with `mindthedragons_`. A tool that has an input of the same name itself is left alone.
5. So that a server that has just started knows which switches are on, the Hatchling keeps that in a small file in the cache folder of the computer it runs on (`mindthedragons/switches-….json`). The file holds six yes-or-no values and a time, and nothing else.

A request with nothing of ours in it reaches your server byte for byte, and its numbers stay as they were written.

## The plain function

For a server the one line does not cover, your code tells a recorder about each tool call:

```ruby
recorder = MindTheDragons.create_recorder(key: ENV["MINDTHEDRAGONS_KEY"], tools: tools)

# after a tool call has answered:
recorder.record(tool: "list_sightings", outcome: "invalid_arguments", invalid_inputs: [{ name: "start_date", reason: "wrong_format" }], duration_ms: 12)
```

`record` only adds to a list in memory and never raises. Sending happens in the background. `tools` is your server's list of tools as it gives it to AI apps. Who the call is for goes in `identity`: `recorder.record(tool: ..., outcome: ..., identity: { user: ..., account: ... })`.

## Settings

| Setting | What it does |
|---|---|
| `key` | The key for this server. With no key the Hatchling does nothing. |
| `endpoint` | Optional. The address records are sent to. Without it that is `https://ingest.mindthedragons.com`. Records always go out over `https://`, also when the address is given without it or with `http://`. Only a stand-in on the same computer (`localhost`) is reached over `http://`. An address that cannot be used is mentioned once in the server's log, and nothing is sent. |
| `tools` | Your server's tool definitions, as it lists them. Optional: without it they are read from the server's own answers to `tools/list`. |
| `path` | For a server on the web: only requests to this path are looked at. Default: paths that end in `/mcp`, and requests that carry MCP headers or ask for an event stream. |
| `identify` | Says who a call is for. |
| `id_secret` | A secret of your own that IDs are scrambled with. Without it the server's key is used, and scrambled IDs start over when the key is replaced. |
| `still_working` | For a server with long jobs that has its own way of answering "still working". |
| `allow_app_switches` | `true` allows the switches in the app that add an input or a tool. |
| `never_send_values` | `true` makes sure no value an agent sends and no error message ever leaves your server. It also rules out the switches that add an input or a tool. |
| `never_send_real_ids` | `true` makes sure no ID ever leaves your server unscrambled. |
| `never_send_address` | `true` makes sure nothing about where your server is reached is sent. |
| `timeout` | How long one try at sending may take, in seconds. Default 10. |
| `input`, `output` | For `track_stdio` only: another pair of a reader and a writer. Then `$stdin` and `$stdout` stay as they are, and the pair that is handed back goes to your MCP package. |

## What it runs on

Ruby 3.1 or later. Its own tests run on Ruby 3.1, 3.2, 3.3 and 4.1. It is tested on real servers with `mcp` 1.15.0 on Ruby 3.3 and 4.1, with `fast-mcp` 1.6.0 on Ruby 3.3, and in a Rails 8.1 app.

## Known limits

1. A call to a tool name your server does not have is not recorded.
2. A failed call is recorded only once your server's tools are known, from its answer to `tools/list` or from the `tools` setting.
3. A rule of a tool's definition that is a pattern is checked only when the pattern cannot take long to run. A call that breaks another pattern is counted as failed, not as rejected.
4. On the web, a request of more than 1 MB is handed on as it arrived and is not looked at. With the switches allowed, an answer is only changed when it is sent as plain JSON or as an event stream, not packed.
5. The AI app's name is not seen when the app speaks MCP 2025-11-25 or older and your server keeps no connection between requests (stateless), because the call then arrives without the name. The `User-Agent` header is still recorded.
6. With fast-mcp mounted in a web app, the AI app's name is not seen, and your server's public name is only known behind a proxy that sends `X-Forwarded-Proto: https`. fast-mcp writes its own stack trace into the text of a call that raised. With the Hatchling that trace holds one more line.
7. `track_stdio` looks at the lines your MCP package reads with `gets`, `readline` or `each_line`. A server that reads another way works as before and is not recorded.
8. `MindTheDragons.identify` works where a tool runs on the thread that handles its request, as it does with the official MCP package and with fast-mcp.
9. It does not promise that every record arrives. What waits in memory when the program ends is sent for at most two seconds.

## Working on the Hatchling

```sh
bundle install
bundle exec rake test
```

The tests need no MCP package.

Security reports: security@mindthedragons.com.

## Licence

Apache-2.0. See `LICENSE`.
