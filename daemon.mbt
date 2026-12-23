///|
/// Optional, per-user keep-alive service. IPC is authenticated newline JSON on
/// loopback TCP; the address and random secret live in a private directory.
/// Requests are handled serially so two clients never read one MCP stream.
priv struct DaemonLocator {
  port : Int32
  token : String
}

///|
priv struct DaemonEntry {
  name : String
  fingerprint : String
  live : LiveSession
  mut last_used : Int64
}

///|
/// Serialises stderr so two coroutines never drive the fd at once.
///
/// The async runtime performs writes to a non-pollable fd (a regular file, a
/// pipe from `subprocess`, a CI log) on a worker thread, and rejects a second
/// concurrent write to the same handle with an uncatchable panic — the whole
/// CLI aborts. Progress lines are genuinely concurrent (`--all` connects to
/// every server at once, the spinner redraws while they do), so each write
/// takes this lock.
let stderr_lock : @async.Mutex = @async.Mutex::Mutex()

///|
/// Rotate `daemon.log` to `daemon.log.1` when the service is next started and
/// the file has grown past this size, so restarting a service that has been
/// noisy for a long time does not keep appending to an unbounded log.
const DAEMON_LOG_MAX_BYTES : Int64 = 1048576L

///|
/// Write to standard error without ever taking the process down.
///
/// The write itself stays inline rather than being handed to a spawned task:
/// a scheduled write can lose the race with process exit, which silently
/// dropped the "connecting to ..." progress line.
async fn write_stderr(text : String) -> Unit {
  stderr_lock.acquire()
  defer stderr_lock.release()
  // Server names and errors reach this path; a terminal must not interpret
  // escapes that came from a config or a server.
  let safe = if mcpbox_is_tty(2) { sanitize_for_terminal(text) } else { text }
  @stdio.stderr.write(safe) catch {
    _ => ()
  }
}

///|
/// Write already-controlled text (the spinner's own escape sequences) without
/// stripping control characters. Callers must sanitize any untrusted part
/// before building the string.
async fn write_stderr_raw(text : String) -> Unit {
  stderr_lock.acquire()
  defer stderr_lock.release()
  @stdio.stderr.write(text) catch {
    _ => ()
  }
}

///|
async fn startup_progress(opts : Options, message : String) -> Unit {
  if !opts.quiet && !opts.json {
    write_stderr("mcpbox: " + message + "\n")
  }
}

///|
/// Animate only when stderr is a terminal. Pipes, CI logs, `--quiet` and
/// `--json` keep their existing plain (or silent) output.
fn interactive_progress(opts : Options) -> Bool {
  !opts.quiet && !opts.json && mcpbox_is_tty(2)
}

///|
/// Individual "connecting to..." lines would fight the spinner's carriage
/// returns, so on a terminal the spinner is the only thing drawn while
/// servers start.
async fn server_progress(opts : Options, message : String) -> Unit {
  if !interactive_progress(opts) {
    startup_progress(opts, message)
  }
}

///|
fn progress_line(label : String, frame : Int32, elapsed_ms : Int32) -> String {
  let frames : Array[String] = [
    "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏",
  ]
  "\r\u{001b}[2Kmcpbox: " +
  sanitize_for_terminal(label) +
  " " +
  frames[frame % frames.length()] +
  " " +
  (elapsed_ms / 1000).to_string() +
  "s"
}

///|
/// Redraw one status line until the task group cancels it. The initial delay
/// avoids a distracting flash when every server answers quickly.
async fn spinner_loop(label : String) -> Unit {
  @async.sleep(300)
  let mut frame = 0
  let mut elapsed_ms = 300
  while true {
    write_stderr_raw(progress_line(label, frame, elapsed_ms))
    @async.sleep(100)
    frame += 1
    elapsed_ms += 100
  }
}

///|
async fn clear_progress_line() -> Unit {
  write_stderr_raw("\r\u{001b}[2K")
}

