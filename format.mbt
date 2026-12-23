///|
/// Output rendering: compact tool signatures for humans and stable JSON for
/// scripts. Nothing here does I/O, which keeps it easy to test.

///|
/// The JSON Schema type of a property, rendered for a signature.
pub fn schema_type(schema : Json) -> String {
  match schema {
    Object(obj) =>
      match obj.get("type") {
        Some(String(name)) => name
        Some(Array(types)) => {
          let parts : Array[String] = []
          for item in types {
            match item {
              String(name) => parts.push(name)
              _ => ()
            }
          }
          if parts.length() == 0 {
            "any"
          } else {
            parts.join(" | ")
          }
        }
        _ =>
          match obj.get("enum") {
            Some(Array(_)) => "enum"
            _ => "any"
          }
      }
    _ => "any"
  }
}

///|
/// The `required` list of a tool schema.
fn required_names(schema : Json) -> Array[String] {
  let out : Array[String] = []
  match schema {
    Object(obj) =>
      match obj.get("required") {
        Some(Array(items)) =>
          for item in items {
            match item {
              String(name) => out.push(name)
              _ => ()
            }
          }
        _ => ()
      }
    _ => ()
  }
  out
}

///|
/// The `properties` map of a tool schema, if any.
pub fn schema_properties(schema : Json) -> Map[String, Json] {
  match schema {
    Object(obj) =>
      match obj.get("properties") {
        Some(Object(props)) => props
        _ => Map([])
      }
    _ => Map([])
  }
}

///|
/// Render a tool's parameters as `name: type, optional?: type`, with the names
/// sorted so the output is stable across runs.
pub fn render_params(schema : Json) -> String {
  let properties = schema_properties(schema)
  if properties.is_empty() {
    return ""
  }
  let required = required_names(schema)
  // `String::compare` orders by length first, which makes a parameter list
  // look arbitrary; lexical order is what a reader expects.
  let names = Array::from_iter(properties.keys())
  names.sort_by((a, b) => a.lexical_compare(b))
  let parts : Array[String] = []
  for name in names {
    let optional = !required.contains(name)
    let type_name = schema_type(properties.get(name).unwrap_or(Json::null()))
    parts.push(name + (if optional { "?" } else { "" }) + ": " + type_name)
  }
  parts.join(", ")
}

///|
/// A one-line signature for a tool: `name(params)`.
pub fn render_tool_signature(tool : Tool) -> String {
  "\{tool.name}(\{render_params(tool.input_schema)})"
}

///|
/// Whether a word can be pasted into a shell without quoting. Everything the
/// shell would treat specially (`{`, `"`, `$`, spaces) has to be quoted, or the
/// example is not actually runnable.
fn shell_safe_arg(text : String) -> Bool {
  if text.length() == 0 {
    return false
  }
  for c in text.to_array() {
    match c {
      'a'..<='z'
      | 'A'..<='Z'
      | '0'..<='9'
      | '_'
      | '-'
      | '.'
      | '/'
      | ':'
      | '@'
      | '%'
      | '+'
      | ','
      | '=' => ()
      _ => return false
    }
  }
  true
}

///|
/// Quote a word for a POSIX shell when it cannot be pasted bare.
fn shell_quote_arg(text : String) -> String {
  if shell_safe_arg(text) {
    text
  } else {
    "'" + text.replace(old="'", new="'\\''") + "'"
  }
}

///|
/// A sample value for a required parameter.
///
/// The schema usually has an opinion (`enum`, `examples`, `default`) and that
/// wins; otherwise the type decides, and the parameter name breaks ties
/// between strings so ids and urls look like what they are.
fn example_value(schema : Json, name : String) -> Json {
  let obj = match schema {
    Object(obj) => obj
    _ => Map([])
  }
  match obj.get("enum") {
    Some(Array(items)) => if items.length() > 0 { return items[0] }
    _ => ()
  }
  match obj.get("examples") {
    Some(Array(items)) => if items.length() > 0 { return items[0] }
    _ => ()
  }
  match obj.get("default") {
    Some(value) => return value
    None => ()
  }
  match schema_type(schema) {
    "boolean" => Json::boolean(true)
    "integer" | "number" => Json::number(1.0, repr="1")
    "array" => {
      let item_type = match obj.get("items") {
        Some(items) => schema_type(items)
        None => "string"
      }
      let sample = match item_type {
        "boolean" => Json::boolean(true)
        "integer" | "number" => Json::number(1.0, repr="1")
        "object" => Json::object({ "key": Json::string("value") })
        _ => Json::string("value1")
      }
      Json::array([sample])
    }
    "object" => Json::object({ "key": Json::string("value") })
    _ => {
      let lower = name.to_lower()
      if lower.contains("id") {
        Json::string("example-id")
      } else if lower.contains("url") {
        Json::string("https://example.com")
      } else {
        Json::string("value")
      }
    }
  }
}

