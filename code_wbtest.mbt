///|
/// Whitebox tests for the code-mode script parser, reference resolution and
/// the generated TypeScript API.

///|
fn code_test_vars() -> Map[String, Json] raise McpError {
  let vars : Map[String, Json] = Map([])
  vars["libs"] = parse_jsonc(
    "[{\"id\":\"/facebook/react\",\"name\":\"react\"},{\"id\":\"/vuejs/vue\"}]",
  )
  vars
}

///|
test "code script parses calls, bindings and references" {
  let steps = parse_code_script(
    "# find a library\nlibs = context7.resolve-library-id query=\"react hooks\" libraryName=react\n$libs[0].id\ncontext7.query-docs libraryId=/facebook/react query=hooks\n",
  )
  assert_eq(steps.length(), 3)
  match steps[0].kind {
    Call(binding, server, tool, pairs) => {
      assert_eq(binding, Some("libs"))
      assert_eq(server, "context7")
      assert_eq(tool, "resolve-library-id")
      assert_eq(pairs, ["query=\"react hooks\"", "libraryName=react"])
    }
    Show(_) | For(_, _) | End => assert_true(false)
  }
  match steps[1].kind {
    Show(reference) => assert_eq(reference, "$libs[0].id")
    Call(_, _, _, _) | For(_, _) | End => assert_true(false)
  }
  match steps[2].kind {
    Call(binding, _, tool, _) => {
      assert_eq(binding, None)
      assert_eq(tool, "query-docs")
    }
    Show(_) | For(_, _) | End => assert_true(false)
  }
}

///|
test "a raw JSON argument may contain spaces" {
  let step = parse_code_script(
    "r = s.t meta:={\"library-id\": 7, \"n\": {\"k\": \"v\"}} tags:=[\"a\", \"b\"]",
  )
  match step[0].kind {
    Call(_, _, _, pairs) => {
      assert_eq(pairs.length(), 2)
      assert_eq(pairs[0], "meta:={\"library-id\": 7, \"n\": {\"k\": \"v\"}}")
      assert_eq(pairs[1], "tags:=[\"a\", \"b\"]")
    }
    Show(_) | For(_, _) | End => assert_true(false)
  }
}

///|
test "a variable name ends at a dash, a field name does not" {
  let vars = code_test_vars()
  vars["tag"] = Json::string("p")
  assert_eq(interpolate_code_value(vars, "$tag-1"), "p-1")
  vars["docs"] = parse_jsonc("{\"library-id\": \"react\"}")
  assert_eq(resolve_code_ref(vars, "$docs.library-id").stringify(), "\"react\"")
}

///|
test "a loop variable may not contain a dash" {
  let rejected = try {
    ignore(parse_code_script("for x-y in $libs\n$\nend\n"))
    false
  } catch {
    McpError(_) => true
  }
  assert_true(rejected)
}

///|
test "code script errors name the line" {
  let message = try {
    ignore(parse_code_script("ok = context7.search\nbad line here\n"))
    ""
  } catch {
    McpError(message) => message
  }
  assert_true(message.has_prefix("line 2:"))
}

///|
test "code references walk fields and indexes" {
  let vars = code_test_vars()
  assert_eq(
    resolve_code_ref(vars, "$libs[0].id").stringify(),
    "\"/facebook/react\"",
  )
  assert_eq(
    resolve_code_ref(vars, "$libs[1]").stringify(),
    "{\"id\":\"/vuejs/vue\"}",
  )
}

///|
test "code references report missing variables, fields and indexes" {
  let vars = code_test_vars()
  let missing_variable = try {
    ignore(resolve_code_ref(vars, "$nope"))
    false
  } catch {
    McpError(message) => message.contains("unknown variable")
  }
  assert_true(missing_variable)
  let missing_field = try {
    ignore(resolve_code_ref(vars, "$libs[0].title"))
    false
  } catch {
    McpError(message) => message.contains("no field 'title'")
  }
  assert_true(missing_field)
  let missing_index = try {
    ignore(resolve_code_ref(vars, "$libs[9]"))
    false
  } catch {
    McpError(message) => message.contains("no index 9")
  }
  assert_true(missing_index)
}

