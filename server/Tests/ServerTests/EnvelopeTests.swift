import Foundation
import Testing
import WovenProtocol

/// What travels, letter for letter: machines on other releases read it.
@Test func eachKindOfMessageIsOneObjectWithItsFieldsInOrder() throws {
  let machine = Machine(id: "m", name: "A \"b\" / é")
  let hello = Hello(role: .ui, machine: machine, appVersion: "1")
  #expect(try Message.hello(hello).text() == "{\"hello\":" + String(decoding: try Wire.encoder.encode(hello), as: UTF8.self) + "}")
  let event = SessionEvent.text(itemID: "i", delta: "a \"quoted\" \\ {brace] \n é/")
  #expect(try Message.event(subscription: "7", data: EncodedJSON(encoding: event)).text()
    == #"{"event":{"data":{"delta":"a \"quoted\" \\ {brace] \n é/","itemID":"i","type":"text"},"subscription":"7"}}"#)
  #expect(try Message.request(id: "1", method: "a.b", params: EncodedJSON(encoding: Done())).text()
    == #"{"request":{"id":"1","method":"a.b","params":{}}}"#)
  #expect(try Message.reply(id: "1", result: .success(EncodedJSON(encoding: [1, 2]))).text() == #"{"reply":{"id":"1","result":[1,2]}}"#)
  #expect(try Message.reply(id: "1", result: .failure(ProtocolError(.busy, "No"))).text()
    == #"{"reply":{"error":{"code":"busy","message":"No"},"id":"1"}}"#)
  #expect(try Message.end(subscription: "7", error: nil).text() == #"{"end":{"subscription":"7"}}"#)
  #expect(try Message.end(subscription: "7", error: ProtocolError(.tooSlow, "Slow")).text()
    == #"{"end":{"error":{"code":"tooSlow","message":"Slow"},"subscription":"7"}}"#)
}

@Test func aMessageReadsBackAsItWasSent() throws {
  let deltas = ["", "\"", "\\", "\\\"", "\\\\\"", "}{][,:", "\u{0}\u{1F}\t\n", "日本語 🧵", String(repeating: "\\\"", count: 5000)]
  for delta in deltas {
    let sent = SessionEvent.text(itemID: "i", delta: delta)
    guard case .event("9", let data) = try Message(text: Message.event(subscription: "9", data: EncodedJSON(encoding: sent)).text()) else {
      Issue.record("not an event"); continue
    }
    #expect(try data.decode(SessionEvent.self) == sent)
  }
  guard case .hello(let hello) = try Message(text: Message.hello(Hello(role: .server, machine: Machine(id: "m", name: "M"),
                                                                       appVersion: "1", libraryShape: "s")).text()) else {
    Issue.record("not a hello"); return
  }
  #expect(hello.libraryShape == "s" && hello.role == .server)
}

@Test func fieldsMayComeInAnyOrderWithSpaceAndWithOthers() throws {
  let text = " { \"later\" : [ {\"request\":1} ] ,\n\t\"request\" : { \"params\" : { \"subscription\" : \"4\" } , \"x\" : -1.5e3 , \"method\" : \"m\" , \"id\" : \"a\\u0062\" } } "
  guard case .request("ab", "m", let params) = try Message(text: text) else { Issue.record("not a request"); return }
  #expect(try params.decode(Unsubscribe.self).subscription == "4")
}

@Test func whatIsMissingOrNullIsEmpty() throws {
  for params in ["", #","params":null"#] {
    guard case .request(_, _, let read) = try Message(text: #"{"request":{"id":"1","method":"m"\#(params)}}"#) else {
      Issue.record("not a request"); return
    }
    #expect(throws: Never.self) { try read.decode(Done.self) }
  }
  for result in ["", #","result":null"#, #","error":null"#] {
    guard case .reply(_, .success(let read)) = try Message(text: #"{"reply":{"id":"1"\#(result)}}"#) else {
      Issue.record("not a reply"); return
    }
    #expect(try read.decode(String?.self) == nil)
  }
}