///|
fn daemon_directory() -> String raise McpError {
  match @env.get_env_var("XDG_RUNTIME_DIR") {
    Some(path) if path.length() > 0 => path + "/mcpbox"
    _ => {
      let home = home_dir()
      if home.length() == 0 {
        raise fail("background mode needs HOME or XDG_RUNTIME_DIR")
      }
      home + "/.cache/mcpbox/run"
    }
  }
}

///|
fn native_path(path : String) -> Bytes {
  @utf8.encode(path + "\u{0000}")
}

///|
fn daemon_string(value : Json, field : String) -> String raise McpError {
  match value {
    Object(fields) =>
      match fields.get(field) {
        Some(String(text)) => text
        _ => raise fail("daemon message needs a string '\{field}'")
      }
    _ => raise fail("daemon message must be an object")
  }
}

///|
fn daemon_field(value : Json, field : String) -> Json raise McpError {
  match value {
    Object(fields) =>
      match fields.get(field) {
        Some(result) => result
        None => raise fail("daemon message is missing '\{field}'")
      }
    _ => raise fail("daemon message must be an object")
  }
}

///|
fn daemon_port(value : Json) -> Int32 raise McpError {
  let text = daemon_string(value, "port")
  let port = @string.parse_int(text) catch {
    _ => raise fail("invalid daemon port")
  }
  if port <= 0 || port > 65535 {
    raise fail("invalid daemon port")
  }
  port
}

///|
async fn read_daemon_locator() -> DaemonLocator? {
  try {
    let directory = daemon_directory()
    if !mcpbox_private_directory(native_path(directory)) {
      return None
    }
    let value = @json.parse(@fs.read_file(directory + "/endpoint.json").text())
    Some({ port: daemon_port(value), token: daemon_string(value, "token"), })
  } catch {
    _ => None
  }
}

///|
/// A connect-only probe also works while the service is busy with a tool.
/// Never interpret a slow tool as a reason to launch a second service.
async fn running_daemon() -> DaemonLocator? {
  match read_daemon_locator() {
    None => None
    Some(locator) => {
      let reachable = @async.with_timeout_opt(500, () => {
        let conn = @socket.Tcp::connect(
          @socket.Addr::parse("127.0.0.1:\{locator.port}"),
        )
        conn.close()
        true
      }) catch {
        _ => None
      }
      if reachable is Some(true) {
        Some(locator)
      } else {
        None
      }
    }
  }
}

///|
/// `-b` starts the service when necessary. Ordinary commands reuse an existing
/// service, but remain one-shot if none is running. Calls are never retried:
/// a lost reply might mean a side-effecting tool already ran.
///
/// An ad-hoc server (`--http-url`, `--sse-url`, or `--stdio`) never uses the
/// service. It is defined by this command line, not by a config file the daemon
/// could share, and a long-lived session keyed on the name `adhoc` would keep a
/// process alive that no config describes.
async fn daemon_for_command(opts : Options) -> DaemonLocator? raise Error {
  if adhoc_server(opts) is Some(_) {
    return None
  }
  let existing = running_daemon()
  if existing is Some(_) || !opts.background {
    return existing
  }
  let directory = daemon_directory()
  @fs.mkdir(directory, recursive=true, allow_exist=true, permission=0o700)
  if !mcpbox_private_directory(native_path(directory)) {
    raise fail(
      "daemon directory must be owned by you and private (0700): " + directory,
    )
  }
  startup_progress(opts, "starting background service…")
  let argv = @env.args()
  if argv.length() == 0 {
    raise fail("cannot find the mcpbox executable")
  }
  let executable = @fs.realpath(argv[0]) catch { _ => argv[0] }
  let log_path = directory + "/daemon.log"
  // Keep one rotated generation: a service that lives for weeks must not grow
  // its log until the disk is full. A file left by an earlier version may also
  // have wider permissions, so the mode is enforced before appending.
  let log_exists = @fs.exists(log_path) catch { _ => false }
  let log_size = if log_exists {
    @fs.file_size(log_path) catch {
      _ => 0L
    }
  } else {
    0L
  }
  if log_size > DAEMON_LOG_MAX_BYTES {
    @fs.rename(log_path, log_path + ".1", replace=true) catch {
      _ => ()
    }
  }
  @fs.chmod(log_path, 0o600) catch {
    _ => ()
  }
  let input = @process.redirect_from_file("/dev/null")
  let output = @process.redirect_to_file(
    log_path,
    append=true,
    permission=0o600,
  )
  ignore(
    @process.spawn_orphan(
      executable,
      ["__daemon"],
      stdin=input,
      stdout=output,
      stderr=output,
    ),
  )
  // Racing launchers are harmless: only the process holding the OS lock may
  // publish an endpoint. No stale PID or lock-directory recovery is needed.
  for _ in 0..<100 {
    match running_daemon() {
      Some(locator) => return Some(locator)
      None => @async.sleep(50)
    }
  }
  raise fail(
    "background service did not start; see " + directory + "/daemon.log",
  )
}

