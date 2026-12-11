---
name: mcpbox
description: Discover and call configured MCP tools from the terminal using mcpbox. Use for listing tool documentation, schema-aware tool calls, keeping MCP servers warm with -b, and stopping background sessions.
---

# mcpbox

Use the installed `mcpbox` binary. Do not build or install dependencies unless
asked. Config discovery imports existing MCP settings from mcpbox, Cursor,
Claude, Windsurf and VS Code; `MCPBOX_CONFIG` selects an explicit JSONC config.
Project-local config files are ignored unless `MCPBOX_TRUST_PROJECT=1` is set,
because a cloned repository can carry a config that runs commands.

## Discover before calling

```sh
mcpbox config
mcpbox list
mcpbox list ct7
mcpbox list --all
```

`list` without arguments only prints configured server names and starts
nothing. Use `list <server>` to start one server and show its tools, or
`list --all` to start every configured server. `--json` also connects, so its
`tools` array is never empty just because the listing was not asked to start
anything. These listing forms show signatures, tool descriptions and `@param`
docs. Read them before choosing a tool or its arguments. Do not guess library
identifiers or required fields. Use `--no-docs` for signatures only,
`--brief` for one line per server, or `--json` for structured tool schemas.

## Call tools

```sh
mcpbox call ct7.resolve-library-id libraryName=react query="React hooks docs"
# Set LIBRARY_ID to the identifier returned above, not a guessed identifier:
mcpbox call ct7.query-docs libraryId="$LIBRARY_ID" query="useEffect cleanup"
```

Targets are `<server>.<tool>`. Arguments are `key=value`, coerced using the tool
schema: integers, numbers, booleans, arrays and objects. Shell-quote values with
spaces. For an exact JSON value, quote the whole `key:=<json>` argument:

```sh
mcpbox call server.tool 'options:={"limit":5}' 'tags:=["a","b"]'
```

Use `--raw` for text content only or `--json` for a structured MCP result. Use
`--timeout 60` for slow requests. A tool-reported error exits nonzero. Never
blindly retry a side-effecting call after a timeout or a disconnected daemon:
it may already have executed.

## Compose calls with code mode

When a task needs several related calls, run a script instead of one command
per step: intermediate results stay in mcpbox instead of coming back into
context. Load the typed API first with

```sh
mcpbox code --types ct7
```

and then run one statement per line:

```sh
mcpbox code -e '
found = ct7.resolve-library-id libraryName=react query="React hooks docs"
$found
docs = ct7.query-docs libraryId=/facebook/react query="useEffect cleanup"
$docs
'
```

Context7 returns these results as plain text, so `$found` and `$docs` print the
text directly. `$name.field`, `[index]` and `for` apply when a tool returns
structured content or a JSON text block.

`name = server.tool key=value ...` binds the unwrapped result;
`$name.path` (including `[0]` indexes) feeds it into a later argument or
prints it. `for name in $list` … `end` repeats the lines between them once per
array item. Arguments are coerced exactly as with `call`, and quoting works as
in a shell; a `$ref` that is only part of a value interpolates as text
(`query="effect in $lib.name"`), and `$$` writes a literal `$`. Names use
letters, digits and `_`; a field after the dot may contain `-`
(`$r.library-id`), so `$r.b-c` is one field. `key:=<json>` may contain spaces
(`meta:={"a": 1}`). The last
call's value is printed unless a `$name` line prints explicitly; a script that
ends with `end` still prints the last call's value. `--json` returns
`{"result", "prints", "bindings"}`. A failing
call stops the script and exits nonzero: never re-run a script that may
already have performed side effects.

For anything the line syntax cannot express — branching, objects, string
handling — pass `--js` and write JavaScript against the same tools:

```sh
mcpbox code --js -e '
var found = await call("ct7.resolve-library-id", { libraryName: "react", query: "hooks" });
console.log(found);
var docs = await call("ct7.query-docs", { libraryId: "/facebook/react", query: "useEffect" });
console.log(docs);
'
```

`call("server.tool", args)` resolves to the unwrapped result and rejects on
failure, so `try`/`catch` works. `console.log` prints as it runs, `return v`
prints the final value, and `--json` gives `{"result", "prints"}`. QuickJS is
built into the binary, so no runtime is required; every configured server is
started up front. `await` every call you depend on: a call you drop still runs,
but a failure from it is not reported. One script may make 10000 calls.

## Keep servers warm

```sh
mcpbox list ct7 -b
mcpbox call ct7.query-docs libraryId="$LIBRARY_ID" query="hooks"
mcpbox stop ct7
```

`-b` / `--background` starts the optional per-user service and retains initialized
MCP sessions. Later `list`/`call` commands reuse it without repeating `-b`.
Without a running service and without `-b`, commands are one-shot. A timeout
ends the wait, not the call: the service may still be running the tool, so do
not retry a side-effecting call just because the client gave up.

`stop ct7` closes warm sessions named ct7 across project scopes but leaves the
service running. `stop all` closes every session and exits the service: use it
only when asked or when you own all those sessions, since other commands may
share the service. Sessions use the requesting command's config, cwd and
environment; changed settings cause a new session. Requests are serialized.

Startup messages go to stderr. Use `--quiet` / `-q` to hide them; `--json`
suppresses progress automatically. POSIX background state and `daemon.log` live
in `$XDG_RUNTIME_DIR/mcpbox` or `~/.cache/mcpbox/run`; the next start rotates
the log to `daemon.log.1` once it exceeds 1 MiB. Logs may contain sensitive
server output; do not print or share them without reviewing/redacting secrets.

## Ad-hoc servers

```sh
mcpbox list --http-url https://example.com/mcp
mcpbox list --sse-url http://localhost:3000/sse
mcpbox list --stdio "python3 /absolute/path/server.py"
mcpbox call adhoc.echo --stdio "python3 /absolute/path/server.py" name=hello
```

Only execute server commands the user trusts. A `--` stops flag parsing so later
words remain literal tool arguments. Consult `mcpbox help` for the full CLI.
