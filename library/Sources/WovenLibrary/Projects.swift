import Foundation
import WovenProtocol

// Projects and their folders. A project is one name in the sidebar; each of its
// folders is a directory on one machine. On each machine the folder chosen last is the
// one new chats there use; the others stay, so their chats stay in the project.
//
// A project that joins another is kept, with a `project_joins` row pointing at it,
// and nothing filed in it is rewritten: its folders, notes and apps are read through
// the join. So a deletion of the target never takes them, a folder or note filed there
// by a machine that has not synced the join still lands in the target, and no edit of
// a folder can undo the join. A join into a project removed meanwhile does not hold:
// the project stays as it was.
//
// Every write here is one a person or agent asked for, except `settleProjects`, which
// any server may run after a sync and which writes the same rows wherever it runs.

extension Library {
  /// Every project in sidebar order, with its folders. `online`: the machines that can
  /// be reached now, which decide where a new chat in each starts.
  public func projects(online: Set<String> = []) async throws -> [Project] {
    try await read { db in
      let map = try ProjectMap(db)
      let folders = Dictionary(grouping: Self.linkedFolders(try Self.folderRows(db), map), by: \.folder.projectID)
      return try db.query("SELECT * FROM projects WHERE deleted = 0 ORDER BY position, name, id").compactMap { row in
        guard let id = row.text("id"), map.live(id) == id else { return nil }
        return Self.project(row, folders: folders[id] ?? [], online: online)
      }
    }
  }

  /// A project, or the one it joined.
  public func project(_ id: String, online: Set<String> = []) async throws -> Project? {
    try await read { db in
      let map = try ProjectMap(db)
      guard let live = map.live(id),
            let row = try db.query("SELECT * FROM projects WHERE id = ?", [.text(live)]).first else { return nil }
      let folders = Self.linkedFolders(try Self.folderRows(db), map).filter { $0.folder.projectID == live }
      return Self.project(row, folders: folders, online: online)
    }
  }

  public func folder(_ id: String) async throws -> Folder? {
    try await read { db in
      guard let row = try db.query("SELECT machine_id FROM folders WHERE id = ? AND deleted = 0", [.text(id)]).first else {
        return nil
      }
      // Whether it is current depends on the project's other folders on its machine.
      let rows = try Self.folderRows(db).filter { $0.text("machine_id") == row.text("machine_id") }
      return Self.linkedFolders(rows, try ProjectMap(db)).first { $0.folder.id == id }?.folder
    }
  }

  /// The folder a new session in the project uses on `machineID`.
  public func currentFolder(of projectID: String, on machineID: String) async throws -> Folder? {
    try await project(projectID)?.current(on: machineID)
  }

  /// A folder on this machine at `path`. With `projectID` it joins that project as
  /// the current folder here; without, it starts a new project named `name`, after
  /// every other. A directory that is already a folder here is that folder, chosen
  /// again; its project, if another, joins `projectID` with all its devices.
  /// `managed` says the server made `path` for it.
  public func createFolder(name: String, path: String, managed: Bool = false, projectID: String? = nil) async throws -> Folder {
    let machineID = machineID
    let id = try await write { writer -> String in
      let map = try ProjectMap(writer.db)
      let now = Self.millis(Self.now())
      let target = try projectID.map { given in
        guard let live = map.live(given) else { throw LibraryError(.notFound, "No project \(given).") }
        return live
      }
      func newProject() throws -> String {
        let id = UUID().uuidString.lowercased()
        try writer.put("projects", id: id, [
          "name": .text(name), "position": .integer(try Self.nextPosition(writer, map)), "created_at": .integer(now),
        ])
        return id
      }
      if let existing = try writer.db.query("SELECT * FROM folders WHERE machine_id = ? AND path = ? AND deleted = 0",
                                            [.text(machineID), .text(path)]).first,
         let existingID = existing.text("id") {
        let from = map.live(existing.text("project_id") ?? "")
        // A folder whose project is gone joins the one asked for, or starts its own.
        var chosenIn = target
        var map = map
        if let from, let target, from != target {
          try Self.join(from, into: target, now: now, writer)
          map = try ProjectMap(writer.db)
        } else if from == nil {
          let into = try target ?? newProject()
          try writer.put("folders", id: existingID, ["project_id": .text(into), "linked_at": .integer(now)])
          chosenIn = into
        }
        if let chosenIn {
          // Only the choice is written: a folder read through a join stays where it is
          // filed, so removing the project it joined never takes it.
          try writer.put("folders", id: existingID,
                         ["chosen_at": .integer(try Self.nextChoice(chosenIn, on: machineID, now: now, map, writer))])
        }
        return existingID
      }
      let project = try target ?? newProject()
      let id = UUID().uuidString.lowercased()
      try writer.put("folders", id: id, [
        "machine_id": .text(machineID), "project_id": .text(project), "path": .text(path),
        "managed": .integer(managed ? 1 : 0), "linked_at": .integer(now),
        "chosen_at": .integer(try Self.nextChoice(project, on: machineID, now: now, map, writer)),
        "created_at": .integer(now),
      ])
      return id
    }
    guard let folder = try await folder(id) else { throw LibraryError(.notFound, "No folder \(id).") }
    return folder
  }

