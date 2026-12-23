///|
test "adhoc_server rejects an HTTP URL without a scheme" {
  let opts = parse_options(["--http-url", "localhost:8080/mcp"])
  let failed = try {
    ignore(adhoc_server(opts))
    false
  } catch {
    _ => true
  }
  assert_true(failed)
  let good = parse_options(["--http-url", "https://h/mcp"])
  assert_true(adhoc_server(good) is Some(_))
}

///|
test "adhoc_server rejects combining --http-url with --stdio" {
  let opts = parse_options([
    "--http-url", "https://h/mcp", "--stdio", "python3 server.py",
  ])
  let failed = try {
    ignore(adhoc_server(opts))
    false
  } catch {
    _ => true
  }
  assert_true(failed)
}

///|
test "adhoc_server accepts --sse-url and refuses it alongside --http-url" {
  let opts = parse_options(["--sse-url", "https://h/sse"])
  match adhoc_server(opts) {
    Some(server) =>
      assert_true(server.kind is Sse({ url: "https://h/sse", headers: _, }))
    None => assert_true(false)
  }
  let both = parse_options([
    "--sse-url", "https://h/sse", "--http-url", "https://h/mcp",
  ])
  let failed = try {
    ignore(adhoc_server(both))
    false
  } catch {
    _ => true
  }
  assert_true(failed)
}

///|
/// A server definition for target-resolution tests.
fn target_test_server(name : String) -> Server {
  { name, kind: Http({ url: "https://h/mcp", headers: Map([]), }), note: "", }
}

///|
test "resolve_target keeps dotted server names addressable" {
  let servers = [target_test_server("srv"), target_test_server("a.b")]
  // Tool names may contain dots, so the first dot stays the default.
  assert_eq(resolve_target("srv.a.b", servers, false), ("srv", "a.b"))
  // A configured dotted server name wins over the first dot.
  assert_eq(resolve_target("a.b.c", servers, false), ("a.b", "c"))
  // An unknown server keeps the first-dot split for the error message.
  assert_eq(resolve_target("nope.tool.x", servers, false), ("nope", "tool.x"))
}

///|
test "resolve_target keeps astral characters intact" {
  let servers = [target_test_server("srv😀")]
  assert_eq(resolve_target("srv😀.tool", servers, false), ("srv😀", "tool"))
  assert_eq(resolve_target("srv😀.a.b", servers, false), ("srv😀", "a.b"))
}