///|
/// One runnable example for a tool: `mcpbox call server.tool key=value`.
///
/// Only required parameters take part. Optional ones would bury the point, and
/// a command that is too long to read is worse than no example at all.
pub fn render_tool_example(
  server_name : String,
  tool : Tool,
  flags~ : String = "",
) -> String {
  let properties = schema_properties(tool.input_schema)
  let required = required_names(tool.input_schema)
  let parts : Array[String] = []
  for name in required {
    let schema = properties.get(name).unwrap_or(Json::null())
    match example_value(schema, name) {
      String(text) => parts.push(name + "=" + shell_quote_arg(text))
      // Anything else is written in the `:=` JSON form, which keeps its
      // expression verbatim instead of depending on coercion.
      value => parts.push(shell_quote_arg(name + ":=" + value.stringify()))
    }
  }
  let command = "mcpbox call \{server_name}.\{tool.name}"
  let with_flags = if flags.length() > 0 {
    command + " " + flags
  } else {
    command
  }
  if parts.length() == 0 {
    with_flags
  } else {
    with_flags + " " + parts.join(" ")
  }
}

///|
/// Target width of a tool doc comment, including indentation and markers.
/// An unbroken word may exceed this width.
const DOC_WIDTH : Int32 = 80

///|
/// Split `text` into words, treating any run of whitespace as one separator.
fn doc_words(text : String) -> Array[String] {
  let cleaned = StringBuilder()
  for c in text.to_array() {
    if c == ' ' || c == '\t' || c == '\r' || c == '\n' {
      cleaned.write_char(' ')
    } else {
      cleaned.write_char(c)
    }
  }
  let out : Array[String] = []
  for raw in cleaned.to_string().split(" ") {
    let word = raw.to_owned()
    if word.length() > 0 {
      out.push(word)
    }
  }
  out
}

///|
/// Greedily wrap `text` into lines of at most `width` characters.
fn wrap_doc(text : String, width : Int32) -> Array[String] {
  let lines : Array[String] = []
  let current = StringBuilder()
  let mut empty = true
  for word in doc_words(text) {
    if empty {
      current.write_string(word)
      empty = false
    } else if current.to_string().length() + 1 + word.length() <= width {
      current.write_string(" ")
      current.write_string(word)
    } else {
      lines.push(current.to_string())
      current.reset()
      current.write_string(word)
    }
  }
  if !empty {
    lines.push(current.to_string())
  }
  lines
}

///|
/// The `description` of a schema node, if it has one.
pub fn schema_description(schema : Json) -> String {
  match schema {
    Object(obj) =>
      match obj.get("description") {
        Some(String(text)) => text
        _ => ""
      }
    _ => ""
  }
}

///|
/// A JSON value as a short bare word: strings lose their quotes.
fn bare_value(value : Json) -> String {
  match value {
    String(text) => text
    _ => value.stringify()
  }
}

///|
/// The allowed values of an `enum` schema, comma separated.
pub fn schema_choices(schema : Json) -> String {
  match schema {
    Object(obj) =>
      match obj.get("enum") {
        Some(Array(items)) => {
          let parts : Array[String] = []
          for item in items {
            parts.push(bare_value(item))
          }
          parts.join(", ")
        }
        _ => ""
      }
    _ => ""
  }
}

///|
/// The prose attached to a parameter: its description, then the choices and
/// default so a caller can see the whole contract of the argument.
fn param_doc(schema : Json) -> String {
  let parts : Array[String] = []
  let description = schema_description(schema).trim().to_owned()
  if description.length() > 0 {
    parts.push(description)
  }
  let choices = schema_choices(schema)
  if choices.length() > 0 {
    parts.push("choices: " + choices)
  }
  match schema {
    Object(obj) =>
      match obj.get("default") {
        Some(value) => parts.push("default: " + bare_value(value))
        None => ()
      }
    _ => ()
  }
  parts.join("; ")
}

