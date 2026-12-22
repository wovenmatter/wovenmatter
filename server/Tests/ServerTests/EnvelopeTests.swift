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
