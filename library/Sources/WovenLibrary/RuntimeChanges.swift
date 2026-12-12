import WovenProtocol

extension Library {
  /// Local and synced changes that can alter Pi Durable's catalog on this machine.
  /// Uses the changed indexes and never opens a credential. Deletions count too.
  public func piCatalogChanged(after: Int64) async throws -> Bool {
    let machineID = machineID
    return try await read { db in
      try !db.query("""
        SELECT 1 FROM settings WHERE changed > ?1 AND id IN
          ('piDurable', 'piDurable.' || ?2, 'agentDefaults.piDurable', 'agentDefaults.piDurable.' || ?2)
        UNION ALL SELECT 1 FROM sealed_secrets WHERE changed > ?1 AND machine_id = ?2
          AND name NOT IN ('github-ssh-key', 'github-token') AND name NOT GLOB 'mcp-gateway.*' LIMIT 1
        """, [.integer(after), .text(machineID)]).isEmpty
    }
  }
}