  /// Changes a project's name, pin or default device; nil leaves a field, and a
  /// default of `.some(nil)` goes back to its first device.
  public func updateProject(_ id: String, name: String? = nil, pinned: Bool? = nil,
                              defaultMachineID: String?? = nil) async throws {
    var values: [String: SQLValue] = [:]
    if let name { values["name"] = .text(name) }
    if let pinned { values["pinned"] = .integer(pinned ? 1 : 0) }
    if let defaultMachineID { values["default_machine_id"] = defaultMachineID.map(SQLValue.text) ?? .null }
    let requested = values
    try await write { writer in
      guard let live = try ProjectMap(writer.db).live(id), let row = try writer.row("projects", live) else {
        throw LibraryError(.notFound, "No project \(id).")
      }
      let changes = requested.filter { row[$0.key] != $0.value }
      if !changes.isEmpty { try writer.put("projects", id: live, changes) }
    }
  }

  /// Numbers the projects in this order.
  public func orderProjects(_ ids: [String]) async throws {
    try await write { writer in
      let map = try ProjectMap(writer.db)
      // Projects that have joined another are no longer shown, so they hold no place.
      let live = ids.filter { map.live($0) == $0 }
      for (position, id) in live.enumerated() {
        guard let row = try writer.row("projects", id), row.integer("position") != Int64(position) else { continue }
        try writer.put("projects", id: id, ["position": .integer(Int64(position))])
      }
    }
  }

  /// Takes `machineID`'s folders out of the project into a new one of the same name.
  /// Its notes, apps and scheduled tasks stay. A project's only device stays.
  public func unlinkDevice(_ machineID: String, from projectID: String) async throws {
    try await write { writer in
      let map = try ProjectMap(writer.db)
      guard let live = map.live(projectID), let row = try writer.row("projects", live) else {
        throw LibraryError(.notFound, "No project \(projectID).")
      }
      let folders = try Self.members(of: live, map, writer.db)
      let leaving = folders.filter { $0.text("machine_id") == machineID }.compactMap { $0.text("id") }
      guard !leaving.isEmpty else { throw LibraryError(.notFound, "That device is not in this project.") }
      guard leaving.count < folders.count else { throw LibraryError(.invalid, "A project keeps its only device.") }
      let now = SQLValue.integer(Self.millis(Self.now()))
      let separate = UUID().uuidString.lowercased()
      let kept = folders.filter { $0.text("machine_id") != machineID }.compactMap { $0.text("id") }.sorted()
      try writer.put("projects", id: separate, [
        "name": row["name"] ?? .text(""), "position": .integer(try Self.nextPosition(writer, map)), "split_from": .text(live),
        "split_kept": .text(String(decoding: try Wire.encoder.encode(kept), as: UTF8.self)), "created_at": now,
      ])
      for id in leaving { try writer.put("folders", id: id, ["project_id": .text(separate), "linked_at": now]) }
      if row.text("default_machine_id") == machineID {
        try writer.put("projects", id: live, ["default_machine_id": .null])
      }
    }
  }

