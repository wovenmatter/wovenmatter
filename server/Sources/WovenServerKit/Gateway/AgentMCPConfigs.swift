import Foundation
import WovenProtocol

/// The MCP servers this machine's agents load from their own config files,
/// so the gateway can offer to add them. Read only: Woven Matter never
/// changes an agent's config. Values a file writes out stay behind, to be
/// entered again as secrets; a plain `${NAME}` reference comes along.
enum AgentMCPConfigs {
  struct File {
    var agent: String
    var path: String
    var parse: (String) -> [Found]
  }

  struct Found: Equatable {
    var server: GatewayServer
    var valuesToEnter: [String]
    /// The project folder it is set for, when it is not for every project.
    var project: String?
  }

  static func files(home: String, environment: [String: String]) -> [File] {
    func folder(_ variable: String, _ fallback: String) -> String {
      let value = environment[variable]?.trimmingCharacters(in: .whitespaces) ?? ""
      return value.isEmpty ? (home as NSString).appendingPathComponent(fallback) : value
    }
    let config = environment["XDG_CONFIG_HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? (home as NSString).appendingPathComponent(".config")
    return [
      File(agent: "Claude Code", path: (folder("CLAUDE_CONFIG_DIR", "") as NSString).appendingPathComponent(".claude.json"),
           parse: claudeJSON),
      File(agent: "Codex", path: (folder("CODEX_HOME", ".codex") as NSString).appendingPathComponent("config.toml"), parse: codexTOML),
      // Grok Build loads the servers Cursor's config names.
      File(agent: "Grok Build", path: (folder("CURSOR_CONFIG_DIR", ".cursor") as NSString).appendingPathComponent("mcp.json"),
           parse: mcpServersJSON),
      File(agent: "OpenCode", path: (config as NSString).appendingPathComponent("opencode/opencode.json"), parse: openCodeJSON),
    ]
  }

  /// Every server the files name, each once with the agents that load it.
  static func found(home: String = FileManager.default.homeDirectoryForCurrentUser.path,
                    environment: [String: String] = ProcessInfo.processInfo.environment) -> [FoundGatewayServer] {
    var merged: [(found: Found, agents: [String])] = []
    for file in files(home: home, environment: environment) {
      guard let text = try? String(contentsOfFile: file.path, encoding: .utf8) else { continue }
      for found in file.parse(text) where GatewayServer.isValidName(found.server.name) {
        if let index = merged.firstIndex(where: { $0.found.server == found.server && $0.found.project == found.project }) {
          if !merged[index].agents.contains(file.agent) { merged[index].agents.append(file.agent) }
        } else {
          merged.append((found, [file.agent]))
        }
      }
    }
    return merged.map {
      FoundGatewayServer(server: $0.found.server, valuesToEnter: $0.found.valuesToEnter, agents: $0.agents, project: $0.found.project)
    }
  }

  // MARK: Shapes

  /// Only a plain reference, alone or after an auth scheme: anything beside
  /// it, a fallback included, can hold the secret itself.
  private static func isReference(_ value: String) -> Bool {
    value.range(of: #"^((Bearer|Basic|Token) )?\$\{(env:)?[A-Za-z_][A-Za-z0-9_]*\}$"#, options: .regularExpression) != nil
  }

  /// A query parameter, flag or value that likely holds a credential.
  private static let sensitive = #"(?i)(key|token|secret|passw|auth|sig|credential|cookie|session)"#
  private static let credentialShape = #"^(sk-|sk_|ghp_|gho_|github_pat_|xox[abpr]-|glpat-|AKIA|AIza|ya29\.)"#

  /// `url` without a user or password and without the values of query
  /// parameters that look like credentials; each one left out is to be
  /// entered again. Nil when it can't be read, so it is never shown.
  static func redacted(url: String, _ toEnter: inout [String]) -> String? {
    // `${NAME}` isn't URL text: each is held aside while the URL is read.
    var references: [String] = []
    var protected = url
    while let range = protected.range(of: #"\$\{[^}]*\}"#, options: .regularExpression) {
      references.append(String(protected[range]))
      protected.replaceSubrange(range, with: "zzwovenreference\(references.count - 1)zz")
    }
    func restored(_ text: String) -> String {
      var text = text
      for (index, reference) in references.enumerated() {
        text = text.replacingOccurrences(of: "zzwovenreference\(index)zz", with: reference)
      }
      return text
    }
    guard var components = URLComponents(string: protected) else { return nil }
    components.queryItems = components.queryItems.map { $0.map { item in
      guard let value = item.value.map(restored), !value.isEmpty, !isReference(value),
            item.name.range(of: sensitive, options: .regularExpression) != nil
              || value.range(of: credentialShape, options: .regularExpression) != nil else { return item }
      toEnter.append("\(item.name) in the URL")
      return URLQueryItem(name: item.name, value: "")
    } }
    if components.user != nil || components.password != nil {
      components.user = nil
      components.password = nil
      toEnter.append("the URL's sign-in")
    }
    return components.string.map(restored)
  }

  /// Whether an argument is a URL that carries a credential of its own.
  private static func isURLWithCredential(_ argument: String) -> Bool {
    guard argument.contains("://") else { return false }
    var found: [String] = []
    _ = redacted(url: argument, &found)
    return !found.isEmpty
  }

  /// `arguments` with each credential-looking value moved into a secret
  /// environment value the argument names, to be entered again.
  static func redacted(arguments: [String], environment: inout [GatewayValue], _ toEnter: inout [String]) -> [String] {
    func variable(_ flag: Substring) -> String {
      let name = flag.drop { $0 == "-" }.uppercased().map { $0.isLetter || $0.isNumber ? $0 : "_" }
      let joined = String(name)
      return joined.isEmpty || joined.first!.isNumber ? "SECRET_\(joined)" : joined
    }
    func secret(_ name: String) -> String {
      if !environment.contains(where: { $0.name == name }) {
        environment.append(GatewayValue(name: name, isSecret: true))
        toEnter.append(name)
      }
      return "${\(name)}"
    }
    func isCredential(_ value: Substring) -> Bool {
      guard !value.isEmpty, !isReference(String(value)) else { return false }
      return value.range(of: credentialShape, options: .regularExpression) != nil || isURLWithCredential(String(value))
        // A header, such as `Authorization: Bearer …`.
        || value.range(of: #"^[A-Za-z][A-Za-z0-9-]*:\s"#, options: .regularExpression).map {
          value[$0].range(of: sensitive, options: .regularExpression) != nil
        } == true
    }
    /// A flag whose value is a credential, or a header that can carry one.
    func isSecretFlag(_ flag: Substring) -> Bool {
      flag == "-H" || flag == "--header" || flag.range(of: sensitive, options: .regularExpression) != nil
    }
    var result: [String] = []
    /// A header flag may come more than once, each with its own value.
    func name(_ flag: Substring) -> String {
      flag == "-H" || flag == "--header" ? "HEADER_\(result.count)" : variable(flag)
    }
    var index = 0
    while index < arguments.count {
      let argument = arguments[index]
      if argument.hasPrefix("-"), let equals = argument.firstIndex(of: "=") {
        let flag = argument[..<equals], value = argument[argument.index(after: equals)...]
        if !value.isEmpty, !isReference(String(value)), isSecretFlag(flag) || isCredential(value) {
          result.append("\(flag)=\(secret(name(flag)))")
        } else {
          result.append(argument)
        }
      } else if argument.hasPrefix("-"), isSecretFlag(Substring(argument)),
                index + 1 < arguments.count, !isReference(arguments[index + 1]),
                !arguments[index + 1].hasPrefix("-"), !arguments[index + 1].hasPrefix("/"), !arguments[index + 1].hasPrefix("~"),
                !arguments[index + 1].hasPrefix(".") {
        result.append(argument)
        result.append(secret(name(Substring(argument))))
        index += 1
      } else if isCredential(Substring(argument)) {
        result.append(secret("SECRET_\(result.count)"))
      } else {
        result.append(argument)
      }
      index += 1
    }
    return result
  }

  /// A command server, its credentials kept back.
  private static func command(_ name: String, _ command: String, _ arguments: [String], _ environment: [GatewayValue],
                              enabled: Bool, _ toEnter: inout [String]) -> GatewayServer {
    var environment = environment
    let arguments = redacted(arguments: arguments, environment: &environment, &toEnter)
    return GatewayServer(name: name, transport: .command(command: command, arguments: arguments, environment: environment), isEnabled: enabled)
  }

  /// A URL server, its credentials kept back.
  private static func http(_ name: String, _ url: String, _ headers: [GatewayValue], enabled: Bool, _ toEnter: inout [String]) -> GatewayServer? {
    redacted(url: url, &toEnter).map { GatewayServer(name: name, transport: .http(url: $0, headers: headers), isEnabled: enabled) }
  }

  private static func values(_ record: Any?, _ toEnter: inout [String], label: (String) -> String = { $0 }) -> [GatewayValue] {
    guard let record = record as? [String: Any] else { return [] }
    return record.keys.sorted().compactMap { name in
      guard let value = record[name] as? String else { return nil }
      if isReference(value) { return GatewayValue(name: name, value: value) }
      toEnter.append(label(name))
      return GatewayValue(name: name, isSecret: true)
    }
  }

  /// One server in the `mcpServers` shape Claude Code, Cursor and others share.
  private static func jsonEntry(_ name: String, _ entry: Any) -> Found? {
    guard let entry = entry as? [String: Any] else { return nil }
    var toEnter: [String] = []
    let enabled = entry["disabled"] as? Bool != true && entry["enabled"] as? Bool != false
    if let command = entry["command"] as? String {
      let environment = values(entry["env"], &toEnter)
      let server = Self.command(name, command, entry["args"] as? [String] ?? [], environment, enabled: enabled, &toEnter)
      return Found(server: server, valuesToEnter: toEnter)
    }
    guard let url = (entry["url"] ?? entry["serverUrl"] ?? entry["httpUrl"]) as? String, entry["type"] as? String != "sse" else { return nil }
    let headers = values(entry["headers"], &toEnter) { "\($0) header" }
    guard let server = http(name, url, headers, enabled: enabled, &toEnter) else { return nil }
    return Found(server: server, valuesToEnter: toEnter)
  }

  private static func object(_ text: String) -> [String: Any]? {
    (try? JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed])) as? [String: Any]
  }