///|
/// Stable serialization is used only for detecting changed server settings;
/// object insertion order must not cause unnecessary server restarts.
fn daemon_canonical(value : Json) -> String {
  match value {
    Object(fields) => {
      let keys = Array::from_iter(fields.keys())
      keys.sort_by((a, b) => a.lexical_compare(b))
      let parts : Array[String] = []
      for key in keys {
        parts.push(
          Json::string(key).stringify() +
          ":" +
          daemon_canonical(fields.get(key).unwrap_or(Json::null())),
        )
      }
      "{" + parts.join(",") + "}"
    }
    Array(values) => "[" + values.map(daemon_canonical).join(",") + "]"
    _ => value.stringify()
  }
}

///|
fn daemon_map_json(values : Map[String, String]) -> Json {
  let fields : Map[String, Json] = Map([])
  for key, value in values {
    fields[key] = Json::string(value)
  }
  Json::object(fields)
}

///|
fn daemon_string_map(value : Json) -> Map[String, String] raise McpError {
  guard value is Object(fields) else {
    raise fail("expected daemon string map")
  }
  let result : Map[String, String] = Map([])
  for key, value in fields {
    guard value is String(text) else {
      raise fail("expected daemon string value")
    }
    result[key] = text
  }
  result
}

///|
/// Pass resolved configuration, not a name to rediscover in the daemon's cwd.
/// A stdio child's complete environment comes from this client, not from the
/// shell that happened to launch the service first.
fn daemon_work(operation : String, server : Server, opts : Options) -> Json {
  let cwd = @env.current_dir().unwrap_or("")
  let spec = match server.kind {
    Stdio(spec) => {
      let environment = @env.get_env_vars()
      for key, value in spec.env {
        environment[key] = value
      }
      Json::object({
        "command": Json::string(spec.command),
        "args": Json::array(spec.args.map(arg => Json::string(arg))),
        "env": daemon_map_json(environment),
        "cwd": Json::string(if spec.cwd.length() > 0 { spec.cwd } else { cwd }),
      })
    }
    Http(spec) =>
      Json::object({
        "url": Json::string(spec.url),
        "headers": daemon_map_json(spec.headers),
      })
    Sse(spec) =>
      Json::object({
        "url": Json::string(spec.url),
        "headers": daemon_map_json(spec.headers),
      })
  }
  Json::object({
    "op": Json::string(operation),
    "name": Json::string(server.name),
    "scope": Json::string(
      cwd +
      "\n" +
      @env.get_env_var("MCPBOX_CONFIG").unwrap_or("") +
      "\n" +
      @env.get_env_var("MCPBOX_TRUST_PROJECT").unwrap_or(""),
    ),
    "transport": Json::string(transport_label(server)),
    "spec": spec,
    "timeout": Json::string(opts.timeout_ms.to_string()),
  })
}

