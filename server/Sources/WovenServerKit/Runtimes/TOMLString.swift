/// One string in a TOML file. It goes through the whole file, so a key is found
/// however it is written, and nothing in a string or an array is taken for
/// one. What it does not follow to the end is `unclear`, never absent.
enum TOMLString: Equatable {
  case absent
  case value(String)
  case unclear

  static func read(_ path: [String], in text: String) -> TOMLString {
    var reader = Reader(text: Array(text.unicodeScalars))
    guard let keys = reader.keys() else { return .unclear }
    // The key itself, what it is part of given as a whole, and what would be part of it.
    let about = keys.filter { zip($0.path, path).allSatisfy { $0 == $1 } && ($0.path.count >= path.count || !$0.isTable) }
    guard let only = about.first else { return .absent }
    guard about.count == 1, only.path == path, let value = only.value else { return .unclear }
    return .value(value)
  }

  private struct Key {
    var path: [String]
    /// A plain one-line string's; nil for anything else.
    var value: String?
    /// A `[table]` heading.
    var isTable = false
  }

  /// Each function moves past what it read, and returns nil for what is not TOML as it knows it.
  private struct Reader {
    let text: [Unicode.Scalar]
    var at = 0

    init(text: [Unicode.Scalar]) { self.text = text }

    private var next: Unicode.Scalar? { at < text.count ? text[at] : nil }
    private func has(_ word: String) -> Bool { at <= text.count && text[at...].starts(with: word.unicodeScalars) }
    private mutating func skip(_ scalars: String) { while let next, scalars.unicodeScalars.contains(next) { at += 1 } }
    private mutating func skipComment() { if next == "#" { while let next, next != "\n" { at += 1 } } }

    mutating func keys() -> [Key]? {
      var found: [Key] = [], table: [String] = []
      if next == "\u{FEFF}" { at += 1 }
      while true {
        skip(" \t\r\n")
        skipComment()
        guard let next else { return found }
        if next == "\n" { continue }
        if next == "[" {
          let list = has("[[")
          at += list ? 2 : 1
          guard let path = path(), has(list ? "]]" : "]") else { return nil }
          at += list ? 2 : 1
          table = path
          // An entry of a list of tables is no table of that name.
          found.append(Key(path: path, isTable: !list))
        } else {
          guard let path = path(), self.next == "=" else { return nil }
          at += 1
          guard let value = value() else { return nil }
          found.append(Key(path: table + path, value: value.string))
        }
        skip(" \t\r")
        skipComment()
        guard self.next == nil || self.next == "\n" else { return nil }
      }
    }

    private mutating func path() -> [String]? {
      var parts: [String] = []
      while true {
        skip(" \t")
        if next == "\"" || next == "'" {
          guard !has("\"\"\""), !has("\'\'\'"), let part = string() else { return nil }
          // One with an escape is not worked out.
          guard let part = part.string else { return nil }
          parts.append(part)
        } else {
          let start = at
          while let next, next.isASCII, next.properties.isAlphabetic || next.properties.numericType != nil || next == "-" || next == "_" { at += 1 }
          guard at > start else { return nil }
          parts.append(String(String.UnicodeScalarView(text[start..<at])))
        }
        skip(" \t")
        guard next == "." else { return parts }
        at += 1
      }
    }

    private mutating func value() -> (string: String?, Void)? {
      skip(" \t")
      guard let next else { return nil }
      if next == "\"" || next == "'" { return string() }
      guard next == "[" || next == "{" else {
        let start = at
        while let next = self.next, !"\n#\"'[]{}=".unicodeScalars.contains(next) { at += 1 }
        return at > start ? (nil, ()) : nil
      }
      var depth = 0
      repeat {
        guard let next = self.next else { return nil }
        switch next {
        case "\"", "'": guard string() != nil else { return nil }
        case "#": skipComment()
        case "[", "{": depth += 1; at += 1
        case "]", "}": depth -= 1; at += 1
        default: at += 1
        }
      } while depth > 0
      return (nil, ())
    }

    /// A string of any kind. Its text is given only for one line without escapes.
    private mutating func string() -> (string: String?, Void)? {
      guard let quote = next else { return nil }
      let many = has(String(repeating: String(quote), count: 3)), end = String(repeating: String(quote), count: many ? 3 : 1)
      at += many ? 3 : 1
      let start = at
      var plain = !many
      while !has(end) {
        guard let next, many || next != "\n" else { return nil }
        if next == "\\", quote == "\"" { plain = false; at += 1 }
        at += 1
      }
      guard at <= text.count else { return nil }
      let value = plain ? String(String.UnicodeScalarView(text[start..<at])) : nil
      at += many ? 3 : 1
      // Up to two quotes can come right before the closing ones.
      if many { while next == quote { at += 1 } }
      return (value, ())
    }
  }
}
