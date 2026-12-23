///|
/// Blackbox tests for the schema-driven formatting.

///|
test "schema_type reads a simple type" {
  assert_eq(@mcpbox.schema_type(@json.parse("{\"type\":\"string\"}")), "string")
  assert_eq(
    @mcpbox.schema_type(@json.parse("{\"type\":[\"string\",\"null\"]}")),
    "string | null",
  )
  assert_eq(@mcpbox.schema_type(Json::object(Map([]))), "any")
}

///|
test "schema_type falls back to enum" {
  assert_eq(
    @mcpbox.schema_type(@json.parse("{\"enum\":[\"a\",\"b\"]}")),
    "enum",
  )
}

///|
test "render_params marks optional parameters and sorts them" {
  let tool = @mcpbox.parse_tool(
    @json.parse(
      "{\"name\":\"t\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"b\":{\"type\":\"integer\"},\"a\":{\"type\":\"string\"}},\"required\":[\"a\"]}}",
    ),
  )
  assert_eq(@mcpbox.render_tool_signature(tool), "t(a: string, b?: integer)")
}

///|
test "render_params is empty for a tool with no properties" {
  let tool = @mcpbox.parse_tool(
    @json.parse("{\"name\":\"t\",\"inputSchema\":{\"type\":\"object\"}}"),
  )
  assert_eq(@mcpbox.render_tool_signature(tool), "t()")
}

///|
test "first_line keeps only the first line" {
  assert_eq(@mcpbox.first_line("one\ntwo"), "one")
  assert_eq(@mcpbox.first_line("  spaced  "), "spaced")
}

///|
test "tool_to_json round-trips the important fields" {
  let tool = @mcpbox.parse_tool(
    @json.parse(
      "{\"name\":\"t\",\"title\":\"T\",\"description\":\"d\",\"inputSchema\":{\"type\":\"object\"}}",
    ),
  )
  let json = @mcpbox.tool_to_json(tool)
  let decoded = @json.parse(json.stringify())
  match decoded {
    Object(obj) => {
      assert_eq(obj.get("name"), Some(Json::string("t")))
      assert_eq(obj.get("title"), Some(Json::string("T")))
      assert_eq(obj.get("description"), Some(Json::string("d")))
    }
    _ => abort("expected an object")
  }
}

///|
/// `count=5` must become the JSON number `5`, not the string `"5"`.
test "coerce_value turns a small integer into a JSON number" {
  let schema = @json.parse("{\"type\":\"integer\"}")
  assert_eq(@mcpbox.coerce_value("5", Some(schema)).stringify(), "5")
  assert_eq(@mcpbox.coerce_value(" -5 ", Some(schema)).stringify(), "-5")
  assert_eq(@mcpbox.coerce_value("+7", Some(schema)).stringify(), "7")
}

///|
/// MCP schemas call 64-bit ids and millisecond timestamps `integer`, so an
/// `Int32`-only parse would silently demote them to JSON strings.
test "coerce_value keeps integers beyond Int32 as JSON numbers" {
  let schema = @json.parse("{\"type\":\"integer\"}")
  assert_eq(
    @mcpbox.coerce_value("2147483648", Some(schema)).stringify(),
    "2147483648",
  )
  assert_eq(
    @mcpbox.coerce_value("1712345678901", Some(schema)).stringify(),
    "1712345678901",
  )
  assert_eq(
    @mcpbox.coerce_value("9007199254740992", Some(schema)).stringify(),
    "9007199254740992",
  )
}

///|
/// JSON forbids a leading `+` and leading zeros, so an accepted integer must
/// be re-spelled canonically before it goes on the wire. `count=007` used to
/// emit `{"count":007}`, which a strict server silently discarded.
test "coerce_value canonicalizes integer spellings JSON rejects" {
  let schema = @json.parse("{\"type\":\"integer\"}")
  let cases : Array[(String, String)] = [
    ("007", "7"),
    ("-007", "-7"),
    ("+007", "7"),
    ("-0", "0"),
  ]
  for pair in cases {
    let encoded = @mcpbox.coerce_value(pair.0, Some(schema)).stringify()
    assert_eq(encoded, pair.1)
    ignore(@json.parse(encoded))
  }
}

///|
/// Anything that is not a plain integer stays a string rather than being
/// rounded or rejected, so a caller sees their own input echoed back.
test "coerce_value leaves non-integers for an integer schema as strings" {
  let schema = @json.parse("{\"type\":\"integer\"}")
  for raw in ["1.5", "1e9", "abc", "", "9007199254740993", "Infinity"] {
    assert_eq(
      @mcpbox.coerce_value(raw, Some(schema)).stringify(),
      "\"" + raw + "\"",
    )
  }
}

///|
test "coerce_value keeps Infinity and NaN out of JSON numbers" {
  let schema = @json.parse("{\"type\":\"number\"}")
  assert_eq(@mcpbox.coerce_value("1.5", Some(schema)).stringify(), "1.5")
  assert_eq(
    @mcpbox.coerce_value("Infinity", Some(schema)).stringify(),
    "\"Infinity\"",
  )
  assert_eq(@mcpbox.coerce_value("NaN", Some(schema)).stringify(), "\"NaN\"")
}

///|
test "coerce_value splits arrays and coerces their items" {
  let schema = @json.parse(
    "{\"type\":\"array\",\"items\":{\"type\":\"integer\"}}",
  )
  assert_eq(@mcpbox.coerce_value("1, 2,3", Some(schema)).stringify(), "[1,2,3]")
}