///|
fn daemon_decode_server(request : Json) -> Server raise McpError {
  let spec = daemon_field(request, "spec")
  let kind = match daemon_string(request, "transport") {
    "stdio" => {
      let args = daemon_strings(daemon_field(spec, "args"))
      ServerKind::Stdio({
        command: daemon_string(spec, "command"),
        args,
        env: daemon_string_map(daemon_field(spec, "env")),
        cwd: daemon_string(spec, "cwd"),
      })
    }
    "http" =>
      ServerKind::Http({
        url: daemon_string(spec, "url"),
        headers: daemon_string_map(daemon_field(spec, "headers")),
      })
    "sse" =>
      ServerKind::Sse({
        url: daemon_string(spec, "url"),
        headers: daemon_string_map(daemon_field(spec, "headers")),
      })
    _ => raise fail("unknown daemon transport")
  }
  { name: daemon_string(request, "name"), kind, note: "background session", }
}

///|
fn daemon_strings(value : Json) -> Array[String] raise McpError {
  guard value is Array(values) else {
    raise fail("expected daemon string array")
  }
  let result : Array[String] = []
  for value in values {
    guard value is String(text) else {
      raise fail("expected daemon string argument")
    }
    result.push(text)
  }
  result
}

///|
/// How long a kept-alive session may sit unused before it is retired. Four
/// hours is upstream mcporter's default; `MCPBOX_IDLE_TIMEOUT` (seconds, 0
/// disables retirement) overrides it.
const DAEMON_IDLE_TIMEOUT_MS : Int64 = 14400000L

///|
fn idle_timeout_from_env_value(text : String?) -> Int64 {
  match text {
    None => DAEMON_IDLE_TIMEOUT_MS
    Some(text) => {
      let seconds = @string.parse_int(text.trim().to_owned()) catch {
        _ => return DAEMON_IDLE_TIMEOUT_MS
      }
      // A negative value is a typo, not a request to keep sessions forever;
      // only an explicit 0 disables retirement.
      if seconds < 0 {
        DAEMON_IDLE_TIMEOUT_MS
      } else {
        seconds.to_int64() * 1000L
      }
    }
  }
}

///|
fn daemon_idle_timeout_ms() -> Int64 {
  idle_timeout_from_env_value(@env.get_env_var("MCPBOX_IDLE_TIMEOUT"))
}

///|
/// Which entries have been unused for at least `idle_ms`. Separate from
/// closing them so the decision can be tested without a live session.
fn idle_keys_at(
  last_used : Map[String, Int64],
  idle_ms : Int64,
  now : Int64,
) -> Array[String] {
  let out : Array[String] = []
  for key, used in last_used {
    if now - used >= idle_ms {
      out.push(key)
    }
  }
  out
}

///|
fn daemon_idle_keys(
  sessions : Map[String, DaemonEntry],
  idle_ms : Int64,
  now : Int64,
) -> Array[String] {
  let last_used : Map[String, Int64] = Map([])
  for key, entry in sessions {
    last_used[key] = entry.last_used
  }
  idle_keys_at(last_used, idle_ms, now)
}

///|
/// Close sessions that have gone quiet. The caller holds the execute lock, so
/// no call can be in flight while this runs.
async fn daemon_retire_idle(
  sessions : Map[String, DaemonEntry],
  idle_ms : Int64,
  now : Int64,
) -> Int32 {
  let stale = daemon_idle_keys(sessions, idle_ms, now)
  for key in stale {
    match sessions.get(key) {
      Some(entry) => {
        sessions.remove(key)
        entry.live.close()
      }
      None => ()
    }
  }
  stale.length()
}

///|
/// Sweep idle sessions on a timer. Runs for the life of the daemon; each pass
/// takes the execute lock, so an in-flight call is never interrupted.
async fn daemon_idle_sweeper(
  sessions : Map[String, DaemonEntry],
  execute_lock : @async.Mutex,
  idle_ms : Int64,
) -> Unit {
  // Check often enough that a retired session is not far past its deadline,
  // but never more than once a minute.
  let quarter = idle_ms / 4
  let interval = if quarter < 1000L {
    1000
  } else if quarter > 60000L {
    60000
  } else {
    quarter.to_int()
  }
  for ;; {
    @async.sleep(interval)
    execute_lock.acquire()
    let retired = daemon_retire_idle(sessions, idle_ms, @async.now()) catch {
      _ => 0
    }
    execute_lock.release()
    if retired > 0 {
      write_stderr("mcpbox-daemon: retired \{retired} idle session(s)\n")
    }
  }
}

