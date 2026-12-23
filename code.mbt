///|
/// Code Mode: instead of one tool call per command, a small script composes
/// calls and only what it prints comes back. The model (or the shell) writes
/// code against the tool API, intermediate results stay inside mcpbox, and the
/// final value is all that reaches the caller.
///
/// The script language is deliberately tiny and line-oriented:
///
///     found = context7.resolve-library-id query="react hooks" libraryName=react
///     $found
///     docs = context7.query-docs libraryId=/facebook/react query="useEffect"
///     $docs
///
/// A variable holds the unwrapped MCP result: `structuredContent` when the
/// server sent it, otherwise a single JSON text block, otherwise the joined
/// text. `$name` followed by `.field` and `[index]` reads into it, so one call
/// can feed the next without the value traveling through a model's context.

///|
/// One step of a code-mode reference: a field read or an array index.
priv enum CodePath {
  Field(String)
  Index(Int32)
}

///|
/// One line of a code-mode script.
priv enum CodeStepKind {
  /// `name = server.tool key=value ...`, or the same without `name =`.
  Call(String?, String, String, Array[String])
  /// `$name.path...`, printed where it appears.
  Show(String)
  /// `for name in $list` — repeats the lines up to its `end`, binding one item
  /// at a time so the body can reference `$name`.
  For(String, String)
  /// `end` — closes the innermost `for`.
  End
}

///|
/// A script line plus its source line, for error messages.
priv struct CodeStep {
  line : Int32
  kind : CodeStepKind
}