///|
/// A JSDoc-style comment for a tool: the description, then one `@param` line
/// per documented argument. This is the shape a TypeScript MCP client shows,
/// and it turns a bare signature into something a reader can act on. Tools
/// with nothing to say render no lines at all.
pub fn render_tool_doc(tool : Tool, indent : String) -> Array[String] {
  let lines : Array[String] = []
  let description = tool.description.trim().to_owned()
  let properties = schema_properties(tool.input_schema)
  let required = required_names(tool.input_schema)
  let names = Array::from_iter(properties.keys())
  names.sort_by((a, b) => a.lexical_compare(b))
  let documented : Array[String] = []
  let texts : Array[String] = []
  for name in names {
    let text = param_doc(properties.get(name).unwrap_or(Json::null()))
    if text.length() > 0 {
      documented.push(name)
      texts.push(text)
    }
  }
  if description.length() == 0 && documented.length() == 0 {
    return lines
  }
  let available = DOC_WIDTH - indent.length() - 3
  let width = if available > 0 { available } else { 1 }
  lines.push(indent + "/**")
  for line in wrap_doc(description, width) {
    lines.push(indent + " * " + line)
  }
  if description.length() > 0 && documented.length() > 0 {
    lines.push(indent + " *")
  }
  for i in 0..<documented.length() {
    let label = "@param " +
      documented[i] +
      (if required.contains(documented[i]) { "" } else { "?" })
    let pad = " ".repeat(label.length() + 1)
    let mut first = true
    for line in wrap_doc(texts[i], width - label.length() - 1) {
      if first {
        lines.push(indent + " * " + label + " " + line)
        first = false
      } else {
        lines.push(indent + " * " + pad + line)
      }
    }
  }
  lines.push(indent + " */")
  lines
}

///|
/// A server's `instructions` clipped to one readable line, or no lines when it
/// sent none.
pub fn render_instructions(text : String, indent : String) -> Array[String] {
  let normalized = doc_words(text).join(" ")
  if normalized.length() == 0 {
    return []
  }
  let chars = normalized.to_array()
  let clipped = if chars.length() > 500 {
    let out = StringBuilder()
    for i in 0..<499 {
      out.write_char(chars[i])
    }
    out.write_string("… (truncated)")
    out.to_string()
  } else {
    normalized
  }
  [indent + "Instructions: " + clipped]
}

///|
/// The first line of a description, so a table stays one line per tool.
pub fn first_line(text : String) -> String {
  match text.split_once("\n") {
    Some((line, _)) => line.trim().to_owned()
    None => text.trim().to_owned()
  }
}

///|
/// Strip C0/C1 control characters from text that goes to a terminal, keeping
/// newlines and tabs. A malicious server can otherwise use ANSI escapes to
/// rewrite the screen or OSC 52 to put text on the clipboard. Only used when
/// stdout/stderr is a terminal: pipes get the bytes unchanged, and `--json`
/// already escapes control characters.
pub fn sanitize_for_terminal(text : String) -> String {
  let out = StringBuilder(capacity=text.length().to_int())
  for c in text.to_array() {
    let code = c.to_int()
    if code == 0x0A || code == 0x09 {
      out.write_char(c)
    } else if code < 0x20 || (code >= 0x7F && code <= 0x9F) {
      continue
    } else {
      out.write_char(c)
    }
  }
  out.to_string()
}

///|
/// A short transport label, e.g. `http` or `stdio`.
pub fn transport_label(server : Server) -> String {
  match server.kind {
    Stdio(_) => "stdio"
    Http(_) => "http"
    Sse(_) => "sse"
  }
}

///|
/// Whether an argument name looks like it carries a credential.
fn secret_like(arg : String) -> Bool {
  let lower = arg.to_lower()
  lower.contains("token") ||
  lower.contains("secret") ||
  lower.contains("password") ||
  lower.contains("api-key") ||
  lower.contains("apikey") ||
  lower.contains("api_key") ||
  lower.contains("access-key") ||
  lower.contains("access_key") ||
  lower.contains("private-key") ||
  lower.contains("private_key")
}

