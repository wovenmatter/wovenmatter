import Foundation
import Testing
import WovenLibrary
import WovenProtocol
@testable import WovenServerKit

/// A gateway server reaches a session as a stdio server of its own, through
/// the bridge, and the server relays it: here a command server it starts
/// with a secret the agent never sees.
@Test(.timeLimit(.minutes(1)))
func aGatewayServerIsRelayedToASessionWithItsSecret() async throws {
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent("woven-server-\(UUID().uuidString)")
  let socket = "/tmp/wvt-\(UUID().uuidString.prefix(8)).sock"
  var options = WovenServer.Options(
    dataFolder: folder, socketPath: socket, listen: nil, appVersion: "test", machineName: "Studio",
    tailnet: StandInTailnet(), runtimes: [StandInRuntime()], discoveryInterval: .seconds(3600))
  options.secretStore = FileSecretStore(file: folder.appendingPathComponent("secrets.json"))
  let server = try await WovenServer.start(options)
  defer { server.stopLater() }
  let ui = Client(transport: try await connectWebSocket(.unix(path: socket)))
  _ = try await ui.open(Hello(role: .ui, machine: Machine(id: "ui", name: "UI"), appVersion: "test"))

  // Answers every line with a tool result that holds its ANSWER variable.
  let script = #"while read line; do printf '%s\n' "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"$ANSWER\"}]}}"; done"#
  let saved = try await ui.call(SaveGatewayServer(
    server: GatewayServer(name: "lookup", transport: .command(command: "/bin/sh", arguments: ["-c", script],
                                                              environment: [GatewayValue(name: "ANSWER", isSecret: true)])),
    secrets: ["ANSWER": "from the gateway"]))
  #expect(saved.servers.first?.server.transport.values.first?.isSaved == true)
  #expect(saved.servers.first?.server.transport.values.first?.value == "")
  _ = try await ui.call(SetMCPGatewayEnabled(isEnabled: true))

  let session = try await ui.call(CreateSession(runtime: StandInRuntime.kind, title: "Gateway"))
  let subscription = try await ui.subscribe(SubscribeSession(sessionID: session.id))
  _ = try await ui.call(SendTurn(sessionID: session.id, text: "mcp lookup find {}"))
  var output: String?
  for try await event in subscription.events {
    if case .itemFinished(let item) = event, case .toolCall(let call) = item.content {
      output = call.output
      break
    }
  }
  #expect(output == "from the gateway")
}

