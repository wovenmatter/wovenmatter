import Foundation
import WovenProtocol

// Workspaces and their folders. A workspace is one name in the sidebar; each of its
// folders is a directory on one machine. On each machine the folder chosen last is the
// one new chats there use; the others stay, so their chats stay in the workspace.
//
// A workspace that joins another is kept, with a `workspace_joins` row pointing at it,
// rather than deleted: a deletion would take its folders with it on a machine that
// receives it before the folders' moves, and a folder or note filed there by a machine
// that has not synced the join still belongs to the workspace it joined. Notes and apps
// are never rewritten for a join; they are read through it.

extension Library {
  /// Every workspace in sidebar order, with its folders. `online`: the machines that can
  /// be reached now, which decide where a new chat in each starts.
  public func workspaces(online: Set<String> = []) async throws -> [Workspace] {
    try await read { db in
      let map = try WorkspaceMap(db)
      let folders = Dictionary(grouping: Self.linkedFolders(try Self.folderRows(db), map), by: \.folder.workspaceID)
      return try db.query("SELECT * FROM workspaces WHERE deleted = 0 ORDER BY position, name, id").compactMap { row in
        guard let id = row.text("id"), map.live(id) == id else { return nil }
        return Self.workspace(row, folders: folders[id] ?? [], online: online)
      }
    }
  }

  /// A workspace, or the one it joined.
  public func workspace(_ id: String, online: Set<String> = []) async throws -> Workspace? {
    try await read { db in
      let map = try WorkspaceMap(db)
      guard let live = map.live(id),
            let row = try db.query("SELECT * FROM workspaces WHERE id = ?", [.text(live)]).first else { return nil }
      let folders = Self.linkedFolders(try Self.folderRows(db), map).filter { $0.folder.workspaceID == live }
      return Self.workspace(row, folders: folders, online: online)
    }
  }

