# mcpbox 📦 — carry MCP tools into scripts, CLIs and agents

[![CI](https://github.com/tomasky/mcpbox/actions/workflows/ci.yml/badge.svg)](https://github.com/tomasky/mcpbox/actions/workflows/ci.yml)
[![npm](https://img.shields.io/npm/v/@tomasko/mcpbox?style=flat-square)](https://www.npmjs.com/package/@tomasko/mcpbox)
[![License](https://img.shields.io/github/license/tomasky/mcpbox?style=flat-square)](LICENSE)

mcpbox is a self-contained [Model Context Protocol](https://modelcontextprotocol.io)
client and command line, written in [MoonBit](https://www.moonbitlang.com). It
is for developers and coding agents that want the MCP tools they already have
configured — from Cursor, Claude Code/Desktop, Windsurf, VS Code or an mcpbox
file — available in a terminal, a script or a generated agent.

It is deliberately small: one-shot by default, with an optional keep-alive
daemon for repeated commands. No Node runtime is needed by mcpbox itself.

## Install

Try it without installing anything:

```sh
npx @tomasko/mcpbox --version
```

Install it for repeated use:

```sh
npm install -g @tomasko/mcpbox
# or
curl -LsSf https://raw.githubusercontent.com/tomasky/mcpbox/master/install.sh | bash
# or, with the MoonBit toolchain: builds from source into ~/.moon/bin
moon install kupas/mcpbox/cmd/mcpbox
```

## Quick start

List the servers mcpbox found. This only reads configuration and starts nothing:

```sh
mcpbox list
```

Start them and show the tools each one advertises:

```sh
mcpbox list --all
```

Call a tool. The first argument is `<server>.<tool>`; the rest are arguments:

```sh
mcpbox call context7.resolve-library-id query="React hooks docs" libraryName=react
```

Point it at a server you have not configured yet:

```sh
mcpbox list --http-url https://mcp.context7.com/mcp
mcpbox list --sse-url http://localhost:3000/sse
mcpbox call adhoc.echo --stdio "python3 echo_server.py" name=hi count=5
```

## What makes it pleasant

- **Schema-aware arguments.** `count=5` becomes the JSON number `5`, `flag=true`
  a boolean and `tags=a,b` an array, using the tool's `inputSchema`. You only
  reach for JSON when you want to: `meta:={"any":"json"}`.
- **Fast discovery.** `mcpbox list` prints configured server names without
  starting any of them. `mcpbox list --all` starts them in parallel and shows
  their tools.
- **Documented discovery.** `mcpbox list <server>` and `mcpbox list --all` show
  tool descriptions and parameter docs, including choices and defaults, plus a
  runnable `Examples:` command per tool built from the schema. Use `--no-docs`
  for bare signatures.
- **Optional keep-alive.** `-b` keeps initialized sessions in a background
  process, avoiding repeated stdio server startup.
- **Code mode.** Compose several tool calls in one short line script, or in
  JavaScript with `--js`, and print only the value you need, instead of
  round-tripping every intermediate result through whoever is driving the CLI.
- **Stable JSON.** `--json` produces output meant to be parsed, while the
  default is meant to be read.
- **Real exit codes.** A failed call exits non-zero, so a script or an agent can
  tell the difference.
- **Three transports.** stdio child processes, Streamable HTTP (session ids,
  gzip decoding, same-origin redirects that keep POST and DELETE semantics),
  and the legacy HTTP+SSE transport, which reconnects a dropped event stream
  and resumes with `Last-Event-ID`.

## Commands

| Command | Purpose |
| --- | --- |
| `mcpbox list [server ...]` | List configured server names; `--all` or `--json` starts them and shows tools |
| `mcpbox call <server>.<tool> [key=value ...]` | Call a tool |
| `mcpbox code [file\|-]` | Run a code-mode script that composes tool calls |
| `mcpbox code --types` | Print the tools as a TypeScript interface |
| `mcpbox code --js [file\|-]` | Run a JavaScript program against the tools |
| `mcpbox config [filter ...]` | Show config files and the resolved server set |
| `mcpbox stop <server>` | Close kept-alive sessions with this name |
| `mcpbox stop all` | Close all kept-alive sessions and exit the daemon |
| `mcpbox version` | Print the version |
| `mcpbox help` | Show help |

Useful flags: `--all`, `-b` / `--background`, `--no-docs`, `--quiet` / `-q`,
`--json`, `--brief`, `--raw`, `-e` / `--code`, `--types`, `--js`,
`--timeout <seconds>`,
`--http-url <url>`, `--sse-url <url>`, `--stdio "<command>"`. A `--` stops option parsing so
option-like words after it remain tool arguments. `config` filters match name
substrings, with `*` matching any sequence and `?` one character; repeat the
filter to match any of several names.

## Code mode

Listing a server's tools is enough for a few calls, but chaining them through
an agent is wasteful: every intermediate result comes back as context. Code
mode turns the tools into a small script, keeps intermediate values inside
mcpbox, and prints only what matters.

```sh
mcpbox code -e '
found = context7.resolve-library-id query="react hooks" libraryName=react
$found
docs = context7.query-docs libraryId=/facebook/react query="useEffect cleanup"
$docs
'
```

Context7 returns these results as plain text, so each binding is a string and
`$found` / `$docs` print it directly. Use `$name.field` and `[index]` (and
`for`) when a tool returns structured content or a JSON text block; for plain
text there is nothing to index.

A script has one statement per line:

- `name = server.tool key=value ...` calls the tool and binds the unwrapped
  result.
- `server.tool key=value ...` calls without binding.
- `$name`, `$name.field` or `$name[0].field` prints a value where it appears.
- `for name in $list` … `end` repeats the lines between them for each item of
  an array, binding `name` per iteration and restoring it afterwards; loops
  nest.
- `# ...` is a comment.

Arguments work exactly as with `call`, including schema coercion (`count=5` is
an `integer`, `tags=a,b` an array) and raw JSON (`meta:={"a":1}`). Quote a
value to keep its spaces (`query="react hooks"`); a quote left open, an index
beyond a value, or a binding written without spaces around `=` is reported with
its line number instead of being sent.

A value of `$name.path` is replaced by that earlier result, so one call can feed
the next. When the reference is the whole value it keeps its type (an array
stays an array); inside a longer value it is interpolated as text, so
`query="effect in $lib.name"` reads naturally and `count=$n.count` still passes
a number. `$$` writes a literal `$`.

A variable name is letters, digits and `_`, and a binding or loop variable must
start with a letter or `_`. A field after the dot may also contain `-`, because
server keys do: `$result.library-id` reads one field, so `$result.b-c` is the
field `b-c`, not `$result.b` followed by `-c`. Raw JSON may contain spaces, so
`meta:={"a": 1}` is one argument.

A variable holds the unwrapped result: `structuredContent` when the server
sent it, otherwise a single JSON text block, otherwise the text, otherwise the
non-text blocks (images, resources) as a JSON array. The last call's value is
printed — including when the script ends with `end` — and a `$name` line prints
once per loop iteration; `--json` prints `{"result", "prints", "bindings"}`
instead, where `prints` collects those lines. The script comes from a file,
from stdin for `-`, or from `-e`.

`mcpbox code --types [server ...]` prints the same tools as a compact
TypeScript interface, with their docs — the API a code-mode agent loads
instead of every JSON schema:

```sh
mcpbox code --types context7
```

Each server is started once per script and reused for every line that targets
it. A failing call stops the script with a non-zero exit and is never
retried. Scripts run one-shot by default: `code` opens its own sessions.
Add `-b` to reuse the keep-alive service instead, so a long run or repeated
scripts do not pay the MCP startup cost again.

### JavaScript

When a line script is too small a language, `--js` runs a real JavaScript
program against the same tools:

```sh
mcpbox code --js docs.js
```

```js
var found = await call("context7.resolve-library-id", {
  query: "react hooks",
  libraryName: "react",
});
console.log(found);
var docs = await call("context7.query-docs", {
  libraryId: "/facebook/react",
  query: "useEffect cleanup",
});
console.log(docs);
```

`call("server.tool", args)` resolves to the unwrapped result, just like a
binding in the line script, and rejects when the call fails, so `try`/`catch`
sees it. `console.log` prints a line as it happens and `return value` prints
the value at the end; `--json` prints `{"result", "prints"}` instead. No
runtime is needed: QuickJS is compiled into the binary, which grows by about a
megabyte. Every configured server is started up front, because a program
chooses its servers at run time; a server that fails to start only makes its
own calls fail. `Ctrl-C` stops a script that never returns, printing
`interrupted` and exiting 130; a tool call that is already in flight finishes
or times out first.

`await` every call whose result or failure you care about: a call you drop
still runs, but its rejection has nowhere to land and nothing is reported.
One script may make 10000 calls, and the engine is limited to 256 MB.

## Documentation and startup

`mcpbox list` is configuration-only and instant: it prints server names without
starting anything. Naming a server (`mcpbox list ct7`), passing `--all`, or
asking for `--json` starts the selected servers. Human-readable tool listings
then include JSDoc-style descriptions and `@param` comments, plus server
instructions when supplied. JSON output always includes each server's `tools`
array, so an agent never mistakes "not queried" for "no tools"; `--brief` stays
compact.

While servers start, a terminal gets a one-line spinner with elapsed seconds on
stderr. Pipes and CI logs get plain `mcpbox: connecting...` lines instead;
`--quiet` hides progress, and `--json` suppresses it automatically so
machine-readable output stays clean.

## Keep servers warm

```sh
mcpbox list ct7 -b                  # start once; keep the MCP session alive
mcpbox call ct7.query-docs libraryId=/facebook/react query="hooks"
mcpbox list ct7                    # reuse the running service automatically
mcpbox stop ct7                    # stop every warm session named ct7
mcpbox stop all                    # stop every session and the service itself
```

Without `-b` and without an existing service, commands remain one-shot. The
service is per-user; sessions are isolated by working directory, config override,
and server name. Changed transport settings or environment replace the warm
session. Each command sends its resolved config and environment rather than
relying on the service's original working directory.

The daemon serializes requests to avoid concurrent readers on an MCP stream.
A request that loses its response is **not retried**, since a tool may already
have performed side effects. After a transport error, the affected session is
dropped; the next command can open a new one.

A client-side timeout ends mcpbox's wait, not the call: the daemon may still be
running the tool, and its side effects may still happen. The same is true for
`Ctrl-C`. Do not retry a timed-out call unless the tool is known to be safe to
repeat.

IPC uses loopback TCP authenticated by a random secret in a private (0700)
directory: `$XDG_RUNTIME_DIR/mcpbox`, or `~/.cache/mcpbox/run` when unset.
Server stderr is appended to `daemon.log` there; the next start rotates it to
`daemon.log.1` once it exceeds 1 MiB. Treat
this log as potentially
sensitive. The daemon runs until `stop all`; `stop <server>` leaves it available.

A warm session that sits unused is retired after four hours, so an idle daemon
does not hold child processes (and their memory) forever. Set
`MCPBOX_IDLE_TIMEOUT` to a number of seconds to change that, or to `0` to keep
sessions until `stop all`. An in-flight call is never interrupted.
Shutdown closes stdin, then sends TERM/KILL if a stdio child ignores EOF.
Background mode currently requires POSIX (Linux/macOS).

An agent skill is available at [`skills/mcpbox/SKILL.md`](skills/mcpbox/SKILL.md).
The standalone lifecycle regression script accepts an already-built binary:
`bash tests/daemon.sh /absolute/path/to/mcpbox`. It does not build anything.

## Configuration

mcpbox reads the same `mcpServers` blocks the other MCP clients use, so an
existing configuration works as-is. Files are JSONC: `//` and `/* */` comments
and trailing commas are accepted.

A minimal `mcpbox.json`:

```json
{
  "mcpServers": {
    "context7": {
      "url": "https://mcp.context7.com/mcp"
    },
    "filesystem": {
      "command": "npx",
      "args": ["-y", "@modelcontextprotocol/server-filesystem", "/tmp"],
      "env": { "TOKEN": "${FS_TOKEN}" }
    }
  }
}
```

A legacy HTTP+SSE server uses `"type": "sse"` and its `/sse` URL; mcpbox opens
the event stream and POSTs messages to the endpoint it announces. If the stream
drops while a response is pending, mcpbox reopens it (bounded), refreshes the
endpoint, and sends `Last-Event-ID`, without re-sending the request. If the
server forgets the session and answers a `POST` with 404, the request was not
accepted: mcpbox reopens the stream, runs the `initialize` handshake on the new
session, and sends the request once more. Streamable HTTP servers use `"url"`
(with or without `"type": "http"`). After `initialize`, every Streamable HTTP
request carries the negotiated `MCP-Protocol-Version`; the same 404 rule
applies there, and a server request carried by the response stream (such as
`ping`) is answered with a new POST. A response stream is read only until the
matching response arrives, so a server that keeps it open cannot stall a call.

Files are read in precedence order, with the first definition of a name winning.
`MCPBOX_CONFIG` is trimmed and a leading `~` is expanded, so a quoted
`"~/mcp.json"` behaves like the layers below.

1. `$MCPBOX_CONFIG`
2. `./mcpbox.json`, `./.mcpbox.json`, `./config/mcpbox.json`, `./.mcpbox/config.json`
3. `./.mcp.json`, `./.cursor/mcp.json`, `./.vscode/mcp.json`
4. `~/.mcpbox.json`
5. `~/.config/mcpbox/config.json`
6. `~/.cursor/mcp.json`, `~/.claude.json`,
   `~/.codeium/windsurf/mcp_config.json`,
   `~/.config/Claude/claude_desktop_config.json`,
   `~/Library/Application Support/Claude/claude_desktop_config.json`

Project-local files (layer 2 and 3) are ignored unless `MCPBOX_TRUST_PROJECT=1`
is set: a cloned repository can carry one, and a stdio entry there runs a
command. `$MCPBOX_CONFIG` is always read. A discovered file that fails to parse
is skipped with a warning; a broken `$MCPBOX_CONFIG` is an error.

String values support `${VAR}`, `${VAR:-fallback}`, and the `${env:VAR}` form
used by Claude Code configs. `${input:...}` and other editor-specific
placeholders are kept literally. `:-` applies when the variable is unset or
empty. An unset variable with no fallback expands to the empty string. An
explicit stdio `cwd` is resolved against the config file that declares it, so
relative paths do not depend on where `mcpbox` was launched.

## Build from source

```sh
moon build --target native --release
_build/native/release/build/cmd/mcpbox/mcpbox.exe --help
```

The release binaries are linked statically against musl on Linux, so they run
on any distribution regardless of its glibc version.

## Development

```sh
moon check --target native --deny-warn
moon test --target native
moon info && moon fmt
```

The stdio and HTTP transports are exercised end to end against the fixture
server in `tests/fixtures/echo_server.py`:

```sh
moon build --target native
_build/native/debug/build/cmd/mcpbox/mcpbox.exe list \
  --stdio "python3 tests/fixtures/echo_server.py"
```

## License

Apache-2.0