  private static func jsonServers(_ servers: Any?) -> [Found] {
    guard let servers = servers as? [String: Any] else { return [] }
    return servers.keys.sorted().compactMap { jsonEntry($0, servers[$0]!) }
  }

  static func mcpServersJSON(_ text: String) -> [Found] { jsonServers(object(text)?["mcpServers"]) }

  /// Claude Code's `.claude.json`: its own servers, then each project's.
  static func claudeJSON(_ text: String) -> [Found] {
    guard let file = object(text) else { return [] }
    let projects = (file["projects"] as? [String: Any]) ?? [:]
    return jsonServers(file["mcpServers"]) + projects.keys.sorted().flatMap { project in
      jsonServers((projects[project] as? [String: Any])?["mcpServers"]).map { found in
        var found = found
        found.project = project
        return found
      }
    }
  }

  /// OpenCode's `opencode.json` `mcp` entries.
  static func openCodeJSON(_ text: String) -> [Found] {
    guard let servers = object(text)?["mcp"] as? [String: Any] else { return [] }
    return servers.keys.sorted().compactMap { name in
      guard let entry = servers[name] as? [String: Any] else { return nil }
      var toEnter: [String] = []
      let enabled = entry["enabled"] as? Bool != false
      if entry["type"] as? String == "local", let command = entry["command"] as? [String], let executable = command.first {
        let environment = values(entry["environment"], &toEnter)
        let server = Self.command(name, executable, Array(command.dropFirst()), environment, enabled: enabled, &toEnter)
        return Found(server: server, valuesToEnter: toEnter)
      }
      guard entry["type"] as? String == "remote", let url = entry["url"] as? String else { return nil }
      let headers = values(entry["headers"], &toEnter) { "\($0) header" }
      guard let server = http(name, url, headers, enabled: enabled, &toEnter) else { return nil }
      return Found(server: server, valuesToEnter: toEnter)
    }
  }