  /// Removes a project, the ones that joined it, and their folders, and unsets
  /// where their new chats start. Their chats, notes and apps stay, in no project.
  /// One that has itself joined another is not removed: the person removed what it
  /// was, not what it joined.
  public func deleteProject(_ id: String) async throws {
    try await write { writer in
      let map = try ProjectMap(writer.db)
      guard let live = map.live(id) else { return }
      guard live == id else { throw LibraryError(.invalid, "That project has joined another.") }
      for project in map.ids where map.live(project) == live {
        try writer.delete("projects", id: project)
        // Written even when none has arrived here, so one chosen before the removal loses to it.
        _ = try writer.put("settings", id: newChatWorktreeSetting(project), ["value": .text("null")])
      }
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

  /// Deletes a folder. With `projectID`, only while it is still in that project.
  public func deleteFolder(_ id: String, in projectID: String? = nil) async throws {
    try await write { writer in
      guard let row = try writer.row("folders", id), !row.bool("deleted") else { return }
      if let projectID {
        let map = try ProjectMap(writer.db)
        guard map.live(projectID) == projectID, map.live(row.text("project_id") ?? "") == projectID else {
          throw LibraryError(.invalid, "That folder is no longer in this project.")
        }
      }
      try writer.delete("folders", id: id)
    }
  }

  /// Puts right what writes made apart leave behind. Two devices that each unlinked the
  /// other at once leave the project with no folders and each device in a project
  /// split from it. That is known for certain only once the folders every unlink kept
  /// are each seen in another of the splits. Then the first of those splits, by id,
  /// joins the project back, so its notes and apps keep a device. Every server that
  /// runs it writes the same; servers run it after a whole pull, never on part of one.
  public func settleProjects() async throws {
    try await write { writer in
      let map = try ProjectMap(writer.db)
      let rows = try Self.folderRows(writer.db)
      let placed = Dictionary(rows.compactMap { row in row.text("id").map { ($0, map.live(row.text("project_id") ?? "")) } },
                              uniquingKeysWith: { first, _ in first })
      let filed = Set(placed.values.compactMap { $0 })
      var splits: [String: [(id: String, kept: [String])]] = [:]
      for row in try writer.db.query("SELECT id, split_from, split_kept FROM projects WHERE deleted = 0 AND split_from IS NOT NULL") {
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
            guard case let project?? = placed[folder] else { return false }
            return project != split.id && ids.contains(project)
          }
        }
        guard crossed, let first = ids.min() else { continue }
        try Self.join(first, into: empty, now: Self.millis(Self.now()), writer)
      }
    }
  }

  // MARK: Helpers

  /// Records that project `from` joined `into`, which brings its folders, with their
  /// chats, and its notes, apps and scheduled tasks along without writing them. On the
  /// devices `into` already has, its current folders stay current.
  private static func join(_ from: String, into: String, now: Int64, _ writer: Writer) throws {
    guard let target = try writer.row("projects", into) else { throw LibraryError(.notFound, "No project \(into).") }
    if target.text("default_machine_id") == nil,
       let defaultMachine = try writer.row("projects", from)?.text("default_machine_id") {
      try writer.put("projects", id: into, ["default_machine_id": .text(defaultMachine)])
    }
    try writer.put("project_joins", id: from, ["target": .text(into), "joined_at": .integer(now)])
  }

  /// The live folder rows filed in `project`, or in a project that joined it.
  private static func members(of project: String, _ map: ProjectMap, _ db: Connection) throws -> [Row] {
    try folderRows(db).filter { map.live($0.text("project_id") ?? "") == project }
  }

  private static func folderRows(_ db: Connection) throws -> [Row] {
    try db.query("""
      SELECT f.*, r.directories AS refs FROM folders f
      LEFT JOIN folder_references r ON r.id = f.id AND r.deleted = 0
      WHERE f.deleted = 0
      """)
  }

