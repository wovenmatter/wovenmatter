import Foundation
import WovenProtocol

// Workspaces and their folders. A workspace is one name in the sidebar; each of its
// folders is a directory on one machine. On each machine the folder chosen last is the
// one new chats there use; the others stay, so their chats stay in the workspace.
//
// A workspace that joins another is kept, with a `workspace_joins` row pointing at it,
// and nothing filed in it is rewritten: its folders, notes and apps are read through
// the join. So a deletion of the target never takes them, a folder or note filed there
// by a machine that has not synced the join still lands in the target, and no edit of
// a folder can undo the join. A join into a workspace removed meanwhile does not hold:
// the workspace stays as it was.
//
// Every write here is one a person or agent asked for, except `settleWorkspaces`, which
// any server may run after a sync and which writes the same rows wherever it runs.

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
      let rows = try Self.folderRows(db).filter { $0.text("machine_id") == row.text("machine_id") }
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
        var map = map
        if let from, let target, from != target {
          try Self.join(from, into: target, now: now, writer)
          map = try WorkspaceMap(writer.db)
        } else if from == nil {
          let into = try target ?? newWorkspace()
          try writer.put("folders", id: existingID, ["workspace_id": .text(into), "linked_at": .integer(now)])
          chosenIn = into
        }
        if let chosenIn {
          // Only the choice is written: a folder read through a join stays where it is
          // filed, so removing the workspace it joined never takes it.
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

  /// Takes `machineID`'s folders out of the workspace into a new one of the same name.
  /// Its notes, apps and scheduled tasks stay. A workspace's only device stays.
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
      let kept = folders.filter { $0.text("machine_id") != machineID }.compactMap { $0.text("id") }.sorted()
      try writer.put("workspaces", id: separate, [
        "name": row["name"] ?? .text(""), "position": .integer(try Self.nextPosition(writer, map)), "split_from": .text(live),
        "split_kept": .text(String(decoding: try Wire.encoder.encode(kept), as: UTF8.self)), "created_at": now,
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
      if try writer.row("folder_references", id)?["directories"] != value {
        try writer.put("folder_references", id: id, ["folder_id": .text(id), "directories": value])
      }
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

  /// Puts right what writes made apart leave behind. Two devices that each unlinked the
  /// other at once leave the workspace with no folders and each device in a workspace
  /// split from it. That is known for certain only once the folders every unlink kept
  /// are each seen in another of the splits. Then the first of those splits, by id,
  /// joins the workspace back, so its notes and apps keep a device. Every server that
  /// runs it writes the same; servers run it after a whole pull, never on part of one.
  public func settleWorkspaces() async throws {
    try await write { writer in
      let map = try WorkspaceMap(writer.db)
      let rows = try Self.folderRows(writer.db)
      let placed = Dictionary(rows.compactMap { row in row.text("id").map { ($0, map.live(row.text("workspace_id") ?? "")) } },
                              uniquingKeysWith: { first, _ in first })
      let filed = Set(placed.values.compactMap { $0 })
      var splits: [String: [(id: String, kept: [String])]] = [:]
      for row in try writer.db.query("SELECT id, split_from, split_kept FROM workspaces WHERE deleted = 0 AND split_from IS NOT NULL") {
        guard let id = row.text("id"), map.live(id) == id, filed.contains(id), let from = row.text("split_from"),
              map.live(from) == from, !filed.contains(from) else { continue }
        let kept = (try? Wire.decoder.decode([String].self, from: Data((row.text("split_kept") ?? "[]").utf8))) ?? []
        splits[from, default: []].append((id, kept))
      }
      for (empty, list) in splits.sorted(by: { $0.key < $1.key }) {
        let ids = Set(list.map(\.id))
        // Every unlink's kept folders went out with another unlink: none saw the others.
        let crossed = list.count > 1 && list.allSatisfy { split in
          !split.kept.isEmpty && split.kept.allSatisfy { folder in
            guard case let workspace?? = placed[folder] else { return false }
            return workspace != split.id && ids.contains(workspace)
          }
        }
        guard crossed, let first = ids.min() else { continue }
        try Self.join(first, into: empty, now: Self.millis(Self.now()), writer)
      }
    }
  }

  // MARK: Helpers

  /// Records that workspace `from` joined `into`, which brings its folders, with their
  /// chats, and its notes, apps and scheduled tasks along without writing them. On the
  /// devices `into` already has, its current folders stay current.
  private static func join(_ from: String, into: String, now: Int64, _ writer: Writer) throws {
    guard let target = try writer.row("workspaces", into) else { throw LibraryError(.notFound, "No workspace \(into).") }
    if target.text("default_machine_id") == nil,
       let defaultMachine = try writer.row("workspaces", from)?.text("default_machine_id") {
      try writer.put("workspaces", id: into, ["default_machine_id": .text(defaultMachine)])
    }
    try writer.put("workspace_joins", id: from, ["target": .text(into), "joined_at": .integer(now)])
  }

  /// The live folder rows filed in `workspace`, or in a workspace that joined it.
  private static func members(of workspace: String, _ map: WorkspaceMap, _ db: Connection) throws -> [Row] {
    try folderRows(db).filter { map.live($0.text("workspace_id") ?? "") == workspace }
  }

  private static func folderRows(_ db: Connection) throws -> [Row] {
    try db.query("""
      SELECT f.*, r.directories AS refs FROM folders f
      LEFT JOIN folder_references r ON r.id = f.id AND r.deleted = 0
      WHERE f.deleted = 0
      """)
  }

  private static func nextPosition(_ writer: Writer, _ map: WorkspaceMap) throws -> Int64 {
    let last = try writer.db.query("SELECT id, position FROM workspaces WHERE deleted = 0")
      .filter { row in row.text("id").map { map.live($0) == $0 } ?? false }
      .compactMap { $0.integer("position") }.max()
    return last.map { $0 + 1 } ?? 0
  }

  /// When a folder chosen now on `machineID` in `workspace` was chosen: after every
  /// earlier choice there and every join that brought its folders, even when a clock
  /// has gone back or another machine's runs ahead.
  private static func nextChoice(_ workspace: String, on machineID: String, now: Int64, _ map: WorkspaceMap,
                                 _ writer: Writer) throws -> Int64 {
    let members = try members(of: workspace, map, writer.db)
    let chosen = members.filter { $0.text("machine_id") == machineID }.compactMap { $0.integer("chosen_at") }.max() ?? 0
    let joined = members.compactMap { map.resolve($0.text("workspace_id") ?? "")?.joinedAt }.max() ?? 0
    return max(now, chosen + 1, joined + 1)
  }

  /// Folders from their rows, each in its live workspace (empty when that is gone), with
  /// when it joined that workspace, and marked current when it is the one chosen last
  /// on its machine among the workspace's folders. A folder read through a join and not
  /// chosen since comes after the rest, the fewer joins away the earlier, so a join
  /// leaves the current folders as they were on the devices the target already had.
  private static func linkedFolders(_ rows: [Row], _ map: WorkspaceMap) -> [(folder: Folder, linked: Int64)] {
    let resolved = rows.map { row in
      (row: row, place: map.resolve(row.text("workspace_id") ?? "") ?? WorkspaceMap.Place(live: "", hops: 0, joinedAt: 0))
    }
    var current: [String: (fresh: Int, hops: Int, chosen: Int64, id: String)] = [:]
    for (row, place) in resolved {
      let key = place.live + "\n" + (row.text("machine_id") ?? "")
      let chosen = row.integer("chosen_at") ?? 0
      let fresh = place.hops == 0 || chosen > place.joinedAt
      let candidate = (fresh: fresh ? 1 : 0, hops: fresh ? 0 : -place.hops, chosen: chosen, id: row.text("id") ?? "")
      if let best = current[key], (best.fresh, best.hops, best.chosen, best.id) >= candidate { continue }
      current[key] = candidate
    }
    return resolved.map { row, place in
      let key = place.live + "\n" + (row.text("machine_id") ?? "")
      return (Folder(
        id: row.text("id") ?? "", machineID: row.text("machine_id") ?? "", workspaceID: place.live,
        path: row.text("path") ?? "", managed: row.bool("managed"),
        references: (try? Wire.decoder.decode([String].self, from: Data((row.text("refs") ?? "[]").utf8))) ?? [],
        current: current[key]?.id == row.text("id"), createdAt: row.date("created_at")),
              max(row.integer("linked_at") ?? 0, place.joinedAt))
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

/// Which workspace each workspace id stands for now: itself, the one it joined (and so
/// on), or none once removed. A join into a workspace that is gone does not hold. Two
/// that joined each other at once on different machines both stand for the one with
/// the lower id, so every library agrees.
struct WorkspaceMap {
  /// Where an id is read: the live workspace, how many joins away, and when the latest
  /// of those joins was made (0 for none).
  struct Place {
    var live: String
    var hops: Int
    var joinedAt: Int64
  }

  private var joins: [String: (target: String, at: Int64)] = [:]
  private var present: Set<String> = []
  private(set) var names: [String: String] = [:]

  init(_ db: Connection) throws {
    for row in try db.query("SELECT id, name FROM workspaces WHERE deleted = 0") {
      guard let id = row.text("id") else { continue }
      present.insert(id)
      names[id] = row.text("name") ?? ""
    }
    for row in try db.query("SELECT id, target, joined_at FROM workspace_joins WHERE deleted = 0") {
      if let id = row.text("id"), let target = row.text("target") { joins[id] = (target, row.integer("joined_at") ?? 0) }
    }
  }

  var ids: [String] { Array(present) }

  func live(_ id: String) -> String? { resolve(id)?.live }

  func resolve(_ id: String) -> Place? {
    guard present.contains(id) else { return nil }
    var path = [id]
    var times: [Int64] = []
    while let join = joins[path.last!], present.contains(join.target) {
      if let start = path.firstIndex(of: join.target) {
        let lowest = path[start...].min()!
        let hops = path.firstIndex(of: lowest)!
        return Place(live: lowest, hops: hops, joinedAt: times.prefix(hops).max() ?? 0)
      }
      times.append(join.at)
      path.append(join.target)
    }
    return Place(live: path.last!, hops: path.count - 1, joinedAt: times.max() ?? 0)
  }
}