///|
/// The left-most separator owns the value, so an `=` inside a colon-style URL
/// must not split the key.
test "build_arguments keeps equals signs inside a colon value" {
  let schema = @json.parse("{\"type\":\"object\",\"properties\":{}}")
  assert_eq(
    @mcpbox.build_arguments(["url:http://h/a?b=1&c=2"], schema).stringify(),
    "{\"url\":\"http://h/a?b=1&c=2\"}",
  )
}

///|
test "build_arguments keeps equals signs inside a plain value" {
  let schema = @json.parse("{\"type\":\"object\",\"properties\":{}}")
  assert_eq(
    @mcpbox.build_arguments(["name=a=b"], schema).stringify(),
    "{\"name\":\"a=b\"}",
  )
}

///|
test "build_arguments still treats := as the JSON form" {
  let schema = @json.parse("{\"type\":\"object\",\"properties\":{}}")
  assert_eq(
    @mcpbox.build_arguments(["meta:={\"a\":1}"], schema).stringify(),
    "{\"meta\":{\"a\":1}}",
  )
  // Without a schema the bare colon form stays a literal string; the JSON form
  // above parses it regardless.
  assert_eq(
    @mcpbox.build_arguments(["meta:{\"a\":1}"], schema).stringify(),
    "{\"meta\":\"{\\\"a\\\":1}\"}",
  )
}

///|
test "build_arguments rejects a token with no separator" {
  let schema = @json.parse("{\"type\":\"object\",\"properties\":{}}")
  let failed = try {
    ignore(@mcpbox.build_arguments(["novalue"], schema))
    false
  } catch {
    _ => true
  }
  assert_true(failed)
}

///|
test "sanitize_for_terminal keeps text and drops escape sequences" {
  // ESC is removed, so an ANSI sequence becomes inert literal text; tabs and
  // newlines survive because real output needs them.
  assert_eq(
    @mcpbox.sanitize_for_terminal("a\u{1B}[31mred\u{1B}[0m\tb\nc"),
    "a[31mred[0m\tb\nc",
  )
}

///|
test "transport_target hides credential-looking stdio arguments" {
  let server : @mcpbox.Server = {
    name: "s",
    kind: @mcpbox.ServerKind::Stdio({
      command: "run",
      args: ["--token", "abc", "--api-key=xyz", "--port", "1"],
      env: Map([]),
      cwd: "",
    }),
    note: "",
  }
  assert_eq(
    @mcpbox.transport_target(server),
    "run --token <redacted> --api-key=<redacted> --port 1",
  )
}

///|
test "transport_target redacts URL credentials, query values and fragments" {
  let server : @mcpbox.Server = {
    name: "s",
    kind: @mcpbox.ServerKind::Http({
      url: "https://user:pass@example.com/mcp?token=abc&mode=full#secret",
      headers: Map([]),
    }),
    note: "",
  }
  assert_eq(
    @mcpbox.transport_target(server),
    "https://example.com/mcp?token=<redacted>&mode=<redacted>#<redacted>",
  )
  let plain : @mcpbox.Server = {
    name: "s",
    kind: @mcpbox.ServerKind::Sse({
      url: "http://127.0.0.1:8080/sse",
      headers: Map([]),
    }),
    note: "",
  }
  assert_eq(@mcpbox.transport_target(plain), "http://127.0.0.1:8080/sse")
}

///|
test "list example fills required parameters from the schema" {
  let tool = @mcpbox.parse_tool(
    @json.parse(
      "{\"name\":\"get_36kr_trending\",\"inputSchema\":{\"type\":\"object\",\"required\":[\"type\"],\"properties\":{\"type\":{\"type\":\"string\",\"enum\":[\"hot\",\"new\"]},\"kind\":{\"type\":\"string\"}}}}",
    ),
  )
  assert_eq(
    @mcpbox.render_tool_example("hot", tool),
    "mcpbox call hot.get_36kr_trending type=hot",
  )
}

///|
test "list example omits optional parameters" {
  let tool = @mcpbox.parse_tool(
    @json.parse(
      "{\"name\":\"ping\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"verbose\":{\"type\":\"boolean\"}}}}",
    ),
  )
  assert_eq(@mcpbox.render_tool_example("s", tool), "mcpbox call s.ping")
}

///|
test "list example quotes values the shell would expand" {
  let tool = @mcpbox.parse_tool(
    @json.parse(
      "{\"name\":\"query\",\"inputSchema\":{\"type\":\"object\",\"required\":[\"filter\",\"limit\"],\"properties\":{\"filter\":{\"type\":\"object\"},\"limit\":{\"type\":\"integer\"}}}}",
    ),
  )
  assert_eq(
    @mcpbox.render_tool_example("s", tool),
    "mcpbox call s.query 'filter:={\"key\":\"value\"}' limit:=1",
  )
}

///|
test "list example derives string samples from the parameter name" {
  let tool = @mcpbox.parse_tool(
    @json.parse(
      "{\"name\":\"fetch\",\"inputSchema\":{\"type\":\"object\",\"required\":[\"url\",\"doc_id\"],\"properties\":{\"url\":{\"type\":\"string\"},\"doc_id\":{\"type\":\"string\"}}}}",
    ),
  )
  assert_eq(
    @mcpbox.render_tool_example("s", tool),
    "mcpbox call s.fetch url=https://example.com doc_id=example-id",
  )
}