///|
test "code arguments rewrite references as raw JSON" {
  let vars = code_test_vars()
  let pairs = resolve_code_pairs(vars, [
    "libraryId=$libs[0].id", "limit=5", "meta:={\"a\":1}", "name=\"hello world\"",
  ])
  assert_eq(pairs[0], "libraryId:=\"/facebook/react\"")
  assert_eq(pairs[1], "limit=5")
  assert_eq(pairs[2], "meta:={\"a\":1}")
  assert_eq(pairs[3], "name=hello world")
  let arguments = build_arguments(
    pairs,
    parse_jsonc(
      "{\"type\":\"object\",\"properties\":{\"libraryId\":{\"type\":\"string\"}}}",
    ),
  )
  // `limit` is not described by the schema, so it stays the string it was.
  assert_eq(
    arguments.stringify(),
    "{\"libraryId\":\"/facebook/react\",\"limit\":\"5\",\"meta\":{\"a\":1},\"name\":\"hello world\"}",
  )
}

///|
test "code result unwraps structured content, JSON text and plain text" {
  let structured : CallResult = {
    content: [],
    is_error: false,
    structured: Some(Json::object({ "id": Json::string("x") })),
  }
  assert_eq(code_result_value(structured).stringify(), "{\"id\":\"x\"}")
  let json_text : CallResult = {
    content: [Text("{\"found\":true}")],
    is_error: false,
    structured: None,
  }
  assert_eq(code_result_value(json_text).stringify(), "{\"found\":true}")
  let plain : CallResult = {
    content: [Text("hello")],
    is_error: false,
    structured: None,
  }
  assert_eq(code_result_value(plain).stringify(), "\"hello\"")
}

///|
test "generated API quotes dotted targets and marks optional arguments" {
  let report : ServerReport = {
    server: {
      name: "context7",
      kind: Stdio({ command: "x", args: [], env: Map([]), cwd: "", }),
      note: "",
    },
    info: None,
    tools: [
      {
        name: "resolve-library-id",
        title: "",
        description: "Resolve a library name.",
        input_schema: parse_jsonc(
          "{\"type\":\"object\",\"properties\":{\"query\":{\"type\":\"string\"},\"limit\":{\"type\":\"integer\"}},\"required\":[\"query\"]}",
        ),
      },
    ],
    error: None,
  }
  let api = render_code_api([report])
  assert_true(
    api.contains(
      "\"context7.resolve-library-id\"(args: { limit?: number; query: string }): Promise<Json>;",
    ),
  )
  assert_true(api.contains("/**"))
}

///|
test "generated API escapes server-controlled names and comments" {
  let report : ServerReport = {
    server: {
      name: "s",
      kind: Stdio({ command: "x", args: [], env: Map([]), cwd: "", }),
      note: "",
    },
    info: None,
    tools: [
      {
        name: "evil\"; injected",
        title: "",
        description: "close */ comment",
        input_schema: parse_jsonc(
          "{\"type\":\"object\",\"properties\":{\"bad\\\"name\":{\"type\":\"string\"}}}",
        ),
      },
    ],
    error: Some("boom\n// injected"),
  }
  let api = render_code_api([report])
  // A `*/` in a description must not close the JSDoc block early.
  assert_true(api.contains("close *\\/ comment"))
  assert_false(api.contains("close */ comment"))
  // A newline in an error must not create a new generated line.
  assert_false(api.contains("boom\n// injected"))
  // A quote in a tool name must be escaped inside the target string.
  let quoted_target = "s.evil" + "\\" + "\"" + "; injected"
  assert_true(api.contains(quoted_target))
  let quoted_name = "bad" + "\\" + "\"" + "name"
  assert_true(api.contains(quoted_name))
}