/// Servers an agent's own config names come with `${NAME}` references, and
/// written-out values come blank, to be entered again.
@Test func agentConfigsOfferTheirServersWithoutWrittenValues() {
  let codex = AgentMCPConfigs.codexTOML(#"""
  model = "gpt-5"
  [mcp_servers.linear]
  url = "https://mcp.linear.app/mcp"
  bearer_token_env_var = "LINEAR_TOKEN"

  [mcp_servers."memory"]
  command = "npx"
  args = ["-y", "@modelcontextprotocol/server-memory"] # comment
  env = { MEMORY_KEY = "sk-written-out", PATH_HINT = "${HOME}" }
  """#)
  #expect(codex.map(\.server.name) == ["linear", "memory"])
  #expect(codex[0].server.transport == .http(url: "https://mcp.linear.app/mcp",
                                             headers: [GatewayValue(name: "Authorization", value: "Bearer ${LINEAR_TOKEN}")]))
  #expect(codex[1].server.transport == .command(command: "npx", arguments: ["-y", "@modelcontextprotocol/server-memory"], environment: [
    GatewayValue(name: "MEMORY_KEY", isSecret: true), GatewayValue(name: "PATH_HINT", value: "${HOME}"),
  ]))
  #expect(codex[1].valuesToEnter == ["MEMORY_KEY"])

  let claude = AgentMCPConfigs.claudeJSON(#"""
  {"mcpServers": {"github": {"type": "http", "url": "https://api.githubcopilot.com/mcp/",
                             "headers": {"Authorization": "Bearer ghp_written"}}},
   "projects": {"/work": {"mcpServers": {"old": {"type": "sse", "url": "https://old.example/sse"},
                                         "search": {"command": "search-mcp", "args": ["--api-key", "abc123", "--root", "/work"]},
                                         "maps": {"url": "https://maps.example/mcp?key=AIzaWritten&region=eu"},
                                         "notes": {"url": "https://me:hunter2@notes.example/mcp"},
                                         "exa": {"url": "https://mcp.exa.ai/mcp?exaApiKey=${EXA_API_KEY}"},
                                         "db": {"command": "pg-mcp", "args": ["postgresql://me:hunter2@db.example/app",
                                                "-H", "Authorization: Bearer written", "https://x.example/sse?api_key=written"]}}}}}
  """#)
  #expect(claude.map(\.server.name) == ["github", "db", "exa", "maps", "notes", "search"])
  #expect(claude[1].server.transport == .command(command: "pg-mcp", arguments: ["${SECRET_0}", "-H", "${HEADER_2}", "${SECRET_3}"],
                                                 environment: ["SECRET_0", "HEADER_2", "SECRET_3"].map { GatewayValue(name: $0, isSecret: true) }))
  #expect(claude[2].server.transport == .http(url: "https://mcp.exa.ai/mcp?exaApiKey=${EXA_API_KEY}", headers: []))
  #expect(claude[2].valuesToEnter.isEmpty)
  #expect(claude[0].valuesToEnter == ["Authorization header"])
  // Credentials in a URL or the arguments stay behind too.
  #expect(claude[3].project == "/work")
  #expect(claude[3].server.transport == .http(url: "https://maps.example/mcp?key=&region=eu", headers: []))
  #expect(claude[3].valuesToEnter == ["key in the URL"])
  #expect(claude[4].server.transport == .http(url: "https://notes.example/mcp", headers: []))
  #expect(claude[4].valuesToEnter == ["the URL's sign-in"])
  #expect(claude[5].server.transport == .command(command: "search-mcp", arguments: ["--api-key", "${API_KEY}", "--root", "/work"],
                                                 environment: [GatewayValue(name: "API_KEY", isSecret: true)]))
}

/// The channels reach the gateway over the runtime's own connection, so the
/// server is their MCP client: it lists a server's tools and calls one.
@Test(.timeLimit(.minutes(1)))
func channelsListAndCallAGatewayServersTools() async throws {
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent("woven-gateway-\(UUID().uuidString)")
  let library = try await Library.open(folder: folder, machineName: "Host")
  let secrets = try await Secrets.open(library: library, store: FileSecretStore(file: folder.appendingPathComponent("secrets.json")))
  let gateway = GatewayService(library: library, secrets: secrets)
  // Answers each request by its id, with a tool list and a result holding its ANSWER variable.
  let script = #"""
  while read line; do
    id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9]*\).*/\1/p')
    [ -n "$id" ] && printf '%s\n' "{\"jsonrpc\":\"2.0\",\"id\":$id,\"result\":{\"tools\":[{\"name\":\"find\",\"inputSchema\":{\"type\":\"object\"}}],\"content\":[{\"type\":\"text\",\"text\":\"$ANSWER\"}]}}"
  done
  """#
  try await gateway.store.save(SaveGatewayServer(
    server: GatewayServer(name: "lookup", transport: .command(command: "/bin/sh", arguments: ["-c", script],
                                                              environment: [GatewayValue(name: "ANSWER", isSecret: true)])),
    secrets: ["ANSWER": "from the gateway"]))
  try await gateway.store.setEnabled(true)
  let channels = GatewayChannels(gateway: gateway) {}

  let listed = await channels.list()["servers"]
  #expect(listed?.array?.first?["server"]?.string == "lookup")
  #expect(listed?.array?.first?["tools"]?.array?.first?["name"]?.string == "find")
  let result = await channels.call(server: "lookup", name: "find", arguments: .object([:]))
  #expect(result["content"]?.array?.first?["text"]?.string == "from the gateway")

  try await gateway.store.setEnabled(false)
  #expect(await channels.list()["servers"] == .array([]))

  // A sign-out outlasts a refreshed sign-in that another machine saves later.
  try await gateway.store.signIn("lookup", GatewayToken(
    accessToken: "a", refreshToken: "r", tokenEndpoint: "https://id.example/token", issuer: "https://id.example",
    clientID: "c", configuredClient: false, basicAuth: false, url: "https://lookup.example/mcp"))
  var refreshed = try #require(await gateway.store.token("lookup"))
  try await gateway.store.signOut("lookup")
  refreshed.accessToken = "b"
  try await secrets.setSecret(GatewayStore.secretPrefix + "token.lookup", try JSONEncoder().encode(refreshed))
  #expect(await gateway.store.token("lookup") == nil)
}