  public func folder(_ id: String) async throws -> Folder? {
    try await read { db in
      guard let row = try db.query("SELECT machine_id FROM folders WHERE id = ? AND deleted = 0", [.text(id)]).first else {
        return nil
      }
      // Whether it is current depends on the workspace's other folders on its machine.
      let rows = try db.query("SELECT * FROM folders WHERE machine_id = ? AND deleted = 0", [.text(row.text("machine_id") ?? "")])
      return Self.linkedFolders(rows, try WorkspaceMap(db)).first { $0.folder.id == id }?.folder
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
      let map = try WorkspaceMap(writer.db)
      let now = Self.millis(Self.now())
      let target = try workspaceID.map { given in
        guard let live = map.live(given) else { throw LibraryError(.notFound, "No workspace \(given).") }
        return live
      }
      func newWorkspace() throws -> String {
        let id = UUID().uuidString.lowercased()
        try writer.put("workspaces", id: id, [
          "name": .text(name), "position": .integer(try Self.nextPosition(writer, map)), "created_at": .integer(now),
        ])
        return id
      }
      if let existing = try writer.db.query("SELECT * FROM folders WHERE machine_id = ? AND path = ? AND deleted = 0",
                                            [.text(machineID), .text(path)]).first,
         let existingID = existing.text("id") {
        let from = map.live(existing.text("workspace_id") ?? "")
        // A folder whose workspace is gone joins the one asked for, or starts its own.
        var chosenIn = target
        if let from, let target, from != target {
          try Self.join(from, into: target, map, writer)
        } else if from == nil {
          let into = try target ?? newWorkspace()
          try writer.put("folders", id: existingID, ["workspace_id": .text(into), "linked_at": .integer(now)])
          chosenIn = into
        }
        if let chosenIn {
          try writer.put("folders", id: existingID,
                         ["chosen_at": .integer(try Self.nextChoice(chosenIn, on: machineID, now: now, map, writer))])
        }
        return existingID
      }
      let workspace = try target ?? newWorkspace()
      let id = UUID().uuidString.lowercased()
      try writer.put("folders", id: id, [
        "machine_id": .text(machineID), "workspace_id": .text(workspace), "path": .text(path),
        "managed": .integer(managed ? 1 : 0), "linked_at": .integer(now),
        "chosen_at": .integer(try Self.nextChoice(workspace, on: machineID, now: now, map, writer)),
        "created_at": .integer(now),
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
      guard let live = try WorkspaceMap(writer.db).live(id), let row = try writer.row("workspaces", live) else {
        throw LibraryError(.notFound, "No workspace \(id).")
      }
      let changes = requested.filter { row[$0.key] != $0.value }
      if !changes.isEmpty { try writer.put("workspaces", id: live, changes) }
    }
  }

  /// Numbers the workspaces in this order.
  public func orderWorkspaces(_ ids: [String]) async throws {
    try await write { writer in
      let map = try WorkspaceMap(writer.db)
      // Workspaces that have joined another are no longer shown, so they hold no place.
      let live = ids.filter { map.live($0) == $0 }
      for (position, id) in live.enumerated() {
        guard let row = try writer.row("workspaces", id), row.integer("position") != Int64(position) else { continue }
        try writer.put("workspaces", id: id, ["position": .integer(Int64(position))])
      }
    }
  }

  /// Takes `machineID`'s folders out of the workspace into a new one of the same name;
  /// the scheduled tasks that run in them go too. Its notes and apps stay. A
  /// workspace's only device stays.
  public func unlinkDevice(_ machineID: String, from workspaceID: String) async throws {
    try await write { writer in
      let map = try WorkspaceMap(writer.db)
      guard let live = map.live(workspaceID), let row = try writer.row("workspaces", live) else {
        throw LibraryError(.notFound, "No workspace \(workspaceID).")
      }
      let folders = try Self.members(of: live, map, writer.db)
      let leaving = folders.filter { $0.text("machine_id") == machineID }.compactMap { $0.text("id") }
      guard !leaving.isEmpty else { throw LibraryError(.notFound, "That device is not in this workspace.") }
      guard leaving.count < folders.count else { throw LibraryError(.invalid, "A workspace keeps its only device.") }
      let now = SQLValue.integer(Self.millis(Self.now()))
      let separate = UUID().uuidString.lowercased()
      try writer.put("workspaces", id: separate, [
        "name": row["name"] ?? .text(""), "position": .integer(try Self.nextPosition(writer, map)), "created_at": now,
      ])
      for id in leaving { try writer.put("folders", id: id, ["workspace_id": .text(separate), "linked_at": now]) }
      if row.text("default_machine_id") == machineID {
        try writer.put("workspaces", id: live, ["default_machine_id": .null])
      }
    }
  }

  /// Removes a workspace, the ones that joined it, and their folders. Their chats,
  /// notes and apps stay, in no workspace. One that has itself joined another is not
  /// removed: the person removed what it was, not what it joined.
  public func deleteWorkspace(_ id: String) async throws {
    try await write { writer in
      let map = try WorkspaceMap(writer.db)
      guard let live = map.live(id) else { return }
      guard live == id else { throw LibraryError(.invalid, "That workspace has joined another.") }
      for workspace in map.ids where map.live(workspace) == live { try writer.delete("workspaces", id: workspace) }
    }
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

  /// Deletes a folder. With `workspaceID`, only while it is still in that workspace.
  public func deleteFolder(_ id: String, in workspaceID: String? = nil) async throws {
    try await write { writer in
      guard let row = try writer.row("folders", id), !row.bool("deleted") else { return }
      if let workspaceID {
        let map = try WorkspaceMap(writer.db)
        guard map.live(workspaceID) == workspaceID, map.live(row.text("workspace_id") ?? "") == workspaceID else {
          throw LibraryError(.invalid, "That folder is no longer in this workspace.")
        }
      }
      try writer.delete("folders", id: id)
    }
  }

  // MARK: Helpers

  /// Moves workspace `from`'s folders, with their chats and scheduled tasks, into `into`,
  /// and records that `from` joined it, which brings its notes and apps along without
  /// writing them. On the devices `into` already has, its current folders stay current.
  private static func join(_ from: String, into: String, _ map: WorkspaceMap, _ writer: Writer) throws {
    guard let target = try writer.row("workspaces", into) else { throw LibraryError(.notFound, "No workspace \(into).") }
    let held = Set(try members(of: into, map, writer.db).compactMap { $0.text("machine_id") })
    let now = SQLValue.integer(millis(Self.now()))
    for folder in try members(of: from, map, writer.db) {
      guard let id = folder.text("id") else { continue }
      var values: [String: SQLValue] = ["workspace_id": .text(into), "linked_at": now]
      if held.contains(folder.text("machine_id") ?? "") { values["chosen_at"] = .integer(0) }
      try writer.put("folders", id: id, values)
    }
    if target.text("default_machine_id") == nil,
       let defaultMachine = try writer.row("workspaces", from)?.text("default_machine_id") {
      try writer.put("workspaces", id: into, ["default_machine_id": .text(defaultMachine)])
    }
    try writer.put("workspace_joins", id: from, ["target": .text(into)])
  }

  /// The live folder rows filed in `workspace`, or in a workspace that joined it.
  private static func members(of workspace: String, _ map: WorkspaceMap, _ db: Connection) throws -> [Row] {
    try folderRows(db).filter { map.live($0.text("workspace_id") ?? "") == workspace }
  }

  private static func folderRows(_ db: Connection) throws -> [Row] {
    try db.query("SELECT * FROM folders WHERE deleted = 0")
  }

  private static func nextPosition(_ writer: Writer, _ map: WorkspaceMap) throws -> Int64 {
    let last = try writer.db.query("SELECT id, position FROM workspaces WHERE deleted = 0")
      .filter { row in row.text("id").map { map.live($0) == $0 } ?? false }
      .compactMap { $0.integer("position") }.max()
    return last.map { $0 + 1 } ?? 0
  }

  /// When a folder chosen now on `machineID` in `workspace` was chosen: after every
  /// earlier choice there, even when this machine's clock has gone back.
  private static func nextChoice(_ workspace: String, on machineID: String, now: Int64, _ map: WorkspaceMap,
                                 _ writer: Writer) throws -> Int64 {
    let latest = try members(of: workspace, map, writer.db)
      .filter { $0.text("machine_id") == machineID }.compactMap { $0.integer("chosen_at") }.max() ?? 0
    return max(now, latest + 1)
  }

  /// Folders from their rows, each in its live workspace (empty when that is gone),
  /// marked current when it is the one chosen last among its workspace's folders on
  /// its machine, and with when it joined its workspace.
  private static func linkedFolders(_ rows: [Row], _ map: WorkspaceMap) -> [(folder: Folder, linked: Int64)] {
    let resolved = rows.map { (row: $0, workspace: map.live($0.text("workspace_id") ?? "") ?? "") }
    var current: [String: (chosen: Int64, id: String)] = [:]
    for (row, workspace) in resolved {
      let key = workspace + "\n" + (row.text("machine_id") ?? "")
      let candidate = (chosen: row.integer("chosen_at") ?? 0, id: row.text("id") ?? "")
      if let best = current[key], (best.chosen, best.id) >= (candidate.chosen, candidate.id) { continue }
      current[key] = candidate
    }
    return resolved.map { row, workspace in
      let key = workspace + "\n" + (row.text("machine_id") ?? "")
      return (Folder(
        id: row.text("id") ?? "", machineID: row.text("machine_id") ?? "", workspaceID: workspace,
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

/// Which workspace each workspace id stands for now: itself, the one it joined, or
/// none once removed. Two that joined each other at once on different machines both
/// stand for the one with the lower id, so every library agrees.
struct WorkspaceMap {
  private var mergedInto: [String: String?] = [:]
  private(set) var names: [String: String] = [:]

  init(_ db: Connection) throws {
    var joins: [String: String] = [:]
    for row in try db.query("SELECT id, target FROM workspace_joins WHERE deleted = 0") {
      if let id = row.text("id"), let target = row.text("target") { joins[id] = target }
    }
    for row in try db.query("SELECT id, name FROM workspaces WHERE deleted = 0") {
      guard let id = row.text("id") else { continue }
      mergedInto[id] = .some(joins[id])
      names[id] = row.text("name") ?? ""
    }
  }

  var ids: [String] { Array(mergedInto.keys) }

  func live(_ id: String) -> String? {
    var path: [String] = []
    var at = id
    while let next = mergedInto[at] {
      if let start = path.firstIndex(of: at) { return path[start...].min() }
      path.append(at)
      guard let next else { return at }
      at = next
    }
    return nil
  }
}