///|
async fn daemon_request(
  locator : DaemonLocator,
  request : Json,
  timeout_ms : Int32,
) -> Json raise Error {
  guard request is Object(fields) else { raise fail("invalid daemon request") }
  fields["token"] = Json::string(locator.token)
  // A fresh session needs initialization, tools/list, and possibly tools/call.
  // Leave a bounded allowance for those requests and queueing; avoid overflow.
  let budget = if timeout_ms > 500000000 {
    2147483647
  } else {
    timeout_ms * 4 + 10000
  }
  @async.with_timeout(budget, () => {
    let conn = @socket.Tcp::connect(
      @socket.Addr::parse("127.0.0.1:\{locator.port}"),
    )
    defer conn.close()
    conn.write(request.stringify() + "\n")
    let reader : &@io.Reader = conn
    let line = reader.read_until("\n")
    guard line is Some(text) else {
      raise fail("background service disconnected; the request was not retried")
    }
    let response = @json.parse(text)
    match response {
      Object(reply) =>
        match reply.get("error") {
          Some(String(message)) => raise fail(message)
          _ => daemon_field(response, "result")
        }
      _ => raise fail("invalid background service response")
    }
  })
}

///|
async fn daemon_execute(
  request : Json,
  sessions : Map[String, DaemonEntry],
) -> (Json, Bool) raise Error {
  let operation = daemon_string(request, "op")
  if operation == "stop" {
    let name = daemon_string(request, "name")
    let keys = Array::from_iter(sessions.keys())
    let mut stopped = 0
    for key in keys {
      match sessions.get(key) {
        Some(entry) if name == "all" || entry.name == name => {
          sessions.remove(key)
          entry.live.close()
          stopped += 1
        }
        _ => ()
      }
    }
    return (
      Json::object({
        "stopped": Json::number(stopped.to_double(), repr=stopped.to_string()),
      }),
      name == "all",
    )
  }
  if operation != "list" && operation != "call" {
    raise fail("unknown daemon operation")
  }
  let timeout = @string.parse_int(daemon_string(request, "timeout"))
  if timeout <= 0 {
    raise fail("invalid daemon request timeout")
  }
  let server = daemon_decode_server(request)
  let key = daemon_string(request, "scope") + "\n" + server.name
  let fingerprint = daemon_string(request, "transport") +
    daemon_canonical(daemon_field(request, "spec"))
  match sessions.get(key) {
    Some(entry) if entry.fingerprint != fingerprint => {
      sessions.remove(key)
      entry.live.close()
    }
    _ => ()
  }
  let live = match sessions.get(key) {
    Some(entry) => entry.live
    None => {
      let live = open_live_session(server, timeout, inherit_env=false)
      sessions[key] = {
        name: server.name,
        fingerprint,
        live,
        last_used: @async.now(),
      }
      live
    }
  }
  match sessions.get(key) {
    Some(entry) => entry.last_used = @async.now()
    None => ()
  }
  let session = live.session()
  // Only a transport failure invalidates the warm session. A missing tool name
  // or a malformed argument is a caller mistake, and dropping the child would
  // make the next command pay the startup cost again for no reason.
  let tools_result : Result[Array[Tool], Error] = Ok(
    session.list_tools(timeout),
  ) catch {
    error => Err(error)
  }
  let tools = match tools_result {
    Ok(tools) => tools
    Err(error) => {
      // After a timeout or malformed reply the MCP stream may be out of sync.
      // Drop it, but never retry the operation automatically.
      sessions.remove(key)
      live.close()
      raise error
    }
  }
  if operation == "list" {
    // parse_server_info expects the MCP initialize shape.
    let info = session.server_info()
    let response = Json::object({
      "serverInfo": Json::object({
        "name": Json::string(info.name),
        "version": Json::string(info.version),
      }),
      "protocolVersion": Json::string(info.protocol_version),
      "instructions": Json::string(info.instructions),
      "tools": Json::array(tools.map(tool_to_json)),
    })
    return (response, false)
  }
  let name = daemon_string(request, "tool")
  let tool = match find_tool(tools, name) {
    Some(tool) => tool
    None =>
      raise fail(
        "'\{server.name}' has no tool named '\{name}'" + available_tools(tools),
      )
  }
  // Code mode has already resolved and coerced its arguments to JSON, while
  // `call` sends `key=value` strings. Accept both so neither path pays for a
  // lossy round trip through the other representation.
  let arguments = match request {
    Object(fields) =>
      match fields.get("arguments") {
        Some(value) => value
        None =>
          build_arguments(
            daemon_strings(daemon_field(request, "pairs")),
            tool.input_schema,
          )
      }
    _ =>
      build_arguments(
        daemon_strings(daemon_field(request, "pairs")),
        tool.input_schema,
      )
  }
  let call_result : Result[Json, Error] = Ok(
    call_result_to_json(session.call_tool(name, arguments, timeout)),
  ) catch {
    error => Err(error)
  }
  match call_result {
    Ok(result) => (result, false)
    Err(error) => {
      sessions.remove(key)
      live.close()
      raise error
    }
  }
}