  /// Codex's `config.toml` `[mcp_servers.<name>]` tables.
  static func codexTOML(_ text: String) -> [Found] {
    guard let servers = TOMLReader.parse(text)["mcp_servers"] as? [String: Any] else { return [] }
    return servers.keys.sorted().compactMap { name in
      guard let entry = servers[name] as? [String: Any] else { return nil }
      var toEnter: [String] = []
      let enabled = entry["enabled"] as? Bool != false
      // Names Codex passes through from its own environment; an empty default keeps an unset one from stopping the server.
      let passed = ((entry["env_vars"] as? [Any]) ?? []).compactMap { $0 as? String }.map { GatewayValue(name: $0, value: "${\($0):-}") }
      if let command = entry["command"] as? String {
        var environment = values(entry["env"], &toEnter)
        environment += passed.filter { value in !environment.contains { $0.name == value.name } }
        let arguments = (entry["args"] as? [Any])?.compactMap { $0 as? String } ?? []
        let server = Self.command(name, command, arguments, environment, enabled: enabled, &toEnter)
        return Found(server: server, valuesToEnter: toEnter)
      }
      guard let url = entry["url"] as? String else { return nil }
      var headers = values(entry["http_headers"], &toEnter) { "\($0) header" }
      func add(_ value: GatewayValue) {
        if !headers.contains(where: { $0.name.lowercased() == value.name.lowercased() }) { headers.append(value) }
      }
      if let bearer = entry["bearer_token_env_var"] as? String { add(GatewayValue(name: "Authorization", value: "Bearer ${\(bearer)}")) }
      for (header, variable) in (entry["env_http_headers"] as? [String: Any]) ?? [:] {
        if let variable = variable as? String { add(GatewayValue(name: header, value: "${\(variable):-}")) }
      }
      guard let server = http(name, url, headers, enabled: enabled, &toEnter) else { return nil }
      return Found(server: server, valuesToEnter: toEnter)
    }
  }
}