  private static func nextPosition(_ writer: Writer, _ map: ProjectMap) throws -> Int64 {
    let last = try writer.db.query("SELECT id, position FROM projects WHERE deleted = 0")
      .filter { row in row.text("id").map { map.live($0) == $0 } ?? false }
      .compactMap { $0.integer("position") }.max()
    return last.map { $0 + 1 } ?? 0
  }

  /// When a folder chosen now on `machineID` in `project` was chosen: after every
  /// earlier choice there and every join that brought its folders, even when a clock
  /// has gone back or another machine's runs ahead.
  private static func nextChoice(_ project: String, on machineID: String, now: Int64, _ map: ProjectMap,
                                 _ writer: Writer) throws -> Int64 {
    let members = try members(of: project, map, writer.db)
    let chosen = members.filter { $0.text("machine_id") == machineID }.compactMap { $0.integer("chosen_at") }.max() ?? 0
    let joined = members.compactMap { map.resolve($0.text("project_id") ?? "")?.joinedAt }.max() ?? 0
    return max(now, chosen + 1, joined + 1)
  }

  /// Folders from their rows, each in its live project (empty when that is gone), with
  /// when it joined that project, and marked current when it is the one chosen last
  /// on its machine among the project's folders. A folder read through a join and not
  /// chosen since comes after the rest, the fewer joins away the earlier, so a join
  /// leaves the current folders as they were on the devices the target already had.
  private static func linkedFolders(_ rows: [Row], _ map: ProjectMap) -> [(folder: Folder, linked: Int64)] {
    let resolved = rows.map { row in
      (row: row, place: map.resolve(row.text("project_id") ?? "") ?? ProjectMap.Place(live: "", hops: 0, joinedAt: 0))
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
        id: row.text("id") ?? "", machineID: row.text("machine_id") ?? "", projectID: place.live,
        path: row.text("path") ?? "", managed: row.bool("managed"),
        references: (try? Wire.decoder.decode([String].self, from: Data((row.text("refs") ?? "[]").utf8))) ?? [],
        current: current[key]?.id == row.text("id"), createdAt: row.date("created_at")),
              max(row.integer("linked_at") ?? 0, place.joinedAt))
    }
  }

  /// A project with its folders ordered: devices in the order they joined, and on each
  /// the current folder first, then the earlier ones, newest first.
  private static func project(_ row: Row, folders: [(folder: Folder, linked: Int64)], online: Set<String>) -> Project {
    var joined: [String: Int64] = [:]
    for (folder, linked) in folders where linked < (joined[folder.machineID] ?? .max) { joined[folder.machineID] = linked }
    let ordered = folders.map(\.folder).sorted {
      if $0.machineID != $1.machineID {
        return (joined[$0.machineID] ?? 0, $0.machineID) < (joined[$1.machineID] ?? 0, $1.machineID)
      }
      if $0.current != $1.current { return $0.current }
      return ($0.createdAt, $0.id) > ($1.createdAt, $1.id)
    }
    var project = Project(
      id: row.text("id") ?? "", name: row.text("name") ?? "", pinned: row.bool("pinned"),
      position: Int(row.integer("position") ?? 0), defaultMachineID: row.text("default_machine_id"),
      folders: ordered, createdAt: row.date("created_at"))
    let devices = project.machineIDs
    let chosen = project.defaultMachineID.flatMap { devices.contains($0) ? $0 : nil } ?? devices.first
    project.preferredMachineID = chosen.flatMap { online.contains($0) ? $0 : nil }
      ?? devices.first(where: online.contains) ?? chosen
    return project
  }
}

/// Which project each project id stands for now: itself, the one it joined (and so
/// on), or none once removed. A join into a project that is gone does not hold. Two
/// that joined each other at once on different machines both stand for the one with
/// the lower id, so every library agrees.
struct ProjectMap {
  /// Where an id is read: the live project, how many joins away, and when the latest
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
    for row in try db.query("SELECT id, name FROM projects WHERE deleted = 0") {
      guard let id = row.text("id") else { continue }
      present.insert(id)
      names[id] = row.text("name") ?? ""
    }
    for row in try db.query("SELECT id, target, joined_at FROM project_joins WHERE deleted = 0") {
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