@Test func whatIsNotOneMessageIsRefused() {
  let texts = ["", " ", "null", "[]", "{}", "{", "}", "\"", "{\"event\"", "{\"event\":", "{\"event\":}", "{\"event\":{}}", "{\"event\":{\"subscription\":\"1\"}}",
               "{\"event\":{\"data\":1}}", "{\"end\":{\"subscription\":\"1\"}", "{\"end\":{\"subscription\":\"1\"}}}", "{\"end\":{\"subscription\":\"1\"}} x",
               "{\"end\":{\"subscription\":\"1}}", "{\"end\":{\"subscription\":\"1\\\"}}", "{\"end\":{\"subscription\":1}}",
               "{\"end\":{\"subscription\":\"1\"},\"event\":{\"subscription\":\"1\",\"data\":1}}", "{\"other\":{}}",
               "{\"end\":{\"subscription\":\"1\"},}", "{\"end\" {\"subscription\":\"1\"}}", "{end:{\"subscription\":\"1\"}}",
               String(repeating: "[", count: 200_000)]
  for text in texts { #expect(throws: (any Error).self, "\(text.prefix(60))") { try Message(text: text) } }
}

@Test func aNameWrittenWithEscapesIsTheSameName() throws {
  guard case .reply("1", .success(let value)) = try Message(text: #"{"\u0072eply":{"\u0069d":"1","resul\u0074":"ok"}}"#) else {
    Issue.record("not a reply"); return
  }
  #expect(try value.decode(String.self) == "ok")
  guard case .reply("2", .failure(let error)) = try Message(text: #"{"reply":{"id":"2","err\u006fr":{"code":"busy","message":"No"}}}"#) else {
    Issue.record("not a failure"); return
  }
  #expect(error == ProtocolError(.busy, "No"))
}

@Test func theFirstOfTwoFieldsWithOneNameCounts() throws {
  guard case .request("1", "m", let params) = try Message(
    text: #"{"request":{"id":"1","method":"m","params":{"subscription":"x"},"\u0069d":"2","params":{"subscription":"y"},"method":"n"}}"#) else {
    Issue.record("not the first"); return
  }
  #expect(try params.decode(Unsubscribe.self).subscription == "x")
  guard case .reply("1", .failure) = try Message(text: #"{"reply":{"id":"1","error":{"code":"busy","message":"No"},"error":null}}"#) else {
    Issue.record("not a failure"); return
  }
}

/// Whoever waits is told, rather than left waiting.
@Test func anErrorThatCannotBeReadIsStillAnError() throws {
  for error in ["{}", "1", #"{"code":1}"#] {
    guard case .reply("1", .failure) = try Message(text: #"{"reply":{"id":"1","error":\#(error)}}"#),
          case .end("1", .some) = try Message(text: #"{"end":{"subscription":"1","error":\#(error)}}"#) else {
      Issue.record("\(error) is not an error"); return
    }
  }
}

/// Nothing acts on a message that is not JSON, whichever part is wrong.
@Test func allOfAMessageIsChecked() throws {
  func text(_ value: String) -> [String] {
    [#"{"request":{"id":"1","method":"m","params":\#(value)}}"#, #"{"request":{"id":"1","method":"m","other":\#(value)}}"#,
     #"{"other":\#(value),"request":{"id":"1","method":"m"}}"#, #"{"request":{"id":"1","method":"m","params":[{"a":\#(value)}]}}"#]
  }
  let good = ["0", "-0", "10", "-1.50", "1e5", "1E+05", "0.1e-2", "true", "false", "null", "\"\"", #""\\\"\/\b\f\n\r\t\u00e9""#, "[]", "{}", " [ ] ",
              "[1 , [ ] , { } , \"}\" ]", "{ \"a\" : { \"b\" : [ 1 ] } , \"a\" : 2 }"]
  for value in good { for text in text(value) { #expect(throws: Never.self, "\(text)") { try Message(text: text) } } }
  let bad = ["oops", "tru", "nulll", "True", "01", "-", "+1", "1.", ".5", "1e", "1e+", "0x1", "1 2", "--1", "NaN", "[}", "{]", "[1,]", "[,1]", "[1 2]",
             "{,}", "{\"a\"}", "{\"a\":}", "{\"a\":1,}", "{\"a\" 1}", "{a:1}", "{1:1}", "[", "{", "]", "}", "\"", #""\x""#, #""\u12g4""#, #""\u12""#,
             "\"\u{1}\"", "\"\n\"", "'a'", "/**/1", ""]
  for value in bad { for text in text(value) { #expect(throws: (any Error).self, "\(text)") { try Message(text: text) } } }
}

/// Wherever in a string it is, whatever is around it.
@Test func whatEndsOrBreaksAStringIsFoundAtEveryPlace() throws {
  func text(_ value: String) -> String { #"{"event":{"data":"\#(value)","subscription":"7"}}"# }
  for around in ["a", "é", "\u{7F}", "~", "!"] {
    for length in 0..<24 {
      for place in 0...length {
        let before = String(repeating: around, count: place), after = String(repeating: around, count: length - place)
        guard case .event("7", let data) = try Message(text: text(before + "\\\"" + after)) else { Issue.record("not an event"); return }
        #expect(try data.decode(String.self) == before + "\"" + after)
        for wrong in ["\"", "\\x", "\u{0}", "\u{1F}"] {
          #expect(throws: (any Error).self, "\(length) \(place)") { try Message(text: text(before + wrong + after)) }
        }
      }
    }
  }
}

@Test func objectsAndArraysMayLieOnlySoDeep() throws {
  struct Anything: Decodable {}
  for (start, inner, end) in [("[", "", "]"), ("[", "0", "]"), (#"{"a":"#, "{}", "}")] {
    func text(_ depth: Int) -> String {
      #"{"request":{"id":"1","method":"m","params":"# + String(repeating: start, count: depth) + inner + String(repeating: end, count: depth) + "}}"
    }
    #expect(throws: Never.self) { try Message(text: text(400)) }
    for depth in 505...515 {
      let decoded = try? Wire.decoder.decode(Anything.self, from: Data(text(depth).utf8))
      #expect(((try? Message(text: text(depth))) != nil) == (decoded != nil), "\(depth) of \(start)")
    }
    #expect(throws: (any Error).self) { try Message(text: text(200_000)) }
  }
}

/// A message with anything in it changed is read only when it is still JSON.
@Test func aDamagedMessageIsReadOnlyIfItIsStillJSON() throws {
  let data = SessionEvent.text(itemID: "i", delta: "a \"quoted\" \\ {brace] \n é/ \u{1}")
  let texts = [try Message.event(subscription: "7", data: EncodedJSON(encoding: data)).text(),
               try Message.reply(id: "1", result: .failure(ProtocolError(.busy, "No"))).text(),
               #"{"request":{"id":"1","method":"m","params":{"a":[1,-2.5e3,true,null,{"b":"\u00e9"}]},"later":[{}, [], 0]}}"#]
  let pieces = Array("{}[]\",:\\0123456789-+.eEtfnu \n\t/ax\u{1}é").map(String.init)
  var random = SystemRandomNumberGenerator.Seeded(state: 1)
  var read = 0
  for _ in 0..<6000 {
    var characters = Array(texts.randomElement(using: &random)!).map(String.init)
    for _ in 0..<Int.random(in: 1...3, using: &random) {
      let at = Int.random(in: 0..<characters.count, using: &random)
      switch Int.random(in: 0..<4, using: &random) {
      case 0: characters.remove(at: at)
      case 1: characters.insert(pieces.randomElement(using: &random)!, at: at)
      case 2: characters.swapAt(at, Int.random(in: 0..<characters.count, using: &random))
      default: characters[at] = pieces.randomElement(using: &random)!
      }
    }
    let text = characters.joined()
    guard (try? Message(text: text)) != nil else { continue }
    read += 1
    #expect(throws: Never.self, "\(text)") { try JSONSerialization.jsonObject(with: Data(text.utf8)) }
  }
  #expect(read > 100)
}

extension SystemRandomNumberGenerator {
  /// The same numbers every time, so a failure can be found again.
  fileprivate struct Seeded: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
      state &+= 0x9E37_79B9_7F4A_7C15
      var value = state
      value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
      value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
      return value ^ (value >> 31)
    }
  }
}
