#!/usr/bin/env python3
"""A Context7-like MCP server for the documented code-mode examples.

Context7 returns `resolve-library-id` and `query-docs` results as plain text,
not as JSON text or `structuredContent`. Code mode therefore binds each result
as a string, and the README examples must print `$found` / `$docs` directly
rather than indexing a `.content` array. This fixture reproduces that shape so
the examples can be exercised without contacting the real service.
"""

import json
import sys


def send(message):
    sys.stdout.write(json.dumps(message) + "\n")
    sys.stdout.flush()


TOOLS = [
    {
        "name": "resolve-library-id",
        "description": "Resolve a library name to a Context7-compatible ID.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "query": {"type": "string"},
                "libraryName": {"type": "string"},
            },
            "required": ["query", "libraryName"],
        },
    },
    {
        "name": "query-docs",
        "description": "Fetch documentation for a Context7-compatible ID.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "libraryId": {"type": "string"},
                "query": {"type": "string"},
            },
            "required": ["libraryId", "query"],
        },
    },
]


def main():
    for raw in sys.stdin:
        raw = raw.strip()
        if not raw:
            continue
        try:
            message = json.loads(raw)
        except json.JSONDecodeError:
            continue
        method = message.get("method")
        request_id = message.get("id")
        if method == "initialize":
            send({
                "jsonrpc": "2.0",
                "id": request_id,
                "result": {
                    "protocolVersion": "2024-11-05",
                    "capabilities": {"tools": {}},
                    "serverInfo": {"name": "context7-fixture", "version": "1.0.0"},
                },
            })
        elif method == "notifications/initialized":
            continue
        elif method == "tools/list":
            send({
                "jsonrpc": "2.0",
                "id": request_id,
                "result": {"tools": TOOLS},
            })
        elif method == "tools/call":
            params = message.get("params", {})
            name = params.get("name")
            arguments = params.get("arguments", {})
            if name == "resolve-library-id":
                text = (
                    "Available Libraries:\n\n"
                    "- Library ID: /facebook/react\n"
                    "  Name: react\n"
                    "  Description: A JavaScript library for building user interfaces"
                )
            elif name == "query-docs":
                text = (
                    "Documentation for "
                    + str(arguments.get("libraryId"))
                    + " about "
                    + str(arguments.get("query"))
                    + ":\n\nuseEffect cleanup functions return a function."
                )
            else:
                send({
                    "jsonrpc": "2.0",
                    "id": request_id,
                    "error": {"code": -32602, "message": "unknown tool"},
                })
                continue
            send({
                "jsonrpc": "2.0",
                "id": request_id,
                "result": {"content": [{"type": "text", "text": text}]},
            })
        elif request_id is not None:
            send({
                "jsonrpc": "2.0",
                "id": request_id,
                "error": {"code": -32601, "message": "method not found"},
            })


if __name__ == "__main__":
    main()