///|
/// A stdio command line with credential-looking arguments hidden. A listing is
/// routinely pasted into an issue or an agent transcript, so `--token abc`
/// must not travel with it. `--token=abc` keeps the flag and hides the value.
fn redact_stdio_args(args : Array[String]) -> Array[String] {
  let out : Array[String] = []
  let mut redact_next = false
  for arg in args {
    if redact_next {
      out.push("<redacted>")
      redact_next = false
      continue
    }
    if secret_like(arg) {
      match arg.split_once("=") {
        Some((flag, _)) => out.push(flag.to_owned() + "=<redacted>")
        None => {
          out.push(arg)
          redact_next = true
        }
      }
    } else if arg.to_lower().contains("bearer ") {
      out.push("<redacted>")
    } else {
      out.push(arg)
    }
  }
  out
}

///|
/// Hide credentials in a URL before showing it: drop userinfo, redact every
/// query value (tokens are often passed as `?key=...`), and redact fragments.
/// The scheme, host, port and path stay visible so the endpoint is still
/// identifiable.
fn redact_url(url : String) -> String {
  let scheme_end = match url.find("://") {
    Some(index) => index + 3
    None => return url
  }
  let rest = url[scheme_end:]
  let question = rest.find("?")
  let hash = rest.find("#")
  let authority_end = match (question, hash) {
    (Some(q), Some(h)) => if q < h { q } else { h }
    (Some(q), None) => q
    (None, Some(h)) => h
    (None, None) => rest.length()
  }
  let authority = rest[0:authority_end]
  let visible_authority = match authority.find("@") {
    Some(at) => authority[at + 1:]
    None => authority
  }
  let tail = rest[authority_end:]
  let mut query : String? = None
  let mut fragment : String? = None
  if tail.length() > 0 {
    if tail[0] == '?' {
      let body = tail[1:]
      match body.find("#") {
        Some(h) => {
          query = Some(body[0:h].to_owned())
          fragment = Some(body[h + 1:].to_owned())
        }
        None => query = Some(body.to_owned())
      }
    } else if tail[0] == '#' {
      fragment = Some(tail[1:].to_owned())
    }
  }
  let out = StringBuilder()
  out.write_string(url[0:scheme_end].to_owned())
  out.write_string(visible_authority.to_owned())
  if query is Some(text) {
    out.write_char('?')
    let parts : Array[String] = []
    for part in text.split("&") {
      if part.length() == 0 {
        continue
      }
      match part.find("=") {
        Some(eq) => parts.push(part[0:eq].to_owned() + "=<redacted>")
        None => parts.push("<redacted>")
      }
    }
    out.write_string(parts.join("&"))
  }
  if fragment is Some(_) {
    out.write_string("#<redacted>")
  }
  out.to_string()
}

///|
/// Where a server connects to, for a listing.
pub fn transport_target(server : Server) -> String {
  match server.kind {
    Stdio(spec) =>
      if spec.args.length() == 0 {
        spec.command
      } else {
        spec.command + " " + redact_stdio_args(spec.args).join(" ")
      }
    Http(spec) => redact_url(spec.url)
    Sse(spec) => redact_url(spec.url)
  }
}

///|
/// The JSON view of a tool.
pub fn tool_to_json(tool : Tool) -> Json {
  let fields : Map[String, Json] = {
    "name": Json::string(tool.name),
    "description": Json::string(tool.description),
    "inputSchema": tool.input_schema,
  }
  if tool.title.length() > 0 {
    fields["title"] = Json::string(tool.title)
  }
  Json::object(fields)
}

///|
/// The JSON view of a server definition.
pub fn server_to_json(server : Server) -> Json {
  let fields : Map[String, Json] = {
    "name": Json::string(server.name),
    "transport": Json::string(transport_label(server)),
    "target": Json::string(transport_target(server)),
    "note": Json::string(server.note),
  }
  match server.kind {
    Stdio(spec) =>
      if spec.cwd.length() > 0 {
        fields["cwd"] = Json::string(spec.cwd)
      }
    Http(_) | Sse(_) => ()
  }
  Json::object(fields)
}

///|
/// The JSON view of one content block, in the shape MCP uses.
pub fn content_to_json(content : Content) -> Json {
  match content {
    Text(text) =>
      Json::object({ "type": Json::string("text"), "text": Json::string(text) })
    Image(mime_type, data) =>
      Json::object({
        "type": Json::string("image"),
        "mimeType": Json::string(mime_type),
        "data": Json::string(data),
      })
    Audio(mime_type, data) =>
      Json::object({
        "type": Json::string("audio"),
        "mimeType": Json::string(mime_type),
        "data": Json::string(data),
      })
    EmbeddedResource(block) =>
      // `block` is the whole `{"type":"resource",...}` content block, kept so
      // annotations and `_meta` survive; returning it as-is avoids nesting the
      // wrapper inside another one.
      block
    Unknown(raw) => raw
  }
}