///|
/// Compare two secrets without an early exit, so the time taken does not
/// reveal how much of a guessed token was correct. Lengths differ only for a
/// malformed request, which is rejected anyway.
fn secret_matches(expected : String, supplied : String) -> Bool {
  if expected.length() != supplied.length() {
    return false
  }
  let a = expected.to_array()
  let b = supplied.to_array()
  let mut difference = 0
  for i in 0..<a.length() {
    difference = difference | (a[i].to_int() ^ b[i].to_int())
  }
  difference == 0
}

///|
/// The largest request accepted before authentication. A daemon request is a
/// single JSON object; anything larger is either a bug or a local client trying
/// to make the service allocate without knowing the token.
const DAEMON_MAX_REQUEST_BYTES : Int32 = 1048576

///|
/// How long an unauthenticated connection may take to send its request. The
/// client is local, so this only needs to cover scheduling and JSON encoding.
const DAEMON_AUTH_TIMEOUT_MS : Int32 = 1000

///|
/// Concurrent connections handled by the daemon. Reads happen in parallel;
/// tool execution is serialized on a mutex because it owns the shared sessions.
const DAEMON_MAX_CONNECTIONS : Int32 = 64

///|
/// Read one newline-terminated request, refusing to buffer more than
/// `DAEMON_MAX_REQUEST_BYTES`. `None` means the peer connected and closed
/// without a request (the liveness probe).
async fn read_daemon_request(conn : @socket.Tcp) -> String? raise Error {
  let buffer : FixedArray[Byte] = FixedArray::make(
    DAEMON_MAX_REQUEST_BYTES + 1,
    b'\x00',
  )
  let mut total = 0
  while total <= DAEMON_MAX_REQUEST_BYTES {
    let remaining = DAEMON_MAX_REQUEST_BYTES + 1 - total
    let limit = if remaining < 4096 { remaining } else { 4096 }
    let chunk = conn.read_some(max_len=limit)
    match chunk {
      None => break
      Some(bytes) =>
        for byte in bytes {
          if byte == b'\n' {
            return Some(
              @utf8.decode(buffer.unsafe_reinterpret_as_bytes()[0:total]),
            )
          }
          if total >= DAEMON_MAX_REQUEST_BYTES {
            raise fail("background service request is too large")
          }
          buffer[total] = byte
          total += 1
        }
    }
  }
  if total == 0 {
    None
  } else {
    Some(@utf8.decode(buffer.unsafe_reinterpret_as_bytes()[0:total]))
  }
}

