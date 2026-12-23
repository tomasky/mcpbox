///|
/// Options for a JavaScript-mode test: `--json` so console output is collected
/// in `prints` instead of printed, and no positional arguments.
fn js_test_options(json : Bool) -> Options {
  {
    json,
    brief: false,
    raw: false,
    no_docs: false,
    all_servers: false,
    background: false,
    quiet: true,
    help: false,
    timeout_ms: 30000,
    types: false,
    js: true,
    code_source: None,
    http_url: None,
    sse_url: None,
    stdio: None,
    positional: [],
  }
}

///|
/// Run a script with no servers open, so only the engine and the queue are
/// under test.
async fn js_run_alone(
  script : String,
  prints : Array[Json],
) -> Json raise Error {
  let sessions : Map[String, Session] = Map([])
  let tools : Map[String, Array[Tool]] = Map([])
  let unavailable : Map[String, String] = Map([])
  run_js_script(
    script,
    [],
    sessions,
    tools,
    unavailable,
    None,
    js_test_options(true),
    prints,
  )
}

///|
/// The message a failing script reports.
async fn js_error_text(script : String) -> String {
  let prints : Array[Json] = []
  let _ = js_run_alone(script, prints) catch {
    error => return error_text(error)
  }
  ""
}

///|
test "a queued request is read back as id, name and pairs" {
  let request = @json.parse(
    "{\"id\":7,\"name\":\"srv.echo\",\"args\":{\"text\":\"hi\",\"n\":2}}",
  )
  assert_eq(js_request_id(request), 7)
  assert_eq(js_request_name(request), "srv.echo")
  let pairs = js_request_pairs(request)
  assert_eq(pairs.length(), 2)
  let fields : Map[String, Json] = Map([])
  for pair in pairs {
    fields[pair.0] = pair.1
  }
  assert_eq(fields.get("text").unwrap_or(Json::null()), Json::string("hi"))
  assert_eq(fields.get("n").unwrap_or(Json::null()), Json::number(2.0))
}

///|
test "a request without arguments has no pairs" {
  let request = @json.parse("{\"id\":1,\"name\":\"srv.echo\"}")
  assert_eq(js_request_pairs(request).length(), 0)
}

///|
async test "a script prints and returns a value" {
  let prints : Array[Json] = []
  let value = js_run_alone(
    "console.log('a', 1); console.log({k: [1, 2]}); return {answer: 42};", prints,
  )
  assert_eq(prints.length(), 2)
  assert_eq(prints[0], Json::string("a 1"))
  assert_eq(prints[1], Json::string("{\"k\":[1,2]}"))
  assert_eq(value.stringify(), "{\"answer\":42}")
}

///|
async test "a script without a return value ends at null" {
  let prints : Array[Json] = []
  let value = js_run_alone("var unused = 1;", prints)
  assert_eq(value.stringify(), "null")
}

///|
async test "a failed call rejects inside try/catch" {
  let value = js_run_alone(
    "try { await call('nope.tool', {}); } catch (e) { return e.message; }",
    [],
  )
  assert_eq(value.stringify(), "\"no server named 'nope'\"")
}

///|
async test "a call target needs a server and a tool" {
  let value = js_run_alone(
    "try { await call('bare', {}); } catch (e) { return e.message; }",
    [],
  )
  assert_eq(value.stringify(), "\"'bare' must be <server>.<tool>\"")
}

///|
async test "an uncaught failure stops the script" {
  let message = js_error_text("await call('nope.tool', {});")
  assert_true(message.contains("no server named 'nope'"))
  assert_true(!message.contains("still waiting"))
}

///|
async test "call rejects arguments that are not an object" {
  let value = js_run_alone(
    "try { await call('nope.tool', 'text'); } catch (e) { return e.message; }",
    [],
  )
  assert_eq(
    value.stringify(),
    "\"call arguments must be an object, not string\"",
  )
}

///|
async test "call accepts a missing or null argument object" {
  let value = js_run_alone(
    "try { await call('nope.tool', null); } catch (e) { return e.message; }",
    [],
  )
  assert_eq(value.stringify(), "\"no server named 'nope'\"")
}

///|
async test "console output keeps non-ASCII text" {
  let prints : Array[Json] = []
  let value = js_run_alone(
    "console.log('héllo', '中文', '😀'); return '中文';", prints,
  )
  assert_eq(prints.length(), 1)
  assert_eq(prints[0], Json::string("héllo 中文 😀"))
  assert_eq(value.stringify(), "\"中文\"")
}

///|
async test "a syntax error is reported with the engine's message" {
  let message = js_error_text("var x = ;")
  assert_true(message.contains("SyntaxError"))
}

///|
async test "runaway recursion is reported, not a crash" {
  let message = js_error_text("function f(){ return f(); } f();")
  assert_true(message.contains("stack overflow"))
  assert_true(message.contains("more frames"))
}

///|
async test "throwing a string reports the string" {
  let message = js_error_text("throw 'boom';")
  assert_eq(message, "boom")
}

///|
async test "throwing an empty string still fails the script" {
  let message = js_error_text("throw '';")
  assert_eq(message, "the script failed")
}

///|
async test "throwing a non-string primitive reports its value" {
  assert_eq(js_error_text("throw 42;"), "42")
  assert_eq(js_error_text("throw false;"), "false")
}
