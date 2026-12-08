import Foundation
import WovenProtocol

// Workspaces and their folders. A workspace is one name in the sidebar; each of its
// folders is a directory on one machine. On each machine the folder chosen last is the
// one new chats there use; the others stay, so their chats stay in the workspace.

extension Library {
  /// Every workspace in sidebar order, with its folders. `online`: the machines that can
  /// be reached now, which decide where a new chat in each starts.
  public func workspaces(online: Set<String> = []) async throws -> [Workspace] {
    try await read { db in
      let folders = Dictionary(grouping: Self.linkedFolders(try db.query("SELECT * FROM folders WHERE deleted = 0")),
                               by: \.folder.workspaceID)
      return try db.query("SELECT * FROM workspaces WHERE deleted = 0 ORDER BY position, name, id").map { row in
        Self.workspace(row, folders: folders[row.text("id") ?? ""] ?? [], online: online)
      }
    }
  }

  public func workspace(_ id: String, online: Set<String> = []) async throws -> Workspace? {
    try await read { db in
      guard let row = try db.query("SELECT * FROM workspaces WHERE id = ? AND deleted = 0", [.text(id)]).first else {
        return nil
      }
      let folders = Self.linkedFolders(try db.query("SELECT * FROM folders WHERE workspace_id = ? AND deleted = 0", [.text(id)]))
      return Self.workspace(row, folders: folders, online: online)
    }
  }

  /// Every folder, or one machine's.
  public func folders(machineID: String? = nil) async throws -> [Folder] {
    try await read { db in
      let all = Self.folders(try db.query("SELECT * FROM folders WHERE deleted = 0 ORDER BY created_at, id"))
      return machineID.map { machine in all.filter { $0.machineID == machine } } ?? all
    }
  }

  public func folder(_ id: String) async throws -> Folder? {
    try await read { db in
      guard let row = try db.query("SELECT * FROM folders WHERE id = ? AND deleted = 0", [.text(id)]).first else { return nil }
      // Whether it is current depends on the workspace's other folders on its machine.
      return Self.folders(try db.query(
        "SELECT * FROM folders WHERE workspace_id = ? AND machine_id = ? AND deleted = 0",
        [.text(row.text("workspace_id") ?? ""), .text(row.text("machine_id") ?? "")])).first { $0.id == id }
    }
  }

  /// The folder a new session in the workspace uses on `machineID`.
  public func currentFolder(of workspaceID: String, on machineID: String) async throws -> Folder? {
    try await workspace(workspaceID)?.current(on: machineID)
  }

  /// A folder on this machine at `path`. With `workspaceID` it joins that workspace as
  /// the current folder here; without, it starts a new workspace named `name`, after
  /// every other. A directory that is already a folder here is that folder, chosen
  /// again; its workspace, if another, joins `workspaceID` with all its devices.
  /// `managed` says the server made `path` for it.
  public func createFolder(name: String, path: String, managed: Bool = false, workspaceID: String? = nil) async throws -> Folder {
    let machineID = machineID
    let id = try await write { writer -> String in
      let now = SQLValue.integer(Self.millis(Self.now()))
      if let existing = try writer.db.query("SELECT * FROM folders WHERE machine_id = ? AND path = ? AND deleted = 0",
                                            [.text(machineID), .text(path)]).first,
         let existingID = existing.text("id") {
        if let workspaceID {
          let from = existing.text("workspace_id") ?? ""
          if from != workspaceID { try Self.join(from, into: workspaceID, writer) }
          try writer.put("folders", id: existingID, ["chosen_at": now])
        }
        return existingID
      }
      let workspace: String
      if let workspaceID {
        guard let row = try writer.row("workspaces", workspaceID), !row.bool("deleted") else {
          throw LibraryError(.notFound, "No workspace \(workspaceID).")
        }
        workspace = workspaceID
      } else {
        workspace = UUID().uuidString.lowercased()
        try writer.put("workspaces", id: workspace, [
          "name": .text(name), "position": .integer(try Self.nextPosition(writer)), "created_at": now,
        ])
      }
      let id = UUID().uuidString.lowercased()
      try writer.put("folders", id: id, [
        "machine_id": .text(machineID), "workspace_id": .text(workspace), "path": .text(path),
        "managed": .integer(managed ? 1 : 0), "linked_at": now, "chosen_at": now, "created_at": now,
      ])
      return id
    }
    guard let folder = try await folder(id) else { throw LibraryError(.notFound, "No folder \(id).") }
    return folder
  }

