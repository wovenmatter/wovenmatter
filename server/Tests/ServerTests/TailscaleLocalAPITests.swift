#if os(macOS)
import Darwin
import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import Synchronization
import Testing
@testable import WovenServerKit

/// Tailscale's local API, stood in for on a loopback port or a Unix socket.
private final class StandInLocalAPI: Sendable {
  final class Handler: ChannelInboundHandler {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart
    let api: StandInLocalAPI
    init(_ api: StandInLocalAPI) { self.api = api }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
      guard case .head(let head) = unwrapInboundIn(data) else { return }
      api.heard.withLock { $0.append(head) }
      guard let (status, headers, body) = api.answer(head) else { return }
      context.write(wrapOutboundOut(.head(HTTPResponseHead(version: .http1_1, status: status, headers: headers))), promise: nil)
      context.write(wrapOutboundOut(.body(.byteBuffer(ByteBuffer(string: body)))), promise: nil)
      context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
    }
  }

  typealias Answer = @Sendable (HTTPRequestHead) -> (HTTPResponseStatus, HTTPHeaders, String)?
  let heard = Mutex<[HTTPRequestHead]>([])
  let answer: Answer
  private let channel = Mutex<(any Channel)?>(nil)

  init(_ answer: @escaping Answer) { self.answer = answer }

  func start(socket: String? = nil) async throws -> Int {
    let bootstrap = ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton).childChannelInitializer { channel in
      channel.pipeline.configureHTTPServerPipeline().flatMapThrowing {
        try channel.pipeline.syncOperations.addHandler(Handler(self))
      }
    }
    let bound = if let socket { try await bootstrap.bind(unixDomainSocketPath: socket).get() } else {
      try await bootstrap.bind(host: "127.0.0.1", port: 0).get()
    }
    channel.withLock { $0 = bound }
    return bound.localAddress?.port ?? 0
  }

  func stop() async { try? await channel.withLock { $0 }?.close() }
}

/// A folder laid out as the standalone app lays out `/Library/Tailscale`.
private final class ProofFolder {
  let path = FileManager.default.temporaryDirectory.appendingPathComponent("ts-" + UUID().uuidString.prefix(8)).path
  init(port: Int, files: [String: String]) throws {
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
    try FileManager.default.createSymbolicLink(atPath: path + "/ipnport", withDestinationPath: String(port))
    for (name, password) in files {
      FileManager.default.createFile(atPath: path + "/" + name, contents: Data((password + "\n").utf8), attributes: [.posixPermissions: 0o640])
    }
  }
  deinit { try? FileManager.default.removeItem(atPath: path) }

  func api(owner: uid_t = getuid(), socket: String = "/nonexistent", extensionFiles: [String] = []) -> TailscaleLocalAPI {
    TailscaleLocalAPI(folder: path, socket: socket, owner: owner, extensionFiles: { extensionFiles }, timeout: .milliseconds(500))
  }
}

