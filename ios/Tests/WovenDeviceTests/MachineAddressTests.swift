import Foundation
import Testing
import WovenProtocol
@testable import WovenDevice

/// Construct synthetic network addresses from octets, as in the server tests.
func dotted(_ octets: Int...) -> String {
  octets.map(String.init).joined(separator: ".")
}

@Test
func numericTailnetAddressesNeedNoDNS() async throws {
  let address = try #require(MachineAddress(" \(dotted(100, 64, 0, 1)):50123\n"))
  let code = try await address.resolve { _ in
    Issue.record("Numeric addresses should bypass DNS")
    return []
  }
  #expect(code == ConnectionCode(address: dotted(100, 64, 0, 1), port: 50123))
  #expect(ConnectionCode(code.link(scheme: "wovenmatter").absoluteString) == code)
  #expect(ConnectionCode(code.code) == code)
}

@Test
func magicDNSNamesUseOnlyTailnetAnswers() async throws {
  let address = try #require(MachineAddress("Mini.My-Tail.ts.net.:50001"))
  let code = try await address.resolve { name in
    #expect(name == "mini.my-tail.ts.net.")
    return [dotted(127, 0, 0, 1), dotted(100, 127, 255, 254), dotted(192, 168, 1, 2)]
  }
  #expect(code == ConnectionCode(address: dotted(100, 127, 255, 254), port: 50001))
  let short = try #require(MachineAddress("Mac-Mini"))
  #expect(short.port == wovenPort)
  for answers in [[], ["::1", dotted(10, 0, 0, 1), dotted(203, 0, 113, 1), dotted(100, 128, 0, 1)]] {
    await #expect(throws: DeviceConnectionError.unresolved) {
      try await short.resolve { name in
        #expect(name == "mac-mini")
        return answers
      }
    }
  }
}

@Test
func aNameThatLooksLikeACodeStillUsesDNS() async throws {
  let address = try #require(MachineAddress("000-0AK"))
  let code = try await address.resolve { _ in [dotted(100, 65, 1, 2)] }
  #expect(code.address == dotted(100, 65, 1, 2))
  #expect(code != (try #require(ConnectionCode("000-0AK"))))
}

@Test
func rejectInvalidMachineAddresses() {
  for input in ["", "   ", ":80", dotted(100, 63, 255, 255), dotted(100, 128, 0, 1), dotted(100, 64, 1, 256),
                ["100", "064", "1", "1"].joined(separator: "."),
                dotted(10, 0, 0, 2), "123", "::1", "example.org", "https://mini", "wovenmatter://connect/0000AK",
                "mini/path", "mini.", "-mini", "mini-", "mini..ts.net", "mini:0", "mini:65536", "mini:",
                "mini:80:443", "mini:abc", "my mac", String(repeating: "x", count: 64)] {
    #expect(MachineAddress(input) == nil, "Unexpected address: \(input)")
  }
}

@Test
func discoveryAndRestartKeepOnlyTailnetAddresses() throws {
  let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: file) }
  var book = AddressBook(file: file)
  let good = AddressBook.Entry(name: "Mini", host: dotted(100, 64, 0, 1), port: wovenPort)
  let local = AddressBook.Entry(name: "Local", host: "127.0.0.1", port: wovenPort)
  let accepted = book.set("mini", good)
  let replaced = book.set("mini", local)
  #expect(accepted)
  #expect(!replaced)
  #expect(book.entries["mini"] == good)
  try JSONEncoder().encode(["local": local, "mini": good]).write(to: file)
  #expect(AddressBook(file: file).entries == ["mini": good])
}