///|
/// The JSON view of a tool call result.
pub fn call_result_to_json(result : CallResult) -> Json {
  let content : Array[Json] = []
  for block in result.content {
    content.push(content_to_json(block))
  }
  let fields : Map[String, Json] = {
    "content": Json::array(content),
    "isError": Json::boolean(result.is_error),
  }
  match result.structured {
    Some(structured) => fields["structuredContent"] = structured
    None => ()
  }
  Json::object(fields)
}

///|
/// Whether a text block already carries `value` as JSON. Servers commonly send
/// a structured result twice — as text for older clients and as
/// `structuredContent` — and printing both would show it twice.
fn content_has_json(content : Array[Content], value : Json) -> Bool {
  for block in content {
    match block {
      Text(text) => {
        let parsed : Json? = Some(@json.parse(text)) catch { _ => None }
        match parsed {
          Some(parsed) => if parsed == value { return true }
          None => ()
        }
      }
      _ => ()
    }
  }
  false
}

///|
/// A one-line summary of an embedded resource block, keeping the raw JSON when
/// the block does not have the expected shape.
fn render_resource_content(block : Json) -> String {
  let resource = match block {
    Object(fields) =>
      match fields.get("resource") {
        Some(Object(resource)) => resource
        _ => return "[resource] " + block.stringify()
      }
    _ => return "[resource] " + block.stringify()
  }
  let uri = match resource.get("uri") {
    Some(String(uri)) => uri
    _ => ""
  }
  let mime = match resource.get("mimeType") {
    Some(String(mime)) => mime
    _ => ""
  }
  let mut label = "[resource"
  if uri.length() > 0 {
    label = label + " " + uri
  }
  if mime.length() > 0 {
    label = label + " (" + mime + ")"
  }
  label = label + "]"
  match resource.get("text") {
    Some(String(text)) => label + " " + text
    _ =>
      match resource.get("blob") {
        Some(String(blob)) =>
          label + " " + blob.length().to_string() + " base64 characters"
        _ => label
      }
  }
}

///|
/// A one-line summary for a content block mcpbox does not model, so the common
/// `resource_link` kind stays readable instead of raw JSON.
fn render_unknown_content(raw : Json) -> String {
  match raw {
    Object(fields) =>
      match fields.get("type") {
        Some(String("resource_link")) => {
          let name = match fields.get("name") {
            Some(String(name)) => name
            _ => ""
          }
          let uri = match fields.get("uri") {
            Some(String(uri)) => uri
            _ => ""
          }
          let mut label = "[resource_link"
          if name.length() > 0 {
            label = label + " " + name
          }
          label = label + "]"
          if uri.length() > 0 {
            label + " " + uri
          } else {
            label
          }
        }
        _ => raw.stringify()
      }
    _ => raw.stringify()
  }
}

///|
/// The text a human sees for a tool call: the text blocks joined, images and
/// audio summarised, and structured content printed as JSON.
pub fn render_call_result(result : CallResult) -> String {
  let out = StringBuilder()
  let mut wrote = false
  for block in result.content {
    match block {
      Text(text) => {
        if wrote {
          out.write_string("\n")
        }
        out.write_string(text)
        wrote = true
      }
      Image(mime_type, data) => {
        if wrote {
          out.write_string("\n")
        }
        out.write_string(
          "[image \{mime_type}, \{data.length()} base64 characters]",
        )
        wrote = true
      }
      Audio(mime_type, data) => {
        if wrote {
          out.write_string("\n")
        }
        out.write_string(
          "[audio \{mime_type}, \{data.length()} base64 characters]",
        )
        wrote = true
      }
      EmbeddedResource(block) => {
        if wrote {
          out.write_string("\n")
        }
        out.write_string(render_resource_content(block))
        wrote = true
      }
      Unknown(raw) => {
        if wrote {
          out.write_string("\n")
        }
        out.write_string(render_unknown_content(raw))
        wrote = true
      }
    }
  }
  match result.structured {
    Some(structured) =>
      if !content_has_json(result.content, structured) {
        if wrote {
          out.write_string("\n")
        }
        out.write_string(structured.stringify(indent=2))
      }
    None => ()
  }
  out.to_string()
}