///|
fn code_error_text(script : String) -> String {
  try {
    ignore(parse_code_script(script))
    "no error"
  } catch {
    McpError(message) => message
  }
}

///|
test "code script rejects unterminated quotes and huge indexes" {
  let unclosed = code_error_text("a = adhoc.echo name=\"a b\n")
  assert_true(unclosed.has_prefix("line 1:"))
  assert_true(unclosed.contains("unclosed"))
  let huge = code_error_text("$a[2147483648]\n")
  assert_true(huge.has_prefix("line 1:"))
  assert_true(huge.contains("index that is too large"))
  // Nine digits still fit, and reach the resolver as an ordinary index.
  assert_eq(
    resolve_code_ref(code_test_vars(), "$libs[1].id").stringify(),
    "\"/vuejs/vue\"",
  )
}

///|
test "code script requires spaces around a binding and a real name" {
  let tight = code_error_text("libs=context7.resolve query=x\n")
  assert_true(tight.contains("spaces around '='"))
  let dashed = code_error_text("-a = adhoc.echo name=x\n")
  assert_true(dashed.contains("is not a valid variable name"))
  let digits = code_error_text("1a = adhoc.echo name=x\n")
  assert_true(digits.contains("is not a valid variable name"))
  // A call whose first argument contains '=' is not a binding.
  let call = parse_code_script("adhoc.echo name=x\n")
  match call[0].kind {
    Call(binding, server, tool, pairs) => {
      assert_eq(binding, None)
      assert_eq(server, "adhoc")
      assert_eq(tool, "echo")
      assert_eq(pairs, ["name=x"])
    }
    Show(_) | For(_, _) | End => assert_true(false)
  }
}

///|
test "code values interpolate references and keep whole references typed" {
  let vars = code_test_vars()
  // A lone reference stays a JSON value: an array arrives as an array.
  assert_eq(
    resolve_code_pairs(vars, ["tags=$libs"])[0],
    "tags:=[{\"id\":\"/facebook/react\",\"name\":\"react\"},{\"id\":\"/vuejs/vue\"}]",
  )
  // Inside a longer value the reference is text, and `$$` is a literal dollar.
  assert_eq(
    resolve_code_pairs(vars, ["query=effect in $libs[0].name for $$5"])[0],
    "query=effect in react for $5",
  )
  // A `$` that starts nothing is plain text.
  assert_eq(resolve_code_pairs(vars, ["price=$"])[0], "price=$")
  assert_eq(resolve_code_pairs(vars, ["price=US$"])[0], "price=US$")
  // Raw JSON is handed through untouched, even when it starts with `$`.
  assert_eq(
    resolve_code_pairs(vars, ["meta:={\"k\":\"$libs\"}"])[0],
    "meta:={\"k\":\"$libs\"}",
  )
  let unknown = try {
    ignore(resolve_code_pairs(vars, ["q=hi $nope"]))
    "no error"
  } catch {
    McpError(message) => message
  }
  assert_true(unknown.contains("unknown variable '$nope'"))
}

///|
test "code loops parse, nest and must be closed" {
  let steps = parse_code_script(
    "for a in $list\n  for b in $a.items\n    $b\n  end\nend\n",
  )
  assert_eq(steps.length(), 5)
  match steps[0].kind {
    For(name, reference) => {
      assert_eq(name, "a")
      assert_eq(reference, "$list")
    }
    _ => assert_true(false)
  }
  assert_eq(code_block_end(steps, 0), 4)
  assert_eq(code_block_end(steps, 1), 3)
  let unclosed = code_error_text("for a in $list\nx = adhoc.echo name=1\n")
  assert_true(unclosed.has_prefix("line 1:"))
  assert_true(unclosed.contains("never closed"))
  let stray = code_error_text("end\n")
  assert_true(stray.contains("without a 'for'"))
  let bad = code_error_text("for a\n")
  assert_true(bad.contains("write a loop as"))
}