/// Just enough TOML for an agent's MCP tables: `[a.b."c"]` headers, dotted
/// keys, basic and literal strings (multi-line ones too), numbers, booleans,
/// arrays and inline tables. What it cannot read it skips.
enum TOMLReader {
  static func parse(_ text: String) -> [String: Any] {
    var root: [String: Any] = [:]
    var table: [String] = []
    var scanner = Scanner(Array(text.unicodeScalars))
    while !scanner.atEnd {
      scanner.skipBlank(newlines: true)
      guard let char = scanner.peek else { break }
      if char == "#" { scanner.skipLine(); continue }
      if char == "[" {
        scanner.advance()
        let isArray = scanner.peek == "["
        if isArray { scanner.advance() }
        guard let path = scanner.keyPath(until: "]") else { scanner.skipLine(); continue }
        scanner.advance()
        if isArray { scanner.advance() }
        // Arrays of tables aren't needed here; their entries are skipped.
        table = isArray ? ["\u{0}"] + path : path
        scanner.skipLine()
        continue
      }
      guard let key = scanner.keyPath(until: "="), scanner.peek == "=" else { scanner.skipLine(); continue }
      scanner.advance()
      scanner.skipBlank(newlines: false)
      guard let value = scanner.value() else { scanner.skipLine(); continue }
      if table.first != "\u{0}" { set(&root, table + key, value) }
      scanner.skipLine()
    }
    return root
  }

  private static func set(_ object: inout [String: Any], _ path: [String], _ value: Any) {
    guard let first = path.first else { return }
    if path.count == 1 {
      object[first] = value
      return
    }
    var child = object[first] as? [String: Any] ?? [:]
    set(&child, Array(path.dropFirst()), value)
    object[first] = child
  }

  private struct Scanner {
    let chars: [Unicode.Scalar]
    var index = 0
    init(_ chars: [Unicode.Scalar]) { self.chars = chars }

    var atEnd: Bool { index >= chars.count }
    var peek: Unicode.Scalar? { atEnd ? nil : chars[index] }
    mutating func advance() { index += 1 }