  /// Changes a workspace's name, pin or default device; nil leaves a field, and a
  /// default of `.some(nil)` goes back to its first device.
  public func updateWorkspace(_ id: String, name: String? = nil, pinned: Bool? = nil,
                              defaultMachineID: String?? = nil) async throws {
    var values: [String: SQLValue] = [:]
    if let name { values["name"] = .text(name) }
    if let pinned { values["pinned"] = .integer(pinned ? 1 : 0) }
    if let defaultMachineID { values["default_machine_id"] = defaultMachineID.map(SQLValue.text) ?? .null }
    let requested = values
    try await write { writer in
      guard let row = try writer.row("workspaces", id), !row.bool("deleted") else {
        throw LibraryError(.notFound, "No workspace \(id).")
      }
      let changes = requested.filter { row[$0.key] != $0.value }
      if !changes.isEmpty { try writer.put("workspaces", id: id, changes) }
    }
  }

  /// Numbers the workspaces in this order.
  public func orderWorkspaces(_ ids: [String]) async throws {
    try await write { writer in
      for (position, id) in ids.enumerated() {
        guard let row = try writer.row("workspaces", id), !row.bool("deleted"),
              row.integer("position") != Int64(position) else { continue }
        try writer.put("workspaces", id: id, ["position": .integer(Int64(position))])
      }
    }
  }

  /// Takes `machineID`'s folders out of the workspace into a new one of the same name;
  /// the scheduled tasks that run in them go too. Its notes and apps stay. A
  /// workspace's only device stays.
  public func unlinkDevice(_ machineID: String, from workspaceID: String) async throws {
    try await write { writer in
      guard let row = try writer.row("workspaces", workspaceID), !row.bool("deleted") else {
        throw LibraryError(.notFound, "No workspace \(workspaceID).")
      }
      let folders = try writer.db.query("SELECT id, machine_id FROM folders WHERE workspace_id = ? AND deleted = 0",
                                        [.text(workspaceID)])
      let leaving = folders.filter { $0.text("machine_id") == machineID }.compactMap { $0.text("id") }
      guard !leaving.isEmpty else { throw LibraryError(.notFound, "That device is not in this workspace.") }
      guard leaving.count < folders.count else { throw LibraryError(.invalid, "A workspace keeps its only device.") }
      let now = SQLValue.integer(Self.millis(Self.now()))
      let separate = UUID().uuidString.lowercased()
      try writer.put("workspaces", id: separate, [
        "name": row["name"] ?? .text(""), "position": .integer(try Self.nextPosition(writer)), "created_at": now,
      ])
      for id in leaving { try writer.put("folders", id: id, ["workspace_id": .text(separate), "linked_at": now]) }
      if row.text("default_machine_id") == machineID {
        try writer.put("workspaces", id: workspaceID, ["default_machine_id": .null])
      }
    }
  }

  /// Removes a workspace and its folders. Its chats, notes and apps stay, in no workspace.
  public func deleteWorkspace(_ id: String) async throws {
    try await delete("workspaces", id: id)
  }

  /// Changes the other directories on a folder's machine its agents may use.
  public func setFolderReferences(_ id: String, _ references: [String]) async throws -> Folder {
    let value = SQLValue.text(String(decoding: try Wire.encoder.encode(Array(Set(references)).sorted()), as: UTF8.self))
    try await write { writer in
      guard let row = try writer.row("folders", id), !row.bool("deleted") else { throw LibraryError(.notFound, "No folder \(id).") }
      if row["other_directories"] != value { try writer.put("folders", id: id, ["other_directories": value]) }
    }
    guard let folder = try await folder(id) else { throw LibraryError(.notFound, "No folder \(id).") }
    return folder
  }

  public func deleteFolder(_ id: String) async throws {
    try await delete("folders", id: id)
  }

  // MARK: Helpers