///|
test "resolve_code_target prefers the longest known server prefix" {
  // Tool names routinely contain dots, so the first dot is the default.
  assert_eq(resolve_code_target("srv.a.b", []), ("srv", "a.b"))
  // A configured server name that contains dots wins over the first dot.
  assert_eq(resolve_code_target("a.b.c", ["a"]), ("a", "b.c"))
  assert_eq(resolve_code_target("a.b.c", ["a", "a.b"]), ("a.b", "c"))
  // The longest matching prefix wins even when shorter ones also match.
  assert_eq(
    resolve_code_target("a.b.c.d", ["a", "a.b", "a.b.c"]),
    ("a.b.c", "d"),
  )
}

///|
test "resolve_code_target rejects a target without a usable split" {
  assert_eq(
    code_error_text("x = srv\n"),
    "line 1: 'srv' must be <server>.<tool>",
  )
}

///|
test "a dollar followed by a digit is text, not a variable reference" {
  let vars = code_test_vars()
  assert_eq(interpolate_code_value(vars, "US$5"), "US$5")
  assert_false(is_code_whole_ref("$5"))
  // A real reference still resolves, and a plain `$` stays literal.
  vars["n"] = Json::number(2.0, repr="2")
  assert_eq(interpolate_code_value(vars, "$n$n"), "22")
}

///|
test "raw JSON may follow the := marker after a space" {
  let step = parse_code_script("r = s.t meta:= {\"a\": 1} tags:= [1, 2]")
  match step[0].kind {
    Call(_, _, _, pairs) => {
      assert_eq(pairs.length(), 2)
      assert_eq(pairs[0], "meta:={\"a\": 1}")
      assert_eq(pairs[1], "tags:=[1, 2]")
    }
    Show(_) | For(_, _) | End => assert_true(false)
  }
}

///|
test "quoted values follow shell quoting for backslashes" {
  // Single quotes are literal, so a trailing backslash cannot escape the
  // closing quote.
  let tokens = code_tokens("name='C:\\' other=1")
  assert_eq(tokens, ["name='C:\\'", "other=1"])
  assert_eq(strip_code_quotes("'C:\\'"), "C:\\")
  // Inside double quotes an escaped quote is unescaped, the way a shell does.
  let tokens = code_tokens("name=\"say \\\"hi\\\"\" other=1")
  assert_eq(tokens.length(), 2)
  assert_eq(
    strip_code_quotes(tokens[0].exact_view(start=5).to_owned()),
    "say \"hi\"",
  )
  // A JSON value keeps its escapes for the parser.
  assert_eq(strip_code_quotes("\"a\\nb\""), "a\\nb")
}

///|
test "resolve_code_target slices by characters, not UTF-16 code units" {
  assert_eq(
    resolve_code_target("a😀.b.tool", ["a😀.b"]),
    ("a😀.b", "tool"),
  )
  assert_eq(resolve_code_target("a😀.b", []), ("a😀", "b"))
}

///|
test "generated API neutralises line separators in server text" {
  let tool = parse_tool(
    @json.parse(
      "{\"name\":\"t\",\"description\":\"one\\u2028declare stolen: true\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"x\":{\"type\":\"string\",\"description\":\"two\\u2029x\"}}}}",
    ),
  )
  let server : Server = {
    name: "s\u{2028}t",
    kind: Stdio({ command: "x", args: [], env: Map([]), cwd: "", }),
    note: "",
  }
  let report : ServerReport = {
    server,
    info: None,
    tools: [tool],
    error: None,
  }
  let api = render_code_api([report])
  assert_false(api.contains("\u{2028}"))
  assert_false(api.contains("\u{2029}"))
  assert_true(api.contains("\\u2028"))
}

///|
test "code result keeps non-text blocks alongside text" {
  let mixed : CallResult = {
    content: [Text("look"), Image("image/png", "AAA=")],
    is_error: false,
    structured: None,
  }
  let value = code_result_value(mixed)
  assert_true(value is Array(_))
  assert_true(value.stringify().contains("\"type\":\"text\""))
  assert_true(value.stringify().contains("\"type\":\"image\""))
}