///|
/// Whether a character may start a variable name. A leading digit would make
/// `US$5` look like a reference to a variable named `5`, which can never be
/// bound (`is_code_name` rejects it), so only a letter or `_` opens a name.
fn is_code_var_start(c : Char) -> Bool {
  (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_'
}

///|
/// Whether a character may appear in a variable name. `-` is not one: a
/// reference is usually embedded in text (`"$x-$y"`), so a dash after a name
/// belongs to the text, not to the name.
fn is_code_var_char(c : Char) -> Bool {
  (c >= 'a' && c <= 'z') ||
  (c >= 'A' && c <= 'Z') ||
  (c >= '0' && c <= '9') ||
  c == '_'
}

///|
/// Whether a character may appear in a field name after a dot. Server results
/// routinely use `-` in keys (`library-id`), so a field may contain one.
fn is_code_field_char(c : Char) -> Bool {
  is_code_var_char(c) || c == '-'
}

///|
/// Scan `$name.path[0]` starting at the `$` in `chars[start]`. Returns the
/// variable name, its path, and the index just past the reference, so one
/// scanner serves both a whole-value reference and a `$ref` embedded in a
/// longer string.
fn scan_code_path(
  chars : Array[Char],
  start : Int32,
  text : String,
) -> (String, Array[CodePath], Int32) raise McpError {
  let name = StringBuilder()
  let mut i = start + 1
  if i >= chars.length() || !is_code_var_start(chars[i]) {
    raise fail("'" + text + "' does not name a variable")
  }
  while i < chars.length() && is_code_var_char(chars[i]) {
    name.write_char(chars[i])
    i += 1
  }
  if name.to_string().length() == 0 {
    raise fail("'" + text + "' does not name a variable")
  }
  let paths : Array[CodePath] = []
  let mut done = false
  while i < chars.length() && !done {
    if chars[i] == '.' {
      i += 1
      let field = StringBuilder()
      while i < chars.length() && is_code_field_char(chars[i]) {
        field.write_char(chars[i])
        i += 1
      }
      if field.to_string().length() == 0 {
        raise fail("'" + text + "' has an empty field after '.'")
      }
      paths.push(Field(field.to_string()))
    } else if chars[i] == '[' {
      i += 1
      let mut index = 0
      let mut digits = 0
      while i < chars.length() && chars[i] >= '0' && chars[i] <= '9' {
        // Nine digits still fit in the Int32 `Index` carries; the tenth is
        // rejected before it can wrap into a negative index.
        if digits >= 9 {
          raise fail("'" + text + "' has an index that is too large")
        }
        index = index * 10 + (chars[i].to_int() - '0'.to_int())
        digits += 1
        i += 1
      }
      if digits == 0 || i >= chars.length() || chars[i] != ']' {
        raise fail("'" + text + "' has a malformed [index]")
      }
      i += 1
      paths.push(Index(index))
    } else {
      // Not part of the reference: a caller embedding `$ref` in a longer
      // string continues from here.
      done = true
    }
  }
  (name.to_string(), paths, i)
}

///|
/// Parse `$name.path[0].field` into the variable name and its path. The whole
/// text must be the reference; trailing characters are an error, not a silent
/// truncation.
fn parse_code_path(text : String) -> (String, Array[CodePath]) raise McpError {
  guard text.has_prefix("$") && text.length() > 1 else {
    raise fail(
      "'" +
      text +
      "' is not a $variable reference (write $name or $name[0].field)",
    )
  }
  let chars = text.to_array()
  let (name, paths, next) = scan_code_path(chars, 0, text)
  if next < chars.length() {
    raise fail(
      "'" + text + "' has an unexpected character; use .field or [index]",
    )
  }
  (name, paths)
}

///|
/// Read a parsed path out of a variable's value.
fn resolve_code_path(
  vars : Map[String, Json],
  name : String,
  paths : Array[CodePath],
) -> Json raise McpError {
  let mut value = match vars.get(name) {
    Some(value) => value
    None => raise fail("unknown variable '$" + name + "'")
  }
  for path in paths {
    match path {
      Field(field) =>
        match value {
          Object(fields) =>
            value = match fields.get(field) {
              Some(found) => found
              None => raise fail("'$" + name + "' has no field '" + field + "'")
            }
          _ => raise fail("'$" + name + "' is not an object")
        }
      Index(index) =>
        match value {
          Array(items) =>
            if index >= items.length() {
              raise fail(
                "'$" +
                name +
                "' has no index " +
                index.to_string() +
                " (it has " +
                items.length().to_string() +
                " items)",
              )
            } else {
              value = items[index]
            }
          _ => raise fail("'$" + name + "' is not an array")
        }
    }
  }
  value
}

///|
/// Read a `$name.path[0]` reference out of the script's variables.
fn resolve_code_ref(
  vars : Map[String, Json],
  text : String,
) -> Json raise McpError {
  let (name, paths) = parse_code_path(text)
  resolve_code_path(vars, name, paths)
}

///|
/// Whether `text` is one whole reference, `$name.path` and nothing else. Such a
/// value keeps its JSON type; anything longer is interpolated as text.
fn is_code_whole_ref(text : String) -> Bool raise McpError {
  // `$$name` is the escaped, literal spelling, and a `$` that is not followed
  // by a name, as in `price=$`, is text rather than a broken reference.
  if !text.has_prefix("$") || text.has_prefix("$$") || text.length() == 1 {
    return false
  }
  let chars = text.to_array()
  if !is_code_var_start(chars[1]) {
    return false
  }
  let (_, _, next) = scan_code_path(chars, 0, text)
  next == chars.length()
}

///|
/// Replace every `$name.path` in `text` with its value, and `$$` with a literal
/// `$`. A `$` that does not start a name, as in `US$ 5`, is left alone, so only
/// a reference needs escaping.
fn interpolate_code_value(
  vars : Map[String, Json],
  text : String,
) -> String raise McpError {
  let chars = text.to_array()
  let out = StringBuilder()
  let mut i = 0
  while i < chars.length() {
    if chars[i] == '$' && i + 1 < chars.length() && chars[i + 1] == '$' {
      out.write_char('$')
      i += 2
    } else if chars[i] == '$' &&
      i + 1 < chars.length() &&
      is_code_var_start(chars[i + 1]) {
      let (name, paths, next) = scan_code_path(chars, i, text)
      out.write_string(render_code_value(resolve_code_path(vars, name, paths)))
      i = next
    } else {
      out.write_char(chars[i])
      i += 1
    }
  }
  out.to_string()
}

///|
/// A double-quoted value loses its enclosing quotes and the escapes the
/// tokenizer kept so a quote inside it could not close the value. Only `\"` and
/// `\\` are unescaped; everything else is sent as written, so a Windows path
/// keeps its backslashes.
fn strip_double_quotes(text : String) -> String {
  if !text.contains("\\") {
    return text
  }
  let chars = text.to_array()
  let out = StringBuilder()
  let mut i = 0
  while i < chars.length() {
    if chars[i] == '\\' &&
      i + 1 < chars.length() &&
      (chars[i + 1] == '"' || chars[i + 1] == '\\') {
      out.write_char(chars[i + 1])
      i += 2
    } else {
      out.write_char(chars[i])
      i += 1
    }
  }
  out.to_string()
}

///|
/// A quoted value loses its enclosing quotes, the way a shell would remove
/// them. Quotes inside a value (a JSON argument, say) are left alone.
fn strip_code_quotes(raw : String) -> String {
  if raw.length() >= 2 {
    let double_quoted = raw.has_prefix("\"") && raw.has_suffix("\"")
    if double_quoted {
      return strip_double_quotes(
        raw.exact_view(start=1, end=raw.length() - 1).to_owned(),
      )
    }
    if raw.has_prefix("'") && raw.has_suffix("'") {
      return raw.exact_view(start=1, end=raw.length() - 1).to_owned()
    }
  }
  raw
}

///|
/// Rewrite the arguments of one call. A value that is exactly `$ref` becomes
/// `key:=<json>` so the schema-aware builder receives the value itself; a value
/// that merely contains `$ref` is interpolated as text, so a reference can sit
/// inside a sentence. Raw JSON (`key:=...`) is never rewritten.
fn resolve_code_pairs(
  vars : Map[String, Json],
  pairs : Array[String],
) -> Array[String] raise McpError {
  let out : Array[String] = []
  for pair in pairs {
    let (key, raw, is_json) = split_argument(pair)
    if is_json {
      out.push(pair)
    } else {
      let text = strip_code_quotes(raw)
      if is_code_whole_ref(text) {
        let value = resolve_code_ref(vars, text)
        out.push(key + ":=" + value.stringify())
      } else if text.contains("$") {
        out.push(key + "=" + interpolate_code_value(vars, text))
      } else {
        out.push(key + "=" + text)
      }
    }
  }
  out
}

///|
/// Split `server.tool`. A code-mode script always names its server: there is
/// no ambient ad-hoc server to fall back on.
fn code_target(text : String) -> (String, String) raise McpError {
  match text.find(".") {
    Some(index) =>
      if index == 0 || index + 1 >= text.length() {
        raise fail("'" + text + "' must be <server>.<tool>")
      } else {
        (
          text.exact_view(end=index).to_owned(),
          text.exact_view(start=index + 1).to_owned(),
        )
      }
    None => raise fail("'" + text + "' must be <server>.<tool>")
  }
}

///|
/// Split `server.tool`, preferring the longest prefix that names a server the
/// script can address. A server whose name contains dots therefore stays
/// reachable, while a target whose server is unknown keeps the first-dot split
/// so the caller can report the name the user actually wrote.
fn resolve_code_target(
  target : String,
  known : Array[String],
) -> (String, String) raise McpError {
  let chars = target.to_array()
  let mut best : (String, String)? = None
  let mut i = 0
  while i < chars.length() {
    if chars[i] == '.' {
      // `to_array` counts Unicode scalars while string slicing counts UTF-16
      // code units, so a name with an astral character would split in the
      // wrong place. Rebuild the halves from the chars themselves.
      let server_name = String::from_array(chars[0:i])
      let tool_name = String::from_array(chars[i + 1:])
      if server_name.length() > 0 &&
        tool_name.length() > 0 &&
        known.contains(server_name) {
        best = Some((server_name, tool_name))
      }
    }
    i += 1
  }
  match best {
    Some(pair) => pair
    None => code_target(target)
  }
}

///|
/// Split a script line on unquoted whitespace. Unlike `--stdio` splitting, a
/// quote is kept in the token so a JSON argument such as `meta:={"k":"a b"}`
/// survives; `strip_code_quotes` removes the outer quotes of a plain value.
/// A quote that is never closed is an error: otherwise `name="a b` would be
/// sent with the quote as part of the value.
///
/// Inside a `key:=<json>` value, whitespace does not split the token while a
/// bracket is open, so the natural spelling `meta:={"a": 1}` works.
fn code_tokens(line : String) -> Array[String] raise McpError {
  let tokens : Array[String] = []
  let current = StringBuilder()
  let chars = line.to_array()
  let mut i = 0
  let mut in_quote = false
  let mut quote_char : Char = '"'
  let mut has_content = false
  let mut previous : Char = '\u{0}'
  let mut raw_json = false
  let mut raw_json_started = false
  let mut depth = 0
  while i < chars.length() {
    let c = chars[i]
    if in_quote {
      current.write_char(c)
      // Inside single quotes everything is literal, backslash included, so
      // `'C:\'` ends at the closing quote rather than swallowing it.
      if quote_char == '"' && c == '\\' && i + 1 < chars.length() {
        // An escaped quote belongs to the value and must not close it. Both
        // characters are kept so a JSON value still parses later, and brackets
        // after the escape cannot skew the depth count.
        current.write_char(chars[i + 1])
        i += 2
        continue
      }
      if c == quote_char {
        in_quote = false
      }
    } else if c == '"' || c == '\'' {
      current.write_char(c)
      in_quote = true
      quote_char = c
      has_content = true
      if raw_json {
        raw_json_started = true
      }
    } else if c == ' ' || c == '\t' {
      if raw_json && !raw_json_started {
        // `meta:= {"a": 1}` — the space between the marker and the value
        // belongs to neither side, and must not end the token.
      } else if raw_json && depth > 0 {
        current.write_char(c)
      } else if has_content {
        tokens.push(current.to_string())
        current.reset()
        has_content = false
        raw_json = false
        raw_json_started = false
        depth = 0
      }
    } else {
      current.write_char(c)
      has_content = true
      if c == '=' && previous == ':' {
        raw_json = true
        raw_json_started = false
      } else if raw_json {
        raw_json_started = true
        if c == '{' || c == '[' {
          depth += 1
        } else if (c == '}' || c == ']') && depth > 0 {
          depth -= 1
        }
      }
    }
    previous = c
    i += 1
  }
  if in_quote {
    raise fail(
      "unclosed " + quote_char.to_string() + " quote; close it to end the value",
    )
  }
  if has_content {
    tokens.push(current.to_string())
  }
  tokens
}

///|
/// Whether `text` is a plain variable name, as used before ` = `. A name starts
/// with a letter or `_`; a leading `-` or digit would read as a flag or a
/// number rather than a binding.
fn is_code_name(text : String) -> Bool {
  if text.length() == 0 {
    return false
  }
  let chars = text.to_array()
  let head = chars[0]
  if !((head >= 'a' && head <= 'z') ||
    (head >= 'A' && head <= 'Z') ||
    head == '_') {
    return false
  }
  for c in chars {
    if !is_code_var_char(c) {
      return false
    }
  }
  true
}

///|
/// Parse one non-empty, non-comment line.
fn parse_code_line(line : String) -> CodeStepKind raise McpError {
  if line == "end" {
    return End
  }
  if line == "for" || line.has_prefix("for ") || line.has_prefix("for\t") {
    let tokens = code_tokens(line)
    if tokens.length() != 4 || tokens[0] != "for" || tokens[2] != "in" {
      raise fail("write a loop as 'for name in $list' and close it with 'end'")
    }
    if !is_code_name(tokens[1]) {
      raise fail("'" + tokens[1] + "' is not a valid loop variable name")
    }
    ignore(parse_code_path(tokens[3]))
    return For(tokens[1], tokens[3])
  }
  if line.has_prefix("$") {
    ignore(parse_code_path(line))
    return Show(line)
  }
  let tokens = code_tokens(line)
  if tokens.length() == 0 {
    raise fail("empty line")
  }
  let mut binding : String? = None
  let mut start = 0
  if tokens.length() >= 2 && tokens[1] != "=" && tokens[0].contains("=") {
    raise fail(
      "write a binding as 'name = server.tool ...', with spaces around '='",
    )
  }
  if tokens.length() >= 3 && tokens[1] == "=" {
    if !is_code_name(tokens[0]) {
      raise fail("'" + tokens[0] + "' is not a valid variable name")
    }
    binding = Some(tokens[0])
    start = 2
  }
  let (server_name, tool_name) = code_target(tokens[start])
  let pairs : Array[String] = []
  let first_pair = start + 1
  for i in first_pair..<tokens.length() {
    pairs.push(tokens[i])
  }
  // Validate the arguments now, while the report can still name the line.
  for pair in pairs {
    ignore(split_argument(pair))
  }
  Call(binding, server_name, tool_name, pairs)
}

///|
/// Parse a whole script. Blank lines and lines whose first non-space character
/// is `#` are ignored; comments cannot trail a statement, because a value may
/// legitimately contain `#`.
fn parse_code_script(text : String) -> Array[CodeStep] raise McpError {
  let steps : Array[CodeStep] = []
  let mut line_number = 0
  for raw in text.split("\n") {
    line_number += 1
    let line = raw.trim().to_owned()
    if line.length() == 0 || line.has_prefix("#") {
      continue
    }
    let kind = parse_code_line(line) catch {
      error => raise fail("line \{line_number}: \{error_text(error)}")
    }
    steps.push({ line: line_number, kind, })
  }
  check_code_blocks(steps)
  steps
}

///|
/// Match every `for` with an `end`. The body of a loop is the run of lines
/// between the two, so an unclosed `for` would otherwise silently swallow the
/// rest of the script.
fn check_code_blocks(steps : Array[CodeStep]) -> Unit raise McpError {
  let open : Array[Int32] = []
  for i in 0..<steps.length() {
    match steps[i].kind {
      For(_, _) => open.push(i)
      End =>
        if open.is_empty() {
          raise fail("line \{steps[i].line}: 'end' without a 'for' to close")
        } else {
          ignore(open.pop())
        }
      _ => ()
    }
  }
  match open.pop() {
    Some(index) =>
      raise fail(
        "line \{steps[index].line}: this 'for' is never closed; add 'end'",
      )
    None => ()
  }
}

///|
/// The value a call contributes to the script: structured content first, then
/// a single JSON text block, then the joined text, then the non-text blocks
/// (images, resources, resource links) as JSON so they are not lost.
fn code_result_value(result : CallResult) -> Json {
  match result.structured {
    Some(value) => value
    None => {
      let texts : Array[String] = []
      let blocks : Array[Json] = []
      for block in result.content {
        match block {
          Text(text) => texts.push(text)
          _ => blocks.push(content_to_json(block))
        }
      }
      if blocks.length() > 0 {
        // Something other than text is in the result (an image, a resource).
        // Returning only the text would drop it, so hand back every block.
        let all : Array[Json] = []
        for block in result.content {
          all.push(content_to_json(block))
        }
        Json::array(all)
      } else if texts.length() == 1 {
        @json.parse(texts[0]) catch {
          _ => Json::string(texts[0])
        }
      } else if texts.length() > 1 {
        Json::string(texts.join("\n"))
      } else {
        Json::null()
      }
    }
  }
}

///|
/// What a script prints: bare text for strings, JSON for everything else.
fn render_code_value(value : Json) -> String {
  match value {
    String(text) => text
    _ => value.stringify()
  }
}

///|
/// The configured server names, in configuration order.
fn server_name_list(servers : Array[Server]) -> Array[String] {
  let names : Array[String] = []
  for server in servers {
    names.push(server.name)
  }
  names
}

///|
/// The servers a script touches, in first-use order. Every target is checked
/// against the configured set before anything is started.
fn code_servers(
  steps : Array[CodeStep],
  servers : Array[Server],
) -> Array[Server] raise McpError {
  let used : Array[Server] = []
  let names = server_name_list(servers)
  for step in steps {
    match step.kind {
      Call(_, server_name, tool_name, _) => {
        // The parser splits at the first dot; resolve the joined target again
        // so a server whose name contains dots reaches the right entry.
        let (resolved, _) = resolve_code_target(
          server_name + "." + tool_name,
          names,
        ) catch {
          error => raise fail("line \{step.line}: \{error_text(error)}")
        }
        match find_server(servers, resolved) {
          Some(server) => {
            let mut seen = false
            for existing in used {
              if existing.name == server.name {
                seen = true
              }
            }
            if !seen {
              used.push(server)
            }
          }
          None =>
            raise fail(
              "line \{step.line}: no server named '" +
              server_name +
              "'" +
              available_names(servers),
            )
        }
      }
      Show(_) | For(_, _) | End => ()
    }
  }
  used
}

///|
/// The index of the `end` that closes the `for` at `index`. The parser has
/// already checked that every `for` has one, so the scan always finds it.
fn code_block_end(steps : Array[CodeStep], index : Int32) -> Int32 {
  let mut depth = 0
  let mut i = index
  while i < steps.length() {
    match steps[i].kind {
      For(_, _) => depth += 1
      End => {
        depth -= 1
        if depth == 0 {
          return i
        }
      }
      _ => ()
    }
    i += 1
  }
  steps.length()
}

///|
/// Open a session for each server the script uses, then run the steps. The
/// sessions stay alive for the whole script, so a server sees one initialized
/// conversation instead of one per line.
async fn with_code_sessions(
  servers : Array[Server],
  index : Int32,
  timeout_ms : Int32,
  sessions : Map[String, Session],
  f : async (Map[String, Session]) -> Unit raise Error,
) -> Unit raise Error {
  if index >= servers.length() {
    f(sessions)
    return
  }
  let server = servers[index]
  with_server(server, timeout_ms, session => {
    sessions[server.name] = session
    with_code_sessions(servers, index + 1, timeout_ms, sessions, f)
  })
}

///|
/// Run the steps in order. `last_result` has one slot: the value of the most
/// recent call, which is what a script prints when it ends in a call.
async fn run_code_steps(
  steps : Array[CodeStep],
  servers : Array[Server],
  sessions : Map[String, Session],
  tools_cache : Map[String, Array[Tool]],
  vars : Map[String, Json],
  opts : Options,
  daemon : DaemonLocator?,
  last_result : Array[Json?],
  prints : Array[Json],
) -> Unit raise Error {
  run_code_range(
    steps,
    0,
    steps.length(),
    servers,
    sessions,
    tools_cache,
    vars,
    opts,
    daemon,
    last_result,
    prints,
  )
}

///|
/// Run `steps[start..<stop]`. A `for` runs its body once per item of an array,
/// with the loop variable bound and then restored, so a script can fan one call
/// out over a list without leaking the loop variable into `--json` bindings.
async fn run_code_range(
  steps : Array[CodeStep],
  start : Int32,
  stop : Int32,
  servers : Array[Server],
  sessions : Map[String, Session],
  tools_cache : Map[String, Array[Tool]],
  vars : Map[String, Json],
  opts : Options,
  daemon : DaemonLocator?,
  last_result : Array[Json?],
  prints : Array[Json],
) -> Unit raise Error {
  let mut i = start
  while i < stop {
    let step = steps[i]
    if step.kind is For(name, reference) {
      let value = resolve_code_ref(vars, reference) catch {
        error => raise fail("line \{step.line}: \{error_text(error)}")
      }
      let items = match value {
        Array(items) => items
        _ =>
          raise fail(
            "line \{step.line}: 'for' needs an array, and '" +
            reference +
            "' is " +
            value.stringify() +
            "",
          )
      }
      let block_end = code_block_end(steps, i)
      let saved = vars.get(name)
      for item in items {
        vars[name] = item
        run_code_range(
          steps,
          i + 1,
          block_end,
          servers,
          sessions,
          tools_cache,
          vars,
          opts,
          daemon,
          last_result,
          prints,
        )
      }
      match saved {
        Some(value) => vars[name] = value
        None => vars.remove(name)
      }
      i = block_end + 1
      continue
    }
    match step.kind {
      For(_, _) | End => ()
      Show(reference) => {
        let value = resolve_code_ref(vars, reference) catch {
          error => raise fail("line \{step.line}: \{error_text(error)}")
        }
        prints.push(value)
        if !opts.json {
          print_line(render_code_value(value))
        }
      }
      Call(binding, server_name, tool_name, pairs) => {
        let (resolved_server, resolved_tool) = resolve_code_target(
          server_name + "." + tool_name,
          server_name_list(servers),
        ) catch {
          error => raise fail("line \{step.line}: \{error_text(error)}")
        }
        let server = match find_server(servers, resolved_server) {
          Some(server) => server
          None =>
            raise fail(
              "line \{step.line}: no server named '" +
              resolved_server +
              "'" +
              available_names(servers),
            )
        }
        let resolved = resolve_code_pairs(vars, pairs) catch {
          error => raise fail("line \{step.line}: \{error_text(error)}")
        }
        let tool = code_find_tool(
          server, resolved_tool, sessions, tools_cache, daemon, opts,
        ) catch {
          error => raise fail("line \{step.line}: \{error_text(error)}")
        }
        let arguments = build_arguments(resolved, tool.input_schema) catch {
          error => raise fail("line \{step.line}: \{error_text(error)}")
        }
        let value = code_call_tool(
          server, resolved_tool, arguments, sessions, daemon, opts,
        ) catch {
          error => raise fail("line \{step.line}: \{error_text(error)}")
        }
        match binding {
          Some(name) => vars[name] = value
          None => ()
        }
        last_result[0] = Some(value)
      }
    }
    i += 1
  }
}

///|
/// Find a tool on an open session, listing the server's tools once and caching
/// them. Shared by the line DSL and JavaScript mode, so both report the same
/// failures; callers add their own context (a line number, or a target name).
async fn code_find_tool(
  server : Server,
  tool_name : String,
  sessions : Map[String, Session],
  tools_cache : Map[String, Array[Tool]],
  daemon : DaemonLocator?,
  opts : Options,
) -> Tool raise Error {
  let tools = match tools_cache.get(server.name) {
    Some(tools) => tools
    None => {
      let tools = match daemon {
        Some(locator) =>
          parse_tools(
            daemon_request(
              locator,
              daemon_work("list", server, opts),
              opts.timeout_ms,
            ),
          ) catch {
            error =>
              raise fail(
                "cannot list tools of '" +
                server.name +
                "': " +
                error_text(error),
              )
          }
        None =>
          match sessions.get(server.name) {
            Some(session) =>
              session.list_tools(opts.timeout_ms) catch {
                error =>
                  raise fail(
                    "cannot list tools of '" +
                    server.name +
                    "': " +
                    error_text(error),
                  )
              }
            None => raise fail("no session for server '" + server.name + "'")
          }
      }
      tools_cache[server.name] = tools
      tools
    }
  }
  match find_tool(tools, tool_name) {
    Some(tool) => tool
    None =>
      raise fail(
        "'" +
        server.name +
        "' has no tool named '" +
        tool_name +
        "'" +
        available_tools(tools),
      )
  }
}

///|
/// Call an already-resolved tool and unwrap its result.
async fn code_call_tool(
  server : Server,
  tool_name : String,
  arguments : Json,
  sessions : Map[String, Session],
  daemon : DaemonLocator?,
  opts : Options,
) -> Json raise Error {
  let result = match daemon {
    Some(locator) =>
      code_daemon_call(locator, server, tool_name, arguments, opts)
    None => {
      let session = match sessions.get(server.name) {
        Some(session) => session
        None => raise fail("no session for server '" + server.name + "'")
      }
      let result = session.call_tool(tool_name, arguments, opts.timeout_ms) catch {
        error =>
          raise fail(
            server.name + "." + tool_name + " failed: " + error_text(error),
          )
      }
      if result.is_error {
        raise fail(
          server.name +
          "." +
          tool_name +
          " reported an error: " +
          render_call_result(result),
        )
      }
      code_result_value(result)
    }
  }
  result
}

///|
/// Run one code-mode call through the warm daemon. The arguments are already
/// coerced JSON, so they are sent as-is rather than rebuilt from strings.
async fn code_daemon_call(
  locator : DaemonLocator,
  server : Server,
  tool_name : String,
  arguments : Json,
  opts : Options,
) -> Json raise Error {
  let request = daemon_work("call", server, opts)
  guard request is Object(fields) else { raise fail("invalid daemon request") }
  fields["tool"] = Json::string(tool_name)
  fields["arguments"] = arguments
  let raw = daemon_request(locator, request, opts.timeout_ms)
  let result = parse_call_result(raw)
  if result.is_error {
    raise fail(
      server.name +
      "." +
      tool_name +
      " reported an error: " +
      render_call_result(result),
    )
  }
  code_result_value(result)
}

///|
/// Answer one queued JavaScript call. The arguments already are JSON, so they
/// are passed through as-is rather than coerced against the tool's schema.
async fn code_js_call(
  server : Server,
  tool_name : String,
  pairs : Array[(String, Json)],
  sessions : Map[String, Session],
  tools_cache : Map[String, Array[Tool]],
  opts : Options,
) -> Json raise Error {
  ignore(code_find_tool(server, tool_name, sessions, tools_cache, None, opts))
  let fields : Map[String, Json] = Map([])
  for pair in pairs {
    fields[pair.0] = pair.1
  }
  code_call_tool(server, tool_name, Json::object(fields), sessions, None, opts)
}

///|
/// The JSON Schema type of a property, as a TypeScript type.
fn code_ts_type(schema : Json) -> String {
  match schema_type(schema) {
    "string" => "string"
    "integer" | "number" => "number"
    "boolean" => "boolean"
    "array" => "Json[]"
    "object" => "Record<string, Json>"
    _ => "Json"
  }
}

///|
/// Quote a string for a TypeScript literal, escaping quotes, backslashes and
/// line breaks. Server and tool names are remote input and must never be able
/// to close the string or start a new statement in generated code.
fn code_ts_quoted(text : String) -> String {
  let out = StringBuilder()
  out.write_char('"')
  for c in text.to_array() {
    if c == '"' || c == '\\' {
      out.write_char('\\')
      out.write_char(c)
    } else if c == '\n' {
      out.write_string("\\n")
    } else if c == '\r' {
      out.write_string("\\r")
    } else if c == '\t' {
      out.write_string("\\t")
    } else if c == '\u{2028}' {
      out.write_string("\\u2028")
    } else if c == '\u{2029}' {
      out.write_string("\\u2029")
    } else if c.to_int() < 0x20 || c.to_int() == 0x7F {
      // Drop other control characters: names do not need them and a raw one
      // would end the generated line.
      continue
    } else {
      out.write_char(c)
    }
  }
  out.write_char('"')
  out.to_string()
}

///|
/// Keep a server-controlled comment line inside the generated JSDoc block.
fn code_ts_doc_line(line : String) -> String {
  let chars = line.to_array()
  let out = StringBuilder()
  let mut i = 0
  while i < chars.length() {
    if chars[i] == '*' && i + 1 < chars.length() && chars[i + 1] == '/' {
      out.write_string("*\\/")
      i += 2
    } else if chars[i] == '\n' ||
      chars[i] == '\r' ||
      chars[i] == '\u{2028}' ||
      chars[i] == '\u{2029}' {
      out.write_char(' ')
      i += 1
    } else if chars[i].to_int() < 0x20 && chars[i] != '\t' {
      i += 1
    } else {
      out.write_char(chars[i])
      i += 1
    }
  }
  out.to_string()
}

///|
/// Keep a server-controlled error message on one `//` line.
fn code_ts_comment(text : String) -> String {
  let out = StringBuilder()
  for c in text.to_array() {
    if c == '\n' || c == '\r' || c == '\u{2028}' || c == '\u{2029}' {
      out.write_char(' ')
    } else if c.to_int() < 0x20 && c != '\t' {
      continue
    } else {
      out.write_char(c)
    }
  }
  out.to_string()
}

///|
/// A property name as a TypeScript type-literal key. Schema property names are
/// arbitrary strings, so a name that is not a plain identifier is quoted.
fn code_ts_property_name(name : String) -> String {
  let chars = name.to_array()
  let mut plain = chars.length() > 0
  for i in 0..<chars.length() {
    let c = chars[i]
    let ok = (c >= 'a' && c <= 'z') ||
      (c >= 'A' && c <= 'Z') ||
      (c >= '0' && c <= '9') ||
      c == '_' ||
      c == '$'
    if !ok || (i == 0 && c >= '0' && c <= '9') {
      plain = false
      break
    }
  }
  if plain {
    return name
  }
  code_ts_quoted(name)
}

///|
/// A tool's arguments as a TypeScript object type, with optional properties
/// marked `?`. Sorted for stable output.
fn code_ts_params(schema : Json) -> String {
  let properties = schema_properties(schema)
  if properties.is_empty() {
    return "{}"
  }
  let required = required_names(schema)
  let names = Array::from_iter(properties.keys())
  names.sort_by((a, b) => a.lexical_compare(b))
  let parts : Array[String] = []
  for name in names {
    let optional = !required.contains(name)
    let type_name = code_ts_type(properties.get(name).unwrap_or(Json::null()))
    parts.push(
      code_ts_property_name(name) +
      (if optional { "?" } else { "" }) +
      ": " +
      type_name,
    )
  }
  "{ " + parts.join("; ") + " }"
}

///|
/// The generated API: one TypeScript interface entry per tool, plus the docs
/// mcpbox already renders. This is the piece a Code Mode agent loads instead
/// of every tool's JSON schema.
fn render_code_api(reports : Array[ServerReport]) -> String {
  let out = StringBuilder()
  out.write_string(
    "// mcpbox " +
    version +
    " code mode API — call each entry as `<server>.<tool>`.\n",
  )
  out.write_string(
    "// Script:    mcpbox code <file>   or   mcpbox code -e '<script>'\n",
  )
  out.write_string(
    "// Statement: value = server.tool key=value ...   (reference with $value)\n",
  )
  out.write_string(
    "// JavaScript: mcpbox code --js <file>" +
    " — await call(\"server.tool\", {...})\n",
  )
  out.write_string("// One-shot:  mcpbox call <server>.<tool> key=value ...\n")
  out.write_string("\n")
  out.write_string(
    "type Json = null | boolean | number | string | Json[] | { [key: string]: Json };\n",
  )
  out.write_string("\n")
  out.write_string("interface McpboxCodeApi {\n")
  let servers : Array[ServerReport] = []
  for report in reports {
    servers.push(report)
  }
  servers.sort_by((a, b) => a.server.name.lexical_compare(b.server.name))
  for report in servers {
    match report.error {
      Some(message) =>
        out.write_string(
          "  // " +
          code_ts_comment(report.server.name + ": unavailable — " + message) +
          "\n",
        )
      None => ()
    }
    let tools = report.tools.copy()
    tools.sort_by((a, b) => a.name.lexical_compare(b.name))
    for tool in tools {
      let doc = render_tool_doc(tool, "  ")
      for i in 0..<doc.length() {
        // The last line closes the comment; escape server-controlled `*/`
        // only inside the body.
        let line = if i + 1 == doc.length() {
          doc[i]
        } else {
          code_ts_doc_line(doc[i])
        }
        out.write_string(line + "\n")
      }
      out.write_string(
        "  " +
        code_ts_quoted(report.server.name + "." + tool.name) +
        "(args: " +
        code_ts_params(tool.input_schema) +
        "): Promise<Json>;\n",
      )
    }
  }
  out.write_string("}\n")
  out.write_string(
    "\ndeclare function call(tool: string, args?: Json): Promise<Json>;\n",
  )
  out.to_string()
}

///|
/// `mcpbox code --types [server ...]`: print the typed tool API.
async fn cmd_code_types(
  opts : Options,
  servers : Array[Server],
) -> Unit raise Error {
  let selected : Array[Server] = []
  if opts.positional.length() == 0 {
    for server in servers {
      selected.push(server)
    }
  } else {
    for name in opts.positional {
      match find_server(servers, name) {
        Some(server) => selected.push(server)
        None =>
          raise fail(
            "no server named '" + name + "'" + available_names(servers),
          )
      }
    }
  }
  if selected.length() == 0 {
    raise fail("no MCP servers configured")
  }
  let daemon = daemon_for_command(opts)
  let tasks : Array[async () -> ServerReport] = []
  for server in selected {
    tasks.push(() => fetch_server(server, opts, daemon))
  }
  let reports = @async.all(tasks)
  print_line(render_code_api(reports))
}

///|
/// Read the script from a file, or from standard input for `-`.
async fn read_code_script(path : String) -> String raise Error {
  let data = if path == "-" {
    @io.Reader::read_all(@stdio.stdin)
  } else {
    @fs.read_file(path) catch {
      error => raise fail("cannot read '" + path + "': " + error_text(error))
    }
  }
  let text = data.text() catch {
    error =>
      raise fail("'" + path + "' is not valid UTF-8: " + error_text(error))
  }
  strip_bom(text)
}

///|
/// Drop a UTF-8 BOM from the start of a script. Editors on some platforms add
/// one, and it is not part of the source: without this the first line would
/// start with an invisible character.
fn strip_bom(text : String) -> String {
  if text.has_prefix("\u{FEFF}") {
    text.exact_view(start=1).to_owned()
  } else {
    text
  }
}

///|
/// `mcpbox code [--types] [file|-]` and `mcpbox code -e '<script>'`.
async fn cmd_code(args : Array[String]) -> Unit raise Error {
  let opts = parse_options(args)
  if opts.help {
    print_line(code_help_text())
    return
  }
  let servers = resolve_servers(opts)
  if opts.types {
    if opts.code_source is Some(_) {
      raise fail("--types prints the API; it does not run code, so drop -e")
    }
    return cmd_code_types(opts, servers)
  }
  let script = match opts.code_source {
    Some(text) => text
    None => {
      if opts.positional.length() == 0 {
        print_line(code_help_text())
        return
      }
      if opts.positional.length() > 1 {
        raise fail(
          "code reads one script; unexpected argument '" +
          opts.positional[1] +
          "'",
        )
      }
      read_code_script(opts.positional[0])
    }
  }
  let daemon = if opts.background {
    if adhoc_server(opts) is Some(_) {
      raise fail(
        "background mode cannot keep an ad-hoc server; configure it or drop -b",
      )
    }
    daemon_for_command(opts)
  } else {
    None
  }
  if opts.js {
    return cmd_code_js(opts, script, servers, daemon)
  }
  let steps = parse_code_script(script)
  if steps.length() == 0 {
    raise fail("the code-mode script has no steps")
  }
  let used = code_servers(steps, servers)
  let sessions : Map[String, Session] = Map([])
  let tools_cache : Map[String, Array[Tool]] = Map([])
  let vars : Map[String, Json] = Map([])
  let last_result : Array[Json?] = [None]
  let prints : Array[Json] = []
  startup_progress(opts, "running a code-mode script…")
  match daemon {
    Some(_) =>
      run_code_steps(
        steps, used, sessions, tools_cache, vars, opts, daemon, last_result, prints,
      )
    None =>
      with_code_sessions(used, 0, opts.timeout_ms, sessions, sessions => {
        run_code_steps(
          steps,
          used,
          sessions,
          tools_cache,
          vars,
          opts,
          None,
          last_result,
          prints,
        )
      })
  }
  if opts.json {
    let result = match last_result[0] {
      Some(value) => value
      None => Json::null()
    }
    let fields : Map[String, Json] = {
      "result": result,
      "prints": Json::array(prints),
      "bindings": Json::object(vars),
    }
    print_line(Json::object(fields).stringify(indent=2))
  } else {
    // A script that ends with `end` still finished with a call whose result
    // the user wants to see. A trailing `$name` already printed its own value,
    // so the call result is not repeated.
    match steps[steps.length() - 1].kind {
      Show(_) => ()
      Call(_, _, _, _) | For(_, _) | End =>
        match last_result[0] {
          Some(value) => print_line(render_code_value(value))
          None => ()
        }
    }
  }
}

///|
/// The `mcpbox code --help` text.
fn code_help_text() -> String {
  let out = StringBuilder()
  out.write_string("mcpbox code — compose MCP tools in one script\n")
  out.write_string("\n")
  out.write_string("Usage: mcpbox code [options] [file|-]\n")
  out.write_string("       mcpbox code -e '<script>'\n")
  out.write_string("       mcpbox code --types [server ...]\n")
  out.write_string("       mcpbox code --js [file|-]\n")
  out.write_string("\n")
  out.write_string("Statements, one per line:\n")
  out.write_string(
    "  name = server.tool key=value ...   call and bind the unwrapped result\n",
  )
  out.write_string(
    "  server.tool key=value ...          call without binding\n",
  )
  out.write_string("  $name, $name.field, $name[0].f     print a value\n")
  out.write_string(
    "  for name in $list ... end          repeat the lines for each item\n",
  )
  out.write_string("  # ...                              comment\n")
  out.write_string("\n")
  out.write_string("Arguments:\n")
  out.write_string(
    "  key=$name.path    use an earlier result (whole value) as the argument\n",
  )
  out.write_string(
    "  key=\"a $name b\"   interpolate a reference inside a value; $$ writes $\n",
  )
  out.write_string(
    "  key:=<json>       raw JSON; spaces are fine (meta:={\"a\": 1})\n",
  )
  out.write_string(
    "  Values without $ are coerced through the tool schema, so count=5 is a\n",
  )
  out.write_string("  number and tags=a,b an array.\n")
  out.write_string("\n")
  out.write_string("Output:\n")
  out.write_string(
    "  The last call's unwrapped result is printed. A `$name` line prints\n",
  )
  out.write_string(
    "  where it appears, once per loop iteration. --json prints\n",
  )
  out.write_string("  {\"result\", \"prints\", \"bindings\"} instead.\n")
  out.write_string(
    "  Unwrapping: structuredContent, else one JSON text block, else text,\n",
  )
  out.write_string(
    "  else, when images or resources are present, all blocks as a JSON array.\n",
  )
  out.write_string("\n")
  out.write_string("JavaScript mode (--js):\n")
  out.write_string(
    "  await call(\"server.tool\", { ... })  calls a tool, resolves to its\n",
  )
  out.write_string(
    "                                  unwrapped result as JSON\n",
  )
  out.write_string(
    "  console.log(...)                prints a line as it happens\n",
  )
  out.write_string(
    "  return value                    prints the value at the end\n",
  )
  out.write_string(
    "  A failed call rejects, so try/catch sees it. Without -b every\n",
  )
  out.write_string(
    "  configured server is started up front; with -b the daemon starts each\n",
  )
  out.write_string("  server on first use.\n")
  out.write_string("\n")
  out.write_string("Options:\n")
  out.write_string("  -e, --code <script>    inline script instead of a file\n")
  out.write_string(
    "  --types                print the TypeScript API of the tools and exit\n",
  )
  out.write_string(
    "  --js                   run the script as JavaScript instead of the DSL\n",
  )
  out.write_string(
    "  -b, --background       use the keep-alive service instead of one-shot sessions\n",
  )
  out.write_string("  -q, --quiet            hide the startup line on stderr\n")
  out.write_string(
    "  --timeout <seconds>    per-request timeout (default 30)\n",
  )
  out.write_string(
    "  --http-url, --sse-url, --stdio   run against an ad-hoc server\n",
  )
  out.write_string("\n")
  out.write_string("Example:\n")
  out.write_string("  mcpbox code -e '\n")
  out.write_string(
    "    found = context7.resolve-library-id query=\"react hooks\" libraryName=react\n",
  )
  out.write_string("    $found\n")
  out.write_string(
    "    docs = context7.query-docs libraryId=/facebook/react query=\"useEffect\"\n",
  )
  out.write_string("    $docs\n")
  out.write_string("  '\n")
  out.to_string()
}