///|
async fn handle_daemon_connection(
  conn : @socket.Tcp,
  token : String,
  sessions : Map[String, DaemonEntry],
  execute_lock : @async.Mutex,
  listener : @socket.TcpServer,
  endpoint : String,
) -> Unit {
  defer conn.close()
  let line = @async.with_timeout(DAEMON_AUTH_TIMEOUT_MS, () => {
    read_daemon_request(conn)
  }) catch {
    _ => None
  }
  let text = match line {
    None => return
    Some(text) => text
  }
  let request = @json.parse(text) catch { _ => return }
  let supplied = daemon_string(request, "token") catch { _ => "" }
  if !secret_matches(token, supplied) {
    return
  }
  execute_lock.acquire()
  defer execute_lock.release()
  let (response, quit) = try {
    let (result, quit) = daemon_execute(request, sessions)
    (Json::object({ "result": result }), quit)
  } catch {
    error => (Json::object({ "error": Json::string(error_text(error)) }), false)
  }
  @async.with_timeout(5000, () => conn.write(response.stringify() + "\n")) catch {
    _ => ()
  }
  // Closing a listener does not reliably wake a pending `accept` in the
  // async runtime, so a `stop all` must terminate the process itself. Do it
  // only after the response is on the wire; the endpoint is removed first so
  // the next command starts a fresh daemon rather than reading a stale one.
  if quit {
    listener.close()
    @fs.remove(endpoint) catch {
      _ => ()
    }
    mcpbox_exit(0)
  }
}

///|
async fn daemon_main() -> Unit raise Error {
  let directory = daemon_directory()
  if !mcpbox_private_directory(native_path(directory)) {
    raise fail("unsafe daemon directory: " + directory)
  }
  let lock = mcpbox_daemon_lock(native_path(directory + "/service.lock"))
  if lock == -1 {
    return
  }
  if lock < 0 {
    raise fail("cannot lock daemon directory: " + directory)
  }
  defer mcpbox_close_fd(lock)
  let entropy = @env.rand(32)
  guard entropy is Some(bytes) else {
    raise fail("cannot generate daemon authentication token")
  }
  let secret = StringBuilder()
  let hex = "0123456789abcdef".to_array()
  for byte in bytes {
    let value = byte.to_int()
    secret.write_char(hex[value >> 4])
    secret.write_char(hex[value & 0xF])
  }
  let token = secret.to_string()
  let listener = @socket.TcpServer::TcpServer(
    @socket.Addr::parse("127.0.0.1:0"),
  )
  defer listener.close()
  let endpoint = directory + "/endpoint.json"
  let locator = Json::object({
    "port": Json::string(listener.addr.port().to_string()),
    "token": Json::string(token),
  })
  @fs.write_file(
    endpoint + ".tmp",
    locator.stringify(),
    create_mode=@fs.CreateOrTruncate,
    permission=0o600,
  )
  @fs.rename(endpoint + ".tmp", endpoint, replace=true)
  let sessions : Map[String, DaemonEntry] = Map([])
  let execute_lock = @async.Mutex::Mutex()
  let idle_ms = daemon_idle_timeout_ms()
  @async.with_task_group(group => {
    if idle_ms > 0L {
      group.spawn_bg(no_wait=true, () => {
        daemon_idle_sweeper(sessions, execute_lock, idle_ms)
      })
    }
    listener.run_forever(
      (conn, _) => {
        handle_daemon_connection(
          conn, token, sessions, execute_lock, listener, endpoint,
        )
      },
      max_connections=DAEMON_MAX_CONNECTIONS,
    )
  })
  for _, entry in sessions {
    entry.live.close()
  }
  @fs.remove(endpoint) catch {
    _ => ()
  }
}

///|
async fn cmd_stop(args : Array[String]) -> Unit raise Error {
  let opts = parse_options(args)
  if opts.help {
    print_line(help_text())
    return
  }
  if opts.positional.length() != 1 {
    raise fail("usage: mcpbox stop <server|all>")
  }
  let name = opts.positional[0]
  let result = match running_daemon() {
    None => Json::object({ "stopped": Json::number(0.0, repr="0") })
    Some(locator) =>
      daemon_request(
        locator,
        Json::object({ "op": Json::string("stop"), "name": Json::string(name) }),
        opts.timeout_ms,
      )
  }
  if opts.json {
    print_line(result.stringify())
  } else {
    print_line(
      "\{name}: " +
      daemon_field(result, "stopped").stringify() +
      " background session(s) stopped",
    )
  }
}