    mutating func skipBlank(newlines: Bool) {
      while let char = peek, char == " " || char == "\t" || (newlines && (char == "\n" || char == "\r")) { advance() }
    }

    /// To the end of the line, comments included.
    mutating func skipLine() {
      while let char = peek, char != "\n" { advance() }
      advance()
    }

    /// `a.b."c d"` up to `end`, which is left unread.
    mutating func keyPath(until end: Unicode.Scalar) -> [String]? {
      var path: [String] = []
      while true {
        skipBlank(newlines: false)
        guard let char = peek else { return nil }
        if char == "\"" || char == "'" {
          guard let key = string() as? String else { return nil }
          path.append(key)
        } else {
          var key = ""
          while let next = peek, next.properties.isAlphabetic || ("0"..."9").contains(next) || next == "_" || next == "-" {
            key.unicodeScalars.append(next)
            advance()
          }
          guard !key.isEmpty else { return nil }
          path.append(key)
        }
        skipBlank(newlines: false)
        if peek == "." { advance(); continue }
        return peek == end ? path : nil
      }
    }

    mutating func value() -> Any? {
      skipBlank(newlines: false)
      guard let char = peek else { return nil }
      switch char {
      case "\"", "'": return string()
      case "[":
        advance()
        var items: [Any] = []
        while true {
          skipBlankAndComments()
          if peek == "]" { advance(); return items }
          guard let item = value() else { return nil }
          items.append(item)
          skipBlankAndComments()
          if peek == "," { advance() }
        }
      case "{":
        advance()
        var object: [String: Any] = [:]
        while true {
          skipBlank(newlines: false)
          if peek == "}" { advance(); return object }
          guard let key = keyPath(until: "="), peek == "=" else { return nil }
          advance()
          guard let item = value() else { return nil }
          TOMLReader.set(&object, key, item)
          skipBlank(newlines: false)
          if peek == "," { advance() }
        }
      default:
        var word = ""
        while let next = peek, !" \t\r\n,]}#".unicodeScalars.contains(next) {
          word.unicodeScalars.append(next)
          advance()
        }
        if word == "true" { return true }
        if word == "false" { return false }
        if let integer = Int(word.replacingOccurrences(of: "_", with: "")) { return integer }
        if let double = Double(word.replacingOccurrences(of: "_", with: "")) { return double }
        return word.isEmpty ? nil : word
      }
    }

    mutating func skipBlankAndComments() {
      while true {
        skipBlank(newlines: true)
        guard peek == "#" else { return }
        while let char = peek, char != "\n" { advance() }
      }
    }

    mutating func string() -> Any? {
      guard let quote = peek else { return nil }
      let literal = quote == "'"
      let multiline = index + 2 < chars.count && chars[index + 1] == quote && chars[index + 2] == quote
      index += multiline ? 3 : 1
      if multiline, peek == "\n" { advance() } else if multiline, peek == "\r" { advance(); if peek == "\n" { advance() } }
      var result = ""
      while let char = peek {
        if char == quote, !multiline || (index + 2 < chars.count && chars[index + 1] == quote && chars[index + 2] == quote) {
          index += multiline ? 3 : 1
          return result
        }
        if !multiline, char == "\n" { return nil }
        if !literal, char == "\\" {
          advance()
          guard let escaped = peek else { return nil }
          advance()
          switch escaped {
          case "n": result += "\n"
          case "t": result += "\t"
          case "r": result += "\r"
          case "\"": result += "\""
          case "\\": result += "\\"
          case "u", "U":
            let count = escaped == "u" ? 4 : 8
            guard index + count <= chars.count, let code = UInt32(String(String.UnicodeScalarView(chars[index..<index + count])), radix: 16),
                  let scalar = Unicode.Scalar(code) else { return nil }
            result.unicodeScalars.append(scalar)
            index += count
          case "\n", "\r", " ", "\t":
            guard multiline else { return nil }
            // A line-ending backslash trims the whitespace after it.
            while let next = peek, next == " " || next == "\t" || next == "\n" || next == "\r" { advance() }
          default: result.unicodeScalars.append(escaped)
          }
          continue
        }
        result.unicodeScalars.append(char)
        advance()
      }
      return nil
    }
  }
}