  /// Moves workspace `from`'s folders, with their chats and scheduled tasks, and its
  /// notes and apps into `into`, and removes `from`. On the devices `into` already has, its current folders stay current.
  private static func join(_ from: String, into: String, _ writer: Writer) throws {
    guard let target = try writer.row("workspaces", into), !target.bool("deleted") else {
      throw LibraryError(.notFound, "No workspace \(into).")
    }
    let held = Set(try writer.db.query("SELECT machine_id FROM folders WHERE workspace_id = ? AND deleted = 0",
                                       [.text(into)]).compactMap { $0.text("machine_id") })
    let now = SQLValue.integer(millis(Self.now()))
    for folder in try writer.db.query("SELECT id, machine_id FROM folders WHERE workspace_id = ? AND deleted = 0",
                                      [.text(from)]) {
      guard let id = folder.text("id") else { continue }
      var values: [String: SQLValue] = ["workspace_id": .text(into), "linked_at": now]
      if held.contains(folder.text("machine_id") ?? "") { values["chosen_at"] = .integer(0) }
      try writer.put("folders", id: id, values)
    }
    for id in try writer.db.query("SELECT id FROM artifacts WHERE workspace_id = ? AND deleted = 0",
                                  [.text(from)]).compactMap({ $0.text("id") }) {
      try writer.put("artifacts", id: id, ["workspace_id": .text(into)])
    }
    if target.text("default_machine_id") == nil, let source = try writer.row("workspaces", from),
       let defaultMachine = source.text("default_machine_id") {
      try writer.put("workspaces", id: into, ["default_machine_id": .text(defaultMachine)])
    }
    try writer.delete("workspaces", id: from)
  }

  private static func nextPosition(_ writer: Writer) throws -> Int64 {
    let last = try writer.db.query("SELECT MAX(position) AS last FROM workspaces WHERE deleted = 0").first?.integer("last")
    return last.map { $0 + 1 } ?? 0
  }

  /// Folders from their rows, each marked current when it is the one chosen last among
  /// its workspace's folders on its machine.
  private static func folders(_ rows: [Row]) -> [Folder] {
    linkedFolders(rows).map(\.folder)
  }

  /// Folders from their rows, each with when it joined its workspace.
  private static func linkedFolders(_ rows: [Row]) -> [(folder: Folder, linked: Int64)] {
    var current: [String: (chosen: Int64, id: String)] = [:]
    for row in rows {
      let key = (row.text("workspace_id") ?? "") + "\n" + (row.text("machine_id") ?? "")
      let candidate = (chosen: row.integer("chosen_at") ?? 0, id: row.text("id") ?? "")
      if let best = current[key], (best.chosen, best.id) >= (candidate.chosen, candidate.id) { continue }
      current[key] = candidate
    }
    return rows.map { row in
      let key = (row.text("workspace_id") ?? "") + "\n" + (row.text("machine_id") ?? "")
      return (Folder(
        id: row.text("id") ?? "", machineID: row.text("machine_id") ?? "", workspaceID: row.text("workspace_id") ?? "",
        path: row.text("path") ?? "", managed: row.bool("managed"),
        references: (try? Wire.decoder.decode([String].self, from: Data((row.text("other_directories") ?? "[]").utf8))) ?? [],
        current: current[key]?.id == row.text("id"), createdAt: row.date("created_at")),
              row.integer("linked_at") ?? 0)
    }
  }

  /// A workspace with its folders ordered: devices in the order they joined, and on each
  /// the current folder first, then the earlier ones, newest first.
  private static func workspace(_ row: Row, folders: [(folder: Folder, linked: Int64)], online: Set<String>) -> Workspace {
    var joined: [String: Int64] = [:]
    for (folder, linked) in folders where linked < (joined[folder.machineID] ?? .max) { joined[folder.machineID] = linked }
    let ordered = folders.map(\.folder).sorted {
      if $0.machineID != $1.machineID {
        return (joined[$0.machineID] ?? 0, $0.machineID) < (joined[$1.machineID] ?? 0, $1.machineID)
      }
      if $0.current != $1.current { return $0.current }
      return ($0.createdAt, $0.id) > ($1.createdAt, $1.id)
    }
    var workspace = Workspace(
      id: row.text("id") ?? "", name: row.text("name") ?? "", pinned: row.bool("pinned"),
      position: Int(row.integer("position") ?? 0), defaultMachineID: row.text("default_machine_id"),
      folders: ordered, createdAt: row.date("created_at"))
    let devices = workspace.machineIDs
    let chosen = workspace.defaultMachineID.flatMap { devices.contains($0) ? $0 : nil } ?? devices.first
    workspace.preferredMachineID = chosen.flatMap { online.contains($0) ? $0 : nil }
      ?? devices.first(where: online.contains) ?? chosen
    return workspace
  }
}