/// The running app is asked with the password that can only read, by the two
/// requests that only read. An App Store port nothing listens on is passed over.
@Test func theRunningAppIsAskedToReadOnly() async throws {
  let tailscale = StandInLocalAPI { head in
    head.uri == "/localapi/v0/status" ? (.ok, [:], "{}") : head.uri.hasSuffix("=100.1") ? (.ok, [:], #"{"Node":{}}"#) : (.notFound, [:], "")
  }
  let port = try await tailscale.start()
  let closed = StandInLocalAPI { _ in nil }
  let closedPort = try await closed.start()
  await closed.stop()
  let folder = try ProofFolder(port: port, files: ["sameuserproof-ro-\(port)": "abc1", "sameuserproof-\(port)": "abc2"])
  let api = folder.api(extensionFiles: ["/x/group.io.tailscale.ipn.macos/sameuserproof-\(closedPort)-abc3"])
  #expect(try await api.ask(.status) == Data("{}".utf8))
  #expect(try await api.ask(.whois("100.1")) == Data(#"{"Node":{}}"#.utf8))
  await #expect(throws: TailscaleRequests.NoMatch.self) { _ = try await api.ask(.whois("100.2")) }
  let heard = tailscale.heard.withLock { $0 }
  #expect(heard.map(\.uri) == ["/localapi/v0/status", "/localapi/v0/whois?addr=100.1", "/localapi/v0/whois?addr=100.2"])
  for head in heard {
    #expect(head.method == .GET)
    #expect(head.headers["Host"] == ["local-tailscaled.sock"])
    #expect(head.headers["Authorization"] == ["Basic " + Data(":abc1".utf8).base64EncodedString()])
  }
  await tailscale.stop()
}

/// Releases without the read-only password, the App Store's file name and
/// `tailscaled`'s socket are all found, in the order Tailscale looks.
@Test func everyKindOfTailscaleIsFound() async throws {
  let folder = try ProofFolder(port: 5001, files: ["sameuserproof-5001": "abc2"])
  let socket = folder.path + "/d.sock"
  let daemon = StandInLocalAPI { _ in (.ok, [:], "{}") }
  _ = try await daemon.start(socket: socket)
  let found = folder.api(socket: socket, extensionFiles: ["/x/other", "/x/group.io.tailscale.ipn.macos/sameuserproof-5002-abc3"]).endpoints()
  #expect(found.map(\.address.port) == [5002, 5001, nil])
  #expect(found.map(\.password) == ["abc3", "abc2", nil])
  // The App Store's is found among the files its extension holds open.
  let held = try #require(FileHandle(forReadingAtPath: folder.path + "/sameuserproof-5001"))
  #expect(TailscaleLocalAPI.openFiles(of: getpid()).contains { $0.hasSuffix("/sameuserproof-5001") })
  try held.close()

  let bare = TailscaleLocalAPI(folder: "/nonexistent", socket: socket, owner: getuid(), extensionFiles: { [] })
  #expect(try await bare.ask(.status) == Data("{}".utf8))
  #expect(daemon.heard.withLock { $0[0].headers["Authorization"] } == [])
  await daemon.stop()
}

/// Another account that could name the port could answer who a caller is, so
/// what others own or can change is not believed, nor a link in a file's place.
@Test func onlyWhatTailscalesOwnerWroteIsBelieved() throws {
  let files = ["sameuserproof-5001": "abc2"]
  #expect(try ProofFolder(port: 5001, files: files).api(owner: getuid() + 1).endpoints().isEmpty)
  let open = try ProofFolder(port: 5001, files: files)
  chmod(open.path, 0o777)
  #expect(open.api().endpoints().isEmpty)
  let writable = try ProofFolder(port: 5001, files: files)
  chmod(writable.path + "/sameuserproof-5001", 0o660)
  #expect(writable.api().endpoints().isEmpty)
  let linked = try ProofFolder(port: 5001, files: ["elsewhere": "abc2"])
  try FileManager.default.createSymbolicLink(atPath: linked.path + "/sameuserproof-5001", withDestinationPath: "elsewhere")
  #expect(linked.api().endpoints().isEmpty)
}

/// A redirect is not followed, a refusal and a hang are failures, and no error
/// says the password.
@Test(.timeLimit(.minutes(1))) func aTailscaleThatDoesNotAnswerFails() async throws {
  let elsewhere = StandInLocalAPI { _ in (.ok, [:], "{}") }
  let other = try await elsewhere.start()
  let answers: [StandInLocalAPI.Answer] = [
    { _ in (.found, ["Location": "http://127.0.0.1:\(other)/"], "") }, { _ in (.forbidden, [:], "") }, { _ in nil },
  ]
  for answer in answers {
    let tailscale = StandInLocalAPI(answer)
    let port = try await tailscale.start()
    let api = try ProofFolder(port: port, files: ["sameuserproof-ro-\(port)": "abc1"]).api
    let error = await #expect(throws: TailscaleTailnet.Unavailable.self) { _ = try await api(getuid(), "/nonexistent", []).ask(.whois("100.1")) }
    #expect(error?.description.contains("abc1") == false)
    await tailscale.stop()
  }
  #expect(elsewhere.heard.withLock { $0.isEmpty })
  await elsewhere.stop()
}
#endif
