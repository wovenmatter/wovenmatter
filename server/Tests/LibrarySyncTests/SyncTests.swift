import Foundation
import Testing
@testable import WovenLibrary
import WovenProtocol

/// A fresh library in its own temporary folder, or the one in `folder`.
private func makeLibrary(_ name: String, folder: URL? = nil) async throws -> Library {
  let folder = folder ?? FileManager.default.temporaryDirectory.appendingPathComponent("woven-sync-\(UUID().uuidString)")
  return try await Library.open(folder: folder, machineName: name)
}

/// `into` pulls everything `from` has past its cursor, page by page.
private func sync(_ into: Library, from: Library) async throws {
  while true {
    let page = try await from.pull(after: try await into.cursor(for: from.machineID), limit: 3)
    try await into.apply(page, from: from.machineID)
    if !page.more { return }
  }
}

/// Every synced row a library holds, without the local `changed` counter.
private func contents(_ library: Library) async throws -> Set<SyncRow> {
  Set(try await library.pull(after: 0, limit: 100_000).rows)
}

@Test func aProjectLinksFoldersOnSeveralDevicesAndSplitsApart() async throws {
  let mac = try await makeLibrary("mac"), laptop = try await makeLibrary("laptop")
  let work = try await mac.createFolder(name: "Work", path: "/work")
  // A directory that is already a folder is that folder.
  #expect(try await mac.createFolder(name: "Site", path: "/work").id == work.id)
  let site = try await laptop.createFolder(name: "Site", path: "/site")
  try await sync(laptop, from: mac)

  // Linking the laptop's folder brings its project into Work.
  #expect(try await laptop.createFolder(name: "Work", path: "/site", projectID: work.projectID).id == site.id)
  var projects = try await laptop.projects(online: [laptop.machineID])
  #expect(projects.map(\.name) == ["Work"] && projects[0].machineIDs == [mac.machineID, laptop.machineID])
  // New chats start on its first device while that is online, else on one that is.
  #expect(projects[0].preferredMachineID == laptop.machineID)
  #expect(try await laptop.projects(online: [mac.machineID])[0].preferredMachineID == mac.machineID)

  // A folder chosen later on a device is the one new chats use there; the earlier one stays.
  let other = try await laptop.createFolder(name: "Work", path: "/other", projectID: work.projectID)
  projects = try await laptop.projects()
  #expect(projects[0].current(on: laptop.machineID)?.id == other.id && projects[0].folders.count == 3)

  try await laptop.unlinkDevice(laptop.machineID, from: work.projectID)
  projects = try await laptop.projects()
  #expect(projects.map(\.name) == ["Work", "Work"])
  #expect(projects.map(\.machineIDs) == [[mac.machineID], [laptop.machineID]])
}

@Test func aJoinedProjectKeepsWhatReachesItLateOrOutOfOrder() async throws {
  let mac = try await makeLibrary("mac"), laptop = try await makeLibrary("laptop")
  let work = try await mac.createFolder(name: "Work", path: "/work")
  let site = try await laptop.createFolder(name: "Site", path: "/site")
  let note = try await mac.createArtifact(kind: .note, title: "Plan", projectID: site.projectID, body: nil)
  try await sync(laptop, from: mac)
  try await sync(mac, from: laptop)

  // The laptop joins Site into Work, then edits the moved folder, so the mac receives
  // Site's change before the folder's; meanwhile the mac renames Site and edits a note
  // filed in it.
  _ = try await laptop.createFolder(name: "Work", path: "/site", projectID: work.projectID)
  _ = try await laptop.setFolderReferences(site.id, ["/shared"])
  try await mac.updateProject(site.projectID, name: "Site 2")
  _ = try await mac.updateArtifact(note.artifact.id, title: "Plan B")
  try await sync(mac, from: laptop)
  try await sync(laptop, from: mac)

  for library in [mac, laptop] {
    let projects = try await library.projects()
    #expect(projects.map(\.id) == [work.projectID])
    #expect(projects.first?.folders.map(\.id).sorted() == [work.id, site.id].sorted())
    #expect(try await library.artifact(note.artifact.id).artifact.projectID == work.projectID)
  }
}

@Test func devicesThatUnlinkEachOtherAtOnceLeaveTheProjectWithOneOfThem() async throws {
  let mac = try await makeLibrary("mac"), laptop = try await makeLibrary("laptop")
  let work = try await mac.createFolder(name: "Work", path: "/work")
  let note = try await mac.createArtifact(kind: .note, title: "Plan", projectID: work.projectID, body: nil)
  try await sync(laptop, from: mac)
  _ = try await laptop.createFolder(name: "Work", path: "/work", projectID: work.projectID)
  try await sync(mac, from: laptop)

  try await mac.unlinkDevice(laptop.machineID, from: work.projectID)
  try await laptop.unlinkDevice(mac.machineID, from: work.projectID)
  try await sync(mac, from: laptop)
  try await sync(laptop, from: mac)
  for library in [mac, laptop] { try await library.settleProjects() }
  try await sync(mac, from: laptop)
  try await sync(laptop, from: mac)

  for library in [mac, laptop] {
    let projects = try await library.projects()
    #expect(projects.map(\.name) == ["Work", "Work"])
    #expect(projects.map(\.machineIDs.count) == [1, 1])
    #expect(projects.first { $0.id == work.projectID }?.machineIDs.count == 1)
    #expect(try await library.artifact(note.artifact.id).artifact.projectID == work.projectID)
  }
  #expect(try await contents(mac) == contents(laptop))
}

@Test func unlinksMadeOneAfterAnotherAreNeverJoinedBack() async throws {
  let mac = try await makeLibrary("mac")
  let work = try await mac.createFolder(name: "Work", path: "/work")
  func folder(_ id: String, on machine: String) async throws {
    try await mac.put("folders", id: id, ["machine_id": .text(machine), "project_id": .text(work.projectID),
                                          "path": .text("/" + id)])
  }
  // Each unlink sees the one before: the pi leaves, the laptop joins, the mac leaves,
  // and then the laptop's folder goes.
  try await folder("pi-work", on: "pi")
  try await mac.unlinkDevice("pi", from: work.projectID)
  try await folder("laptop-work", on: "laptop")
  try await mac.unlinkDevice(mac.machineID, from: work.projectID)
  try await mac.deleteFolder("laptop-work")
  try await mac.settleProjects()
  #expect(try await mac.projects().count == 3)
}

@Test func aProjectJoinedIntoOneRemovedMeanwhileKeepsItsFoldersAndNotes() async throws {
  let mac = try await makeLibrary("mac"), laptop = try await makeLibrary("laptop")
  let work = try await mac.createFolder(name: "Work", path: "/work")
  let site = try await laptop.createFolder(name: "Site", path: "/site")
  let note = try await laptop.createArtifact(kind: .note, title: "Plan", projectID: site.projectID, body: nil)
  try await sync(laptop, from: mac)
  try await sync(mac, from: laptop)

  _ = try await laptop.createFolder(name: "Work", path: "/site", projectID: work.projectID)
  try await laptop.setSetting(newChatWorktreeSetting(work.projectID), to: .bool(false))
  try await mac.deleteProject(work.projectID)
  try await sync(mac, from: laptop)
  try await sync(laptop, from: mac)

  for library in [mac, laptop] {
    let projects = try await library.projects()
    #expect(projects.map(\.id) == [site.projectID])
    #expect(projects.first?.folders.map(\.id) == [site.id])
    #expect(try await library.artifact(note.artifact.id).artifact.projectID == site.projectID)
    #expect(try await library.setting(newChatWorktreeSetting(work.projectID)) == nil)
  }
}

@Test func foldersFromBeforeProjectsBecomeProjectsOnTheirOwnDevice() async throws {
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent("woven-sync-\(UUID().uuidString)")
  let initial = try await makeLibrary("mac", folder: folder)
  let machineID = initial.machineID
  await initial.close()
  do {
    // The folders, notes and tasks an earlier release left.
    let db = try Connection(path: initial.fileURL.path, readOnly: false)
    let stamp = "000000000001.000000.\(machineID)"
    try db.execute("""
      ALTER TABLE folders ADD COLUMN name TEXT NOT NULL DEFAULT '';
      ALTER TABLE folders ADD COLUMN pinned INTEGER NOT NULL DEFAULT 0;
      ALTER TABLE folders ADD COLUMN position INTEGER NOT NULL DEFAULT 0;
      ALTER TABLE folders ADD COLUMN other_directories TEXT NOT NULL DEFAULT '[]';
      ALTER TABLE artifacts ADD COLUMN folder_id TEXT;
      ALTER TABLE schedules ADD COLUMN folder_id TEXT;
      INSERT INTO folders (id, stamp, changed, machine_id, path, name, pinned, other_directories, created_at)
        VALUES ('f1', '\(stamp)', 1, '\(machineID)', '/work', 'Work', 1, '["/shared"]', 5);
      INSERT INTO artifacts (id, stamp, changed, kind, title, folder_id) VALUES ('n1', '\(stamp)', 2, 'note', 'Plan', 'f1');
      INSERT INTO schedules (id, stamp, changed, machine_id, kind, title, prompt, runtime, starts_at, folder_id)
        VALUES ('t1', '\(stamp)', 3, '\(machineID)', 'task', 'Report', 'Write it.', 'codex', 0, 'f1');
      """)
  }

  let mac = try await makeLibrary("mac", folder: folder)
  let projects = try await mac.projects()
  #expect(projects.map(\.name) == ["Work"])
  #expect(projects.first?.pinned == true)
  #expect(projects.first?.machineIDs == [machineID])
  #expect(projects.first?.folders.map(\.references) == [["/shared"]])
  #expect(try await mac.artifact("n1").artifact.projectID == projects.first?.id)
  let task = try #require(try await mac.schedule("t1"))
  #expect(task.draft.projectID == projects.first?.id)
  #expect(task.draft.machineID == machineID)
  await mac.close()
}

@Test func pagesAndSheetsBecomeTheSameNotesInEveryLibrary() async throws {
  func text(_ id: String, _ text: String, _ style: String = "paragraph") -> String {
    let run = text.isEmpty ? "" : #"{"text":"\#(text)","bold":false,"italic":false,"underline":false}"#
    return #"{"type":"richText","value":{"id":"\#(id)","style":"\#(style)","runs":[\#(run)]}}"#
  }
  func cell(_ id: String, _ text: String) -> String {
    #"{"id":"\#(id)","runs":[\#(text.isEmpty ? "" : #"{"text":"\#(text)","bold":false,"italic":false,"underline":false}"#)]}"#
  }
  let image = #""image":{"mediaType":"image/png","data":"aGk=","alt":"A \"cat\""}"#
  let page = #"{"kind":"canvas","html":"","boardPurpose":"Ship it","blocks":["#
    + [text("s", "Launch"), text("t", "Write notes"), text("u", "Send"), text("e", ""), text("i", "")].joined(separator: ",")
    + #"],"pageNodes":{"s":{"isSection":true},"t":{"parentID":"s","isSection":false}},"#
    + #""canvas":{"e":{"x":0,"y":0,"width":360,"height":300,"assetID":"sheet"},"i":{"x":0,"y":0,"width":360,"height":300,\#(image)}},"#
    + #""boardItems":{"t":{"role":"content","sessions":[],"task":{"status":"doing","outcome":"","details":"First\nSecond","#
    + #""assignees":[{"id":"a","kind":"agent","name":"Codex","state":"sent"}]}},"u":{"role":"content","sessions":[],"task":{"status":"done","outcome":"Sent"}}}}"#
  let board = #"{"kind":"canvas","html":"","blocks":["#
    + [text("low", "Low"), text("in", "Inside"), text("high", "High")].joined(separator: ",")
    + #"],"canvasSections":[{"id":"sec","title":"Plan","x":0,"y":100,"width":1000,"height":700,"color":"green"}],"#
    + #""canvas":{"low":{"x":0,"y":900,"width":360,"height":300},"in":{"x":9,"y":150,"width":360,"height":300,"sectionID":"sec"},"#
    + #""high":{"x":0,"y":0,"width":360,"height":300,"title":"Top"}}}"#
  let sheet = #"{"kind":"spreadsheet","html":"","blocks":[{"type":"table","value":{"id":"g","headerRowCount":1,"#
    + #""columns":[{"id":"c1"},{"id":"c2"},{"id":"c3"}],"rows":[{"id":"r1","cells":[\#(cell("a1", "Item")),\#(cell("a2", "Cost")),\#(cell("a3", ""))]},"#
    + #"{"id":"r2","cells":[\#(cell("b1", "Tea")),\#(cell("b2", "3")),\#(cell("b3", ""))]},{"id":"r3","cells":[\#(cell("d1", "")),\#(cell("d2", "")),\#(cell("d3", ""))]}]}}]}"#

  // Two machines that both held them before updating.
  var libraries: [Library] = []
  let stamp = "000000000001.000000.earlier"
  for name in ["a", "b"] {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("woven-sync-\(UUID().uuidString)")
    let initial = try await makeLibrary(name, folder: folder)
    await initial.close()
    do {
      let db = try Connection(path: initial.fileURL.path, readOnly: false)
      for (id, kind, title, body) in [("page", "canvas", "Plan", page), ("board", "canvas", "Board", board), ("sheet", "spreadsheet", "Budget", sheet),
                                      ("empty", "canvas", "", ""), ("odd", "canvas", "Odd", "not a document")] {
        try db.run("INSERT INTO artifacts (id, stamp, changed, kind, title, body, project_id) VALUES (?, ?, 1, ?, ?, ?, 'p')",
                   [.text(id), .text(stamp), .text(kind), .text(title), .text(body)])
      }
      try db.run("INSERT INTO artifact_versions (id, stamp, changed, artifact_id, version_stamp, kind, title, body) VALUES ('v', ?, 1, 'sheet', ?, 'spreadsheet', 'Budget', ?)",
                 [.text(stamp), .text(stamp), .text(sheet)])
    }
    // Opening it again changes nothing more.
    let converted = try await makeLibrary(name, folder: folder)
    let once = try await contents(converted)
    await converted.close()
    let library = try await makeLibrary(name, folder: folder)
    #expect(try await contents(library) == once)
    libraries.append(library)
  }
  let (a, b) = (libraries[0], libraries[1])

  func lines(_ id: String) async throws -> [String] {
    let document = try await a.artifact(id)
    #expect(document.artifact.kind == .note)
    return try NoteDocument.editableDocument(from: document.body).blocks.map(\.plainText)
  }
  #expect(try await lines("page") == [
    "Ship it", "Launch", "☐ Write notes (In progress)", "Assigned to Codex", "First", "Second", "☑ Send", "Sent",
    "Embedded: Budget", "Image: A \"cat\" (in the app “Images from Plan”)",
  ])
  #expect(try await lines("board") == ["Top", "High", "Plan", "Inside", "Low"])
  #expect(try await lines("sheet") == ["Item\tCost\nTea\t3"])
  #expect(try await lines("empty") == [""])
  let app = try await a.artifact("page-images")
  #expect(app.artifact.kind == .html && app.artifact.title == "Images from Plan")
  #expect(try NoteDocument.editableDocument(from: app.body).html.contains(#"src="data:image/png;base64,aGk=" alt="A &quot;cat&quot;""#))
  let version = try #require(try await a.artifactVersions("sheet").first)
  #expect(version.kind == .note)
  #expect(NoteDocument.decode(try await a.artifactVersion(version.id).body).plainText == "Item\tCost\nTea\t3")

  // One that cannot be read keeps its content, and a write over it keeps that in its history.
  let odd = try await a.artifact("odd")
  #expect(odd.body == "not a document")
  func artifacts(_ library: Library) async throws -> Set<SyncRow> {
    try await contents(library).filter { $0.table.hasPrefix("artifact") }
  }
  #expect(try await artifacts(a) == artifacts(b))
  _ = try await a.writeArtifact("odd", basedOn: odd.artifact.stamp, title: nil, body: try NoteDocument().encoded())
  #expect(try await a.artifactVersions("odd").count == 1)
  await a.close()
  await b.close()
}

@Test func threeLibrariesConvergeWhenTwoEditApartAndOneRelays() async throws {
  let a = try await makeLibrary("a"), b = try await makeLibrary("b"), relay = try await makeLibrary("relay")
  // A and B never talk to each other; everything goes through the relay.
  _ = try await a.createFolder(name: "Work", path: "/work")
  try await a.setSetting("theme", to: .string("dark"))
  _ = try await b.createSession(runtime: .codex, title: "From B")
  try await Task.sleep(for: .milliseconds(5))
  try await b.setSetting("theme", to: .string("light"))

  try await sync(relay, from: a)
  try await sync(relay, from: b)
  try await sync(a, from: relay)
  try await sync(b, from: relay)

  let expected = try await contents(relay)
  #expect(try await contents(a) == expected)
  #expect(try await contents(b) == expected)
  #expect(try await a.setting("theme")?.value == .string("light"))
  #expect(try await a.sessions().map(\.title) == ["From B"])
  #expect(try await b.projects().map(\.name) == ["Work"])
  #expect(Set(try await b.machines().map(\.id)) == [a.machineID, b.machineID, relay.machineID])
}

@Test func concurrentArtifactEditKeepsNewerCurrentAndOlderInHistoryEverywhere() async throws {
  let a = try await makeLibrary("a"), b = try await makeLibrary("b"), c = try await makeLibrary("c")
  try await a.put("artifacts", id: "note", ["kind": .text("note"), "title": .text("Plan"), "body": .text("base")])
  try await sync(b, from: a)
  // Edited apart: neither has seen the other's edit. B's is newer.
  try await a.put("artifacts", id: "note", ["body": .text("edit on a")])
  try await a.put("artifacts", id: "note", ["body": .text("second edit on a")])
  try await Task.sleep(for: .milliseconds(5))
  try await b.put("artifacts", id: "note", ["body": .text("edit on b")])

  try await sync(a, from: b)
  try await sync(b, from: a)
  try await sync(c, from: a)

  for library in [a, b, c] {
    #expect(try await library.row("artifacts", id: "note")?.values["body"] == .text("edit on b"))
    let versions = try await library.rows("artifact_versions", where: "artifact_id", is: .text("note"))
    #expect(versions.map { $0.values["body"] } == [.text("second edit on a")])
  }
  // C's own machine row reaches the others too.
  try await sync(a, from: c)
  try await sync(b, from: a)
  #expect(try await contents(a) == contents(b))
  #expect(try await contents(b) == contents(c))
}

@Test func editOnTopOfAnUnseenEditIsNoConflictButAnEditApartIsOneEverywhere() async throws {
  let a = try await makeLibrary("a"), b = try await makeLibrary("b"), c = try await makeLibrary("c")
  func versions(_ library: Library) async throws -> [SQLValue?] {
    try await library.rows("artifact_versions", where: "artifact_id", is: .text("note")).map { $0.values["body"] }
  }
  try await a.put("artifacts", id: "note", ["kind": .text("note"), "body": .text("a1")])
  try await sync(b, from: a)
  try await sync(c, from: a)
  // B edits on top of a1, A on top of B's edit; C, holding a1, never sees B's.
  try await b.put("artifacts", id: "note", ["body": .text("b1 on a1")])
  try await sync(a, from: b)
  try await a.put("artifacts", id: "note", ["body": .text("a2 on b1")])
  try await sync(c, from: a)
  try await sync(b, from: c)
  for library in [a, b, c] {
    #expect(try await library.row("artifacts", id: "note")?.values["body"] == .text("a2 on b1"))
    #expect(try await versions(library).isEmpty)
  }

  // B and C edit apart, then every library hears of both.
  try await b.put("artifacts", id: "note", ["body": .text("edit on b")])
  try await c.put("artifacts", id: "note", ["body": .text("edit on c")])
  try await sync(a, from: b)
  try await sync(a, from: c)
  try await sync(b, from: a)
  try await sync(c, from: a)
  try await sync(a, from: b)
  try await sync(a, from: c)
  let expected = try await contents(a)
  for library in [a, b, c] {
    #expect(try await versions(library).count == 1)
    #expect(try await contents(library) == expected)
  }
}

@Test func aRemovedMachinesDeviceNameIsUnsetEverywhere() async throws {
  let a = try await makeLibrary("a"), b = try await makeLibrary("b"), c = try await makeLibrary("c")
  try await sync(a, from: c)
  try await b.setSetting(deviceNameSetting(c.machineID), to: .string("Studio"))
  try await sync(a, from: b)
  #expect(try await a.setting(deviceNameSetting(c.machineID))?.value == .string("Studio"))

  try await a.removeMachine(c.machineID)
  try await sync(b, from: a)
  #expect(try await a.setting(deviceNameSetting(c.machineID)) == nil)
  #expect(try await b.setting(deviceNameSetting(c.machineID)) == nil)
}

@Test func aNameGivenBeforeTheRemovalArrivesAfterItAndStaysUnset() async throws {
  let a = try await makeLibrary("a"), b = try await makeLibrary("b"), c = try await makeLibrary("c")
  try await sync(a, from: c)
  try await sync(b, from: c)
  // B names C; A, not having heard, removes C; then they meet.
  try await b.setSetting(deviceNameSetting(c.machineID), to: .string("Studio"))
  try await Task.sleep(for: .milliseconds(5))
  try await a.removeMachine(c.machineID)
  try await sync(a, from: b)
  try await sync(b, from: a)

  #expect(try await a.setting(deviceNameSetting(c.machineID)) == nil)
  #expect(try await b.setting(deviceNameSetting(c.machineID)) == nil)
}

@Test func machineRemovedWhileAwayLearnsItAndStartsAgainEmpty() async throws {
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent("woven-sync-\(UUID().uuidString)")
  let a = try await makeLibrary("a"), b = try await makeLibrary("b", folder: folder)
  _ = try await b.createSession(runtime: .codex, title: "On B")
  try await sync(a, from: b)
  try await sync(b, from: a)
  let removedID = b.machineID
  // B is away while A removes it, then comes back and pulls.
  try await a.removeMachine(removedID)
  try await sync(b, from: a)

  #expect(b.isRemoved)
  await #expect(throws: LibraryError.self) { _ = try await b.createSession(runtime: .codex, title: "Refused") }

  await b.close()
  let fresh = try await makeLibrary("b", folder: folder)
  #expect(!fresh.isRemoved)
  #expect(fresh.machineID != removedID)
  #expect(try await fresh.machines().map(\.id) == [fresh.machineID])
  #expect(try await fresh.sessions().isEmpty)
  #expect(try await fresh.cursor(for: a.machineID) == 0)
}

@Test func openingALibraryWithoutTitleRowsKeepsItsChatNames() async throws {
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent("woven-titles-\(UUID().uuidString)")
  defer { try? FileManager.default.removeItem(at: folder) }
  let initial = try await makeLibrary("mac", folder: folder)
  let chat = try await initial.createSession(runtime: .codex, title: "Original")
  await initial.close()
  try Connection(path: initial.fileURL.path, readOnly: false).execute("DROP TABLE session_titles")

  let reopened = try await makeLibrary("mac", folder: folder)
  #expect(try await reopened.session(chat.id)?.title == "Original")
  await #expect(throws: LibraryError.self) { _ = try await reopened.updateSession(chat.id, title: " \n") }
  try await reopened.setAutomaticTitle("Generated", for: chat.id)
  #expect(try await reopened.session(chat.id)?.title == "Generated")
  #expect(try await reopened.updateSession(chat.id, title: "Renamed").title == "Renamed")
  await reopened.close()
}

@Test(arguments: [false, true])
func aRelayKeepsTheTitleAndInboxChangesInEitherOrder(viewerFirst: Bool) async throws {
  let owner = try await makeLibrary("owner"), viewer = try await makeLibrary("viewer"), relay = try await makeLibrary("relay")
  let chat = try await owner.createSession(runtime: .codex, title: ConversationTitles.untitled)
  try await sync(viewer, from: owner)
  let before = owner.changed
  try await owner.setAutomaticTitle("Can we plan the next team…", for: chat.id)
  try await owner.setAutomaticTitle("Team outing", for: chat.id)
  #expect(try await owner.tablesChanged(after: before) == ["session_titles"])
  #expect(try await owner.sessionsChanged(after: before, limit: 1) == [chat.id])
  // The viewer still has New Chat. Its changes must survive too.
  _ = try await viewer.updateSession(chat.id, archived: true, settled: true)
  try await sync(relay, from: viewerFirst ? viewer : owner)
  try await sync(relay, from: viewerFirst ? owner : viewer)
  try await sync(owner, from: relay)
  try await sync(viewer, from: relay)
  for library in [owner, viewer, relay] {
    let saved = try #require(try await library.sessions(ids: [chat.id]).first)
    #expect(saved.title == "Team outing" && saved.archived && saved.settled)
    #expect(try await contents(library) == contents(relay))
  }
}

@Test func aRenameWinsEvenWhenItMatchesTheFirstWordsAndLaterRenamesSyncNormally() async throws {
  let a = try await makeLibrary("a"), b = try await makeLibrary("b")
  let chat = try await a.createSession(runtime: .codex, title: ConversationTitles.untitled)
  try await a.setAutomaticTitle("Team plans", for: chat.id)
  _ = try await a.updateSession(chat.id, title: "Team plans")
  try await a.setAutomaticTitle("Planning an outing", for: chat.id)
  #expect(try await a.session(chat.id)?.title == "Team plans")
  try await sync(b, from: a)
  let beforeA = a.changed, beforeB = b.changed
  _ = try await a.updateSession(chat.id, title: "Picnic")
  _ = try await b.updateSession(chat.id, title: "Lunch")
  let first = try #require(try await a.pull(after: beforeA).rows.first)
  let second = try #require(try await b.pull(after: beforeB).rows.first)
  let expected = first.stamp > second.stamp ? "Picnic" : "Lunch"
  try await sync(a, from: b)
  try await sync(b, from: a)
  for library in [a, b] {
    #expect(try await library.session(chat.id)?.title == expected)
  }
}

@Test func deletionSpreadsAndIsNotResurrectedByALateEdit() async throws {
  let a = try await makeLibrary("a"), b = try await makeLibrary("b")
  let session = try await a.createSession(runtime: .codex, title: "Doomed")
  _ = try await a.appendItem(sessionID: session.id, content: .userMessage(text: "first"))
  try await sync(b, from: a)
  try await b.deleteSession(session.id)
  // A has not heard of the deletion and keeps writing, later than it.
  try await Task.sleep(for: .milliseconds(5))
  _ = try await a.updateSession(session.id, title: "Renamed later")
  _ = try await a.appendItem(sessionID: session.id, content: .userMessage(text: "late"))

  try await sync(b, from: a)
  try await sync(a, from: b)

  for library in [a, b] {
    #expect(try await library.session(session.id) == nil)
    #expect(try await library.items(sessionID: session.id).isEmpty)
    #expect(try await library.row("sessions", id: session.id)?.deleted == true)
    #expect(try await library.rows("session_titles").isEmpty)
  }
  // A alone had the rename when it learned of the deletion. Its deletion
  // marker for that row reaches B on the next pull.
  try await sync(b, from: a)
  #expect(try await contents(a) == contents(b))
}

@Test func appendOnlyRowArrivesExactlyOnceHoweverOftenItIsPulled() async throws {
  let a = try await makeLibrary("a"), b = try await makeLibrary("b"), relay = try await makeLibrary("relay")
  let session = try await a.createSession(runtime: .codex, title: "Chat")
  for text in ["one", "two", "three"] { _ = try await a.appendItem(sessionID: session.id, content: .userMessage(text: text)) }

  // The same page applied again and again, then the same rows by relay.
  let everything = try await a.pull(after: 0)
  for _ in 0..<3 { try await b.apply(everything, from: a.machineID) }
  try await sync(relay, from: a)
  try await sync(b, from: relay)
  try await sync(a, from: b)

  for library in [a, b] {
    let items = try await library.items(sessionID: session.id)
    #expect(items.map(\.sequence) == [1, 2, 3])
    #expect(items.map(\.content) == ["one", "two", "three"].map { .userMessage(text: $0) })
  }
  #expect(try await contents(a) == contents(b))
}

@Test func aSessionReadWholeGoesOnPastPagesThatStopAtTheirSize() async throws {
  let library = try await makeLibrary("a")
  let session = try await library.createSession(runtime: .codex, title: "Chat")
  for text in ["one", "two", "three"] { _ = try await library.appendItem(sessionID: session.id, content: .userMessage(text: text)) }
  // Each page is full with its first item, far short of its limit.
  let items = try await SessionItems.all(of: session.id) { request in
    try await library.items(sessionID: request.sessionID, afterSequence: request.afterSequence, limit: request.limit, byteBudget: 1)
  }
  #expect(items.map(\.content) == ["one", "two", "three"].map { .userMessage(text: $0) })
}

@Test func editOnAMachineWhoseClockIsFarBehindStillReplacesTheRowEverywhere() async throws {
  let a = try await makeLibrary("a"), b = try await makeLibrary("b")
  try await a.setSetting("theme", to: .string("dark"))
  // A's clock runs an hour fast: its row carries a stamp an hour ahead.
  let ahead = Int64(Date().timeIntervalSince1970 * 1000) + 3_600_000
  let digits = String(ahead, radix: 16)
  let stamp = String(repeating: "0", count: 12 - digits.count) + digits + ".000000." + a.machineID
  var rows = try await a.pull(after: 0).rows
  rows = rows.map { $0.table == "settings" ? SyncRow(table: $0.table, id: $0.id, stamp: stamp, deleted: $0.deleted, values: $0.values) : $0 }
  try await a.apply(SyncPage(rows: rows, next: 0, more: false), from: b.machineID)
  try await sync(b, from: a)

  try await b.setSetting("theme", to: .string("light"))
  try await sync(a, from: b)

  for library in [a, b] { #expect(try await library.setting("theme")?.value == .string("light")) }
  #expect(try await contents(a) == contents(b))
}

@Test func aTaskIsChangedOnAnyMachineButATimerOnlyByItsOwn() async throws {
  let a = try await makeLibrary("a"), b = try await makeLibrary("b")
  let task = ScheduleDraft(machineID: a.machineID, kind: .task, title: "Report", prompt: "Write it.", runtime: .codex,
                           startsAt: Date().addingTimeInterval(60), timeZone: "UTC")
  let timer = ScheduleDraft(machineID: a.machineID, kind: .timer, title: "Timer", prompt: "Look again.", sessionID: "s",
                            startsAt: Date().addingTimeInterval(60), timeZone: "UTC")
  let taskEntry = try await a.saveSchedule(id: nil, task)
  let timerEntry = try await a.saveSchedule(id: nil, timer)
  try await sync(b, from: a)

  #expect(Set(try await b.schedules().map(\.id)) == [taskEntry.id, timerEntry.id])
  #expect(try await b.runnableSchedules(held: []).map(\.entry.id) == [taskEntry.id])
  var changed = task
  changed.title = "Edited report"
  _ = try await b.saveSchedule(id: taskEntry.id, changed)
  await #expect(throws: LibraryError.self) { _ = try await b.saveSchedule(id: timerEntry.id, timer) }
  try await sync(a, from: b)
  #expect(try await a.schedule(taskEntry.id)?.draft.title == "Edited report")
}

@Test func aClaimBreaksATieOnlyUntilTheRunIsRecorded() async throws {
  let library = try await makeLibrary("desktop")
  let draft = ScheduleDraft(machineID: library.machineID, kind: .task, title: "Report", prompt: "Write it.",
                            runtime: .codex, startsAt: Date(), recurrence: Recurrence(unit: .day))
  let task = try await library.saveSchedule(id: nil, draft)
  let stamp = try #require(try await library.runnableSchedules(held: []).first?.stamp)
  let first = task.draft.startsAt
  let second = try #require(task.draft.occurrence(1))
  try await library.setNextFire(task.id, at: first, stamp: stamp)

  // A simultaneous claimant with a lower identifier wins, even while we wait on other claims.
  #expect(try await library.takeFire(task.id, due: first, next: second, at: first, stamp: stamp))
  #expect(try await library.yieldOccurrence(task.id, due: first, to: "000"))
  #expect(try await !library.recordTaken(task.id, due: first, at: first, stamp: stamp))

  // The same claimant coming late must never take an occurrence we already started.
  #expect(try await library.takeFire(task.id, due: second, next: nil, at: second, stamp: stamp))
  #expect(try await library.recordTaken(task.id, due: second, at: second, stamp: stamp))
  #expect(try await !library.yieldOccurrence(task.id, due: second, to: "000"))
  #expect(try await !library.yieldOccurrence(task.id, due: first, to: "000"))
}

@Test func retiredScheduleFieldsAndKindsDoNotInterfereWithTaskReadsOrSync() async throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent("woven-schedules-\(UUID().uuidString)")
  defer { try? FileManager.default.removeItem(at: root) }
  let folder = root.appendingPathComponent("a")
  let initial = try await makeLibrary("a", folder: folder)
  let draft = ScheduleDraft(machineID: initial.machineID, kind: .task, title: "Report", prompt: "Write it.",
                            runtime: .codex, startsAt: Date().addingTimeInterval(60), timeZone: "UTC")
  let task = try await initial.saveSchedule(id: nil, draft)
  try await initial.put("schedules", id: "event", ["machine_id": .text(initial.machineID), "kind": .text("event")])
  await initial.close()
  do {
    let db = try Connection(path: initial.fileURL.path, readOnly: false)
    try db.execute("""
      ALTER TABLE schedules ADD COLUMN on_calendar INTEGER NOT NULL DEFAULT 1;
      ALTER TABLE schedules ADD COLUMN all_day INTEGER NOT NULL DEFAULT 0;
      ALTER TABLE schedules ADD COLUMN ends_at INTEGER;
      """)
  }

  let a = try await makeLibrary("a", folder: folder), b = try await makeLibrary("b", folder: root.appendingPathComponent("b"))
  #expect(try await a.schedules().map(\.id) == [task.id])
  #expect(try await a.runnableSchedules(held: []).map(\.entry.id) == [task.id])
  try await sync(b, from: a)
  #expect(try await b.schedules().map(\.id) == [task.id])
  try await sync(a, from: b)
  #expect(try await contents(a) == contents(b))
  let row = try #require(try await a.row("schedules", id: task.id))
  for name in ["on_calendar", "all_day", "ends_at"] {
    #expect(row.values[name] == nil)
  }

  var changed = draft
  changed.title = "Edited report"
  _ = try await a.saveSchedule(id: task.id, changed)
  try await sync(b, from: a)
  #expect(try await b.schedules().map(\.draft.title) == ["Edited report"])
  await a.close()
  await b.close()
}

@Test func missingSettleTimesUseTheLastCoveredItemWithoutRewritingHistory() async throws {
  let library = try await makeLibrary("a")
  let first = try await library.createSession(runtime: .codex, title: "First")
  let second = try await library.createSession(runtime: .codex, title: "Second")
  let time = Int64(Date().timeIntervalSince1970 * 1000) + 60_000
  try await library.put("sessions", id: first.id, ["settled_at": .integer(time)])
  try await library.put("sessions", id: second.id, ["settled_at": .integer(time + 1)])
  let older = try #require(try await library.session(first.id)?.settledOrder)
  let newer = try #require(try await library.session(second.id)?.settledOrder)
  #expect(older < newer)
  #expect(try await library.row("sessions", id: first.id)?.values["settled_order"] == .text(""))
}

@Test func settlingOrdersChatsAcrossMachinesIndependentlyOfActivity() async throws {
  let a = try await makeLibrary("a"), b = try await makeLibrary("b")
  let chat = try await a.createSession(runtime: .codex, title: "Older chat")
  let channelChat = ChannelMirror.Chat(sessionID: "channel:a:b1:1", channelID: "b1", conversationID: 1, kind: .main,
                               parentConversationID: nil, title: "Ada", pinned: false, createdAt: Date().addingTimeInterval(60))
  try await a.saveChannelMirror(ChannelMirror(channel: nil, chats: [channelChat], items: [], checkpoint: "channel:b1", upTo: 0))
  let first = try #require(try await a.updateSession(channelChat.sessionID, settled: true).settledOrder)
  try await sync(b, from: a)
  let second = try #require(try await b.updateSession(chat.id, settled: true).settledOrder)
  #expect(second > first)
  try await sync(a, from: b)
  #expect(try await a.session(chat.id)?.settledOrder == second)
  #expect(try await a.updateSession(channelChat.sessionID, title: "Renamed", read: true).settledOrder == first)
  #expect(try await a.updateSession(channelChat.sessionID, settled: false).settledOrder == nil)
  let again = try #require(try await a.updateSession(channelChat.sessionID, settled: true).settledOrder)
  #expect(again > second)

  // Settling a chat again moves it ahead even without an intervening un-settle.
  let latest = try #require(try await a.updateSession(chat.id, settled: true).settledOrder)
  #expect(latest > again)

  let move = try await a.channelsTransferExpected("b1")
  try await b.carryChannelChats(move, sessions: "b")
  #expect(try await b.session("channel:b:b1:1")?.settledOrder == again)
}

/// A channel's icon and the sidebar's layout are changed apart on two machines
/// and both stay. Purging the channel unsets its icon everywhere.
@Test func aChannelsIconIsItsOwnSettingAndGoesWithThePurgedChannel() async throws {
  let a = try await makeLibrary("a"), b = try await makeLibrary("b")
  try await a.saveChannelMirror(ChannelMirror(channel: ChannelMirror.Channel(id: "b1", name: "Ada", trashed: false, createdAt: Date()),
                                              chats: [], items: [], checkpoint: "channel:b1", upTo: 0))
  try await sync(b, from: a)
  _ = try await a.setSetting(channelIconSetting("b1"), to: .string("rocket"))
  _ = try await b.setSetting(channelIconSetting("b2"), to: .string("dog"))
  let layout = try JSONValue(encoding: ChannelsLayout(order: ["b2", "b1"]))
  _ = try await b.setSetting(channelsLayoutSetting, to: layout)
  try await sync(a, from: b)
  try await sync(b, from: a)
  for library in [a, b] {
    #expect(try await library.setting(channelIconSetting("b1"))?.value == .string("rocket"))
    #expect(try await library.setting(channelIconSetting("b2"))?.value == .string("dog"))
    #expect(try await library.setting(channelsLayoutSetting)?.value == layout)
  }
  try await a.purgeChannel("b1")
  try await sync(b, from: a)
  for library in [a, b] {
    #expect(try await library.setting(channelIconSetting("b1"))?.value.string == nil)
    #expect(try await library.setting(channelIconSetting("b2"))?.value == .string("dog"))
  }
}

@Test func aThreadTitleSurvivesAnInboxChangeAndTravelsWithTheChannel() async throws {
  let owner = try await makeLibrary("a"), viewer = try await makeLibrary("b")
  let chat = ChannelMirror.Chat(sessionID: "channel:a:c:2", channelID: "c", conversationID: 2, kind: .thread,
                                parentConversationID: 1, title: "", pinned: false, createdAt: Date())
  var mirror = ChannelMirror(channel: nil, chats: [chat], items: [], checkpoint: "channel:c", upTo: 1)
  try await owner.saveChannelMirror(mirror)
  try await sync(viewer, from: owner)
  mirror.chats[0].title = "Menu"
  try await owner.saveChannelMirror(mirror)
  let before = owner.changed
  try await owner.saveChannelMirror(mirror)
  #expect(owner.changed == before)
  _ = try await viewer.updateSession(chat.sessionID, inboxPinned: true)
  try await sync(owner, from: viewer)
  try await sync(viewer, from: owner)
  for library in [owner, viewer] {
    let thread = try #require(try await library.savedChannels().chats.first)
    #expect(thread.session.title == "Menu" && thread.session.inboxPinOrder > 0)
  }
  let move = try await owner.channelsTransferExpected("c")
  try await viewer.carryChannelChats(move, sessions: "b")
  #expect(try await viewer.session("channel:b:c:2")?.title == "Menu")
  // The runtime can also clear a title.
  mirror.chats[0].title = ""
  try await owner.saveChannelMirror(mirror)
  #expect(try await owner.session(chat.sessionID)?.title == "")
}

/// Deleting a channel's thread deletes that chat alone: the sessions started from it stay in every
/// library, also one an older release attached to it on a machine that was away.
@Test func aDeletedThreadLeavesEverySessionStartedFromIt() async throws {
  let host = try await makeLibrary("a"), away = try await makeLibrary("b")
  let thread = ChannelMirror.Chat(sessionID: "channel:a:b1:7", channelID: "b1", conversationID: 7, kind: .thread,
                                  parentConversationID: 1, title: "Site", pinned: false, createdAt: Date())
  try await host.saveChannelMirror(ChannelMirror(channel: nil, chats: [thread], items: [], checkpoint: "channel:b1", upTo: 1))
  try await sync(away, from: host)
  let attached = try await host.createSession(runtime: .codex, title: "Attached", parentID: thread.sessionID, wakesParent: true)
  let managed = try await host.createSession(runtime: .codex, title: "Managed", parentID: thread.sessionID, independent: true)
  // Neither machine knows yet what the other did.
  let late = try await away.createSession(runtime: .codex, title: "Late", parentID: thread.sessionID, wakesParent: true)
  // And one from a thread deleted before it was ever saved, which its first message names.
  let unsaved = "channel:a:b1:9"
  let begun = try await host.createSession(runtime: .codex, title: "Begun", parentID: unsaved, independent: true, wakesParent: true)
  _ = try await host.appendItem(sessionID: begun.id, content: .userMessage(text: "Go.", attachments: []),
                                author: ItemAuthor(channelID: "b1", name: "Ada", channelConversation: ChannelConversation(id: 9)))
  let ada = ChannelMirror.Channel(id: "b1", name: "Ada", trashed: false, createdAt: Date())
  let deletion = ChannelMirror(channel: ada, chats: [], deletedThreads: [
    .init(channelID: "b1", conversationID: 7, deletedAt: Date()),
    .init(channelID: "b1", conversationID: 9, deletedAt: Date()),
  ], items: [], checkpoint: "channel:b1", upTo: 1)
  try await host.saveChannelMirror(deletion)
  try await sync(host, from: away)
  try await sync(away, from: host)
  for library in [host, away] {
    #expect(try await library.savedChannels().chats.isEmpty)
    for session in [attached, managed, late, begun] {
      let left = try #require(try await library.session(session.id), "\(session.title) went with the thread")
      #expect(left.title == session.title && !left.archived)
    }
  }
  let left = try await host.channelsLeftBehind()
  #expect(left.map(\.sessionID) == [begun.id] && left.first?.conversationID == 9)
  // Said again on the next connection, it writes nothing.
  let before = host.changed
  try await host.saveChannelMirror(deletion)
  #expect(host.changed == before)
}

/// A channel `b1` moving between libraries: each saves its main chat and `threads` under its own sessions.
private struct MovingChannel {
  var threads: Set<Int>
  var deleted: [Int: Date] = [:]

  func session(_ host: String, _ conversationID: Int) -> String { "channel:\(host):b1:\(conversationID)" }

  func save(on library: Library, as host: String, only: Set<Int>? = nil) async throws {
    let chats = ([1] + threads.sorted()).filter { only?.contains($0) ?? true }.map { id in
      ChannelMirror.Chat(sessionID: session(host, id), channelID: "b1", conversationID: id, kind: id == 1 ? .main : .thread,
                         parentConversationID: id == 1 ? nil : 1, title: "Chat \(id)", pinned: false, createdAt: Date())
    }
    try await library.saveChannelMirror(ChannelMirror(
      channel: .init(id: "b1", name: "Ada", trashed: false, createdAt: Date(timeIntervalSince1970: 1)), chats: chats,
      deletedThreads: deleted.sorted { $0.key < $1.key }.map {
        .init(channelID: "b1", conversationID: $0.key, deletedAt: $0.value)
      }, items: [], checkpoint: "channel:b1", upTo: 1))
  }

  /// A session the channel starts from `conversationID` while `host` holds it.
  func start(on library: Library, from conversationID: Int, at host: String) async throws -> String {
    let session = try await library.createSession(runtime: .codex, title: "Work", parentID: session(host, conversationID),
                                                  independent: true, wakesParent: true)
    _ = try await library.appendItem(sessionID: session.id, content: .userMessage(text: "Go.", attachments: []),
                                     author: ItemAuthor(channelID: "b1", name: "Ada", channelConversation: ChannelConversation(id: conversationID)))
    return session.id
  }
}

/// The main chat takes over a thread's sessions once that thread's own deletion is known, never
/// because its new machine's copy of the thread has not arrived.
@Test func onlyARecordedDeletionPassesAThreadsSessionsToTheMainChat() async throws {
  let a = try await makeLibrary("a"), b = try await makeLibrary("b"), worker = try await makeLibrary("w")
  var channel = MovingChannel(threads: [7, 9])
  try await channel.save(on: a, as: "a")
  try await sync(worker, from: a)
  let kept = try await channel.start(on: worker, from: 7, at: "a"), left = try await channel.start(on: worker, from: 9, at: "a")
  /// The channel's chats that may look after `session`, by conversation.
  func managers(of session: String) async throws -> [Int] {
    var found: [Int] = []
    for id in [1, 7, 9] where try await worker.transferredManager(channel.session("b", id), channelID: "b1", of: session) { found.append(id) }
    return found
  }
  // The channel moves: the old machine's chats go, and only the main chat's new session is here yet.
  try await sync(b, from: a)
  try await b.setChannelHost("b1", b.machineID)
  try await channel.save(on: b, as: "b", only: [1])
  try await a.removeChannelChats("b1")
  try await sync(worker, from: a)
  try await sync(worker, from: b)
  #expect(try await worker.session(channel.session("a", 7)) == nil)
  #expect(try await managers(of: kept) == [])
  #expect(try await managers(of: left) == [])
  try await channel.save(on: b, as: "b")
  try await sync(worker, from: b)
  #expect(try await managers(of: kept) == [7])
  // One thread's deletion passes on its own sessions alone.
  channel.threads = [7]
  channel.deleted = [9: Date()]
  try await channel.save(on: b, as: "b")
  try await sync(worker, from: b)
  #expect(try await managers(of: left) == [1])
  #expect(try await managers(of: kept) == [7])
}

/// A turn that ends after its thread was deleted, on a machine that is away, is still owed to the
/// channel when the channel has moved, even twice, before it is heard of; also when the machine it
/// was deleted on had not saved that before the move (`savedFirst`).
@Test(arguments: [true, false]) func aThreadsDeletionKeepsItsTimeAsItsChannelMoves(savedFirst: Bool) async throws {
  let a = try await makeLibrary("a"), b = try await makeLibrary("b"), worker = try await makeLibrary("w")
  var channel = MovingChannel(threads: [7, 9])
  try await channel.save(on: a, as: "a")
  try await sync(worker, from: a)
  let before = try await channel.start(on: worker, from: 7, at: "a"), after = try await channel.start(on: worker, from: 7, at: "a")
  func end(_ session: String) async throws {
    _ = try await worker.appendItem(sessionID: session, content: .notice(Notice(kind: .turnEnded, text: "completed")))
  }
  try await end(before)
  try await Task.sleep(for: .milliseconds(20))
  let deletedAt = Date()
  channel.threads = [9]
  channel.deleted = [7: deletedAt]
  if savedFirst { try await channel.save(on: a, as: "a") }
  try await Task.sleep(for: .milliseconds(20))
  try await end(after)
  try await Task.sleep(for: .milliseconds(20))

  // There and back again under a new session, as a channel that returns has.
  var from = (library: a, host: "a")
  for next in [(library: b, host: "b"), (library: a, host: "a2")] {
    try await sync(next.library, from: from.library)
    try await next.library.setChannelHost("b1", next.library.machineID)
    try await channel.save(on: next.library, as: next.host)
    try await from.library.removeChannelChats("b1")
    try await sync(next.library, from: from.library)
    try await sync(from.library, from: next.library)
    from = next
    // Everything else of the channel is there, and the deletion was not recorded again.
    #expect(Set(try await next.library.savedChannels().chats.map(\.session.id)) == [channel.session(next.host, 1), channel.session(next.host, 9)])
    #expect(try await next.library.read { try Library.deletedThreadTimes($0) } == ["b1:7": Library.millis(deletedAt)])
    let written = next.library.changed
    try await channel.save(on: next.library, as: next.host)
    #expect(next.library.changed == written)
  }

  try await sync(a, from: worker)
  let left = try await a.channelsLeftBehind()
  #expect(Set(left.map(\.sessionID)) == [before, after])
  let owed = try await a.subagents(left.map { ($0.sessionID, $0.goneAt) }, ofChannel: "b1", reportsIn: channel.session("a2", 1)).filter(\.due)
  #expect(owed.map(\.session.id) == [after])
}

/// A thread's copy saved or synced after its deletion is recorded never shows in any library,
/// and nothing of the push it came in is held up.
@Test func aCopyThatComesAfterItsThreadsDeletionIsNeverSaved() async throws {
  let a = try await makeLibrary("a"), b = try await makeLibrary("b"), away = try await makeLibrary("w")
  var channel = MovingChannel(threads: [7])
  try await channel.save(on: a, as: "a")
  // Recorded where the channel moved to, before the copies of 7 and 9 come.
  var moved = MovingChannel(threads: [])
  moved.deleted = [7: Date(), 9: Date()]
  try await moved.save(on: b, as: "b")
  let expected = try await a.channelsTransferExpected("b1")
  try await b.carryChannelChats(expected, sessions: "b")
  #expect(try await b.session(channel.session("b", 7)) == nil)
  #expect(try await b.channelsTransferMissing(expected, sessions: "b") == nil)
  let late = ChannelMirror.Chat(sessionID: channel.session("b", 9), channelID: "b1", conversationID: 9, kind: .thread,
                                parentConversationID: 1, title: "Late", pinned: false, createdAt: Date())
  let items = [9, 1].map { id in
    ChannelMirror.Item(id: "item-\(id)", sessionID: channel.session("b", id), content: .userMessage(text: "Hi", attachments: []), createdAt: Date())
  }
  try await b.saveChannelMirror(ChannelMirror(channel: nil, chats: [late], items: items, checkpoint: "channel:b1", upTo: 2))
  #expect(try await b.session(late.sessionID) == nil)
  #expect(try await b.items(sessionID: channel.session("b", 1)).count == 1)

  // Written again, the old machine's session comes after its chat's row.
  _ = try await a.updateSession(channel.session("a", 7), inboxPinned: true)
  // One library hears of the deletion first, the others have the old machine's copy already.
  try await sync(away, from: b)
  try await sync(away, from: a)
  try await sync(b, from: a)
  try await sync(a, from: b)
  for library in [a, b, away] {
    #expect(try await library.savedChannels().chats.allSatisfy { $0.conversationID == 1 })
    #expect(try await library.session(channel.session("a", 7)) == nil)
  }
}

/// Whatever order a deleted thread's session, chat, title and messages arrive in, before or after its
/// deletion, all of it goes; also when no chat row comes, as for a session a move carried over.
@Test(arguments: [true, false]) func aDeletedThreadGoesInWhateverOrderItsRowsArrive(withChat: Bool) async throws {
  let a = try await makeLibrary("a"), b = try await makeLibrary("b")
  let channel = MovingChannel(threads: [7])
  try await channel.save(on: a, as: "a")
  let thread = channel.session("a", 7), main = channel.session("a", 1)
  for session in [thread, main] {
    _ = try await a.appendItem(sessionID: session, content: .userMessage(text: "See https://swift.org/blog", attachments: []))
  }
  var deleted = MovingChannel(threads: [])
  deleted.deleted = [7: Date()]
  try await deleted.save(on: b, as: "b", only: [])
  let theirs = try await a.pull(after: 0, limit: 500).rows, mine = try await b.pull(after: 0, limit: 500).rows
  let rest = theirs.filter { $0.id != thread && $0.values["session_id"] != .text(thread) }
  let rows = theirs.filter { ($0.id == thread || $0.values["session_id"] == .text(thread)) && (withChat || $0.table != "channel_chats") }
    + mine.filter { $0.table == "deleted_channel_threads" }
  #expect(Set(rows.map(\.table)).isSuperset(of: ["sessions", "session_items", "deleted_channel_threads"]))
  #expect(rows.contains { $0.table == "channel_chats" } == withChat)

  func orders(_ rows: [SyncRow]) -> [[SyncRow]] {
    rows.isEmpty ? [[]] : rows.indices.flatMap { index in
      var others = rows
      let row = others.remove(at: index)
      return orders(others).map { [row] + $0 }
    }
  }
  for order in orders(rows) {
    let library = try await makeLibrary("w")
    let left = try await library.write { writer in
      for row in rest + order { try writer.apply(row) }
      return try ["sessions WHERE deleted = 0 AND id", "session_items WHERE deleted = 0 AND session_id", "library_items WHERE session_id"].map {
        (try writer.db.query("SELECT 1 FROM \($0) = ?", [.text(thread)]).count, try writer.db.query("SELECT 1 FROM \($0) = ?", [.text(main)]).count)
      }
    }
    #expect(left.map(\.0) == [0, 0, 0] && left.map(\.1) == [1, 1, 1], "\(order.map(\.table)) \(left)")
    #expect(try await library.savedChannels().chats.map(\.conversationID) == [1])
  }
}

/// Deleting the channel for good does not bring back a thread deleted before, from a machine that was away.
@Test func aDeletedThreadStaysDeletedAfterItsChannelIsPurged() async throws {
  let a = try await makeLibrary("a"), away = try await makeLibrary("w")
  var channel = MovingChannel(threads: [7])
  // The copy of an earlier stint that only the machine away still holds.
  try await channel.save(on: away, as: "old")
  channel.threads = []
  channel.deleted = [7: Date()]
  try await channel.save(on: a, as: "a")
  try await a.purgeChannel("b1")
  try await sync(a, from: away)
  try await sync(away, from: a)
  for library in [a, away] {
    #expect(try await library.session(channel.session("old", 7)) == nil)
    #expect(try await !library.savedChannels().chats.contains { $0.conversationID == 7 })
  }
}

/// A channel deleted for good stays deleted in every library: the chats only a machine that was away
/// still holds, its main chat too, go whether its copy or the deletion arrives first.
@Test(arguments: [true, false]) func aChannelDeletedForGoodNeverComesBack(copyFirst: Bool) async throws {
  let a = try await makeLibrary("a"), away = try await makeLibrary("w"), other = try await makeLibrary("o")
  let channel = MovingChannel(threads: [7])
  // The chats of an earlier stint, which only the machine away has heard of.
  try await channel.save(on: away, as: "old")
  _ = try await away.appendItem(sessionID: channel.session("old", 1), content: .userMessage(text: "Hi", attachments: []))
  try await channel.save(on: a, as: "a")
  try await a.purgeChannel("b1")
  try await sync(other, from: copyFirst ? away : a)
  try await sync(other, from: copyFirst ? a : away)
  try await sync(a, from: away)
  try await sync(away, from: a)
  for library in [a, away, other] {
    let saved = try await library.savedChannels()
    #expect(saved.channels.isEmpty && saved.chats.isEmpty)
    for conversation in [1, 7] { #expect(try await library.session(channel.session("old", conversation)) == nil) }
    #expect(try await library.items(sessionID: channel.session("old", 1)).isEmpty)
  }
  // Nor does a late push of the machine it ran on bring anything of it back.
  try await channel.save(on: a, as: "late")
  #expect(try await a.savedChannels().chats.isEmpty)
}

/// Only its own machine deletes a channel for good. One in the Trash keeps every chat, and a machine that
/// drops what an unfinished move left there, before it knows whose channel it is, deletes nothing elsewhere.
@Test func neitherTheTrashNorAMoveDeletesAChannelForGood() async throws {
  let a = try await makeLibrary("a"), b = try await makeLibrary("b")
  let channel = MovingChannel(threads: [7])
  try await channel.save(on: a, as: "a")
  let left = ChannelMirror.Chat(sessionID: channel.session("b", 1), channelID: "b1", conversationID: 1, kind: .main,
                                parentConversationID: nil, title: "Ada", pinned: false, createdAt: Date())
  try await b.saveChannelMirror(ChannelMirror(channel: nil, chats: [left], items: [], checkpoint: "channel:b1", upTo: 1))
  try await b.purgeChannel("b1")
  try await a.saveChannelMirror(ChannelMirror(channel: .init(id: "b1", name: "Ada", trashed: true, createdAt: Date(timeIntervalSince1970: 1)),
                                              chats: [], items: [], checkpoint: "channel:b1", upTo: 1))
  try await sync(a, from: b)
  try await sync(b, from: a)
  for library in [a, b] {
    #expect(Set(try await library.savedChannels().chats.map(\.session.id)) == [channel.session("a", 1), channel.session("a", 7)])
  }
}

/// A thread's session whose thread was never saved where it began still passes to the main chat of the
/// machine the channel moved to, once the thread is deleted there.
@Test func aThreadMovedBeforeItWasSavedStillPassesItsSessionsOn() async throws {
  let a = try await makeLibrary("a"), b = try await makeLibrary("b"), worker = try await makeLibrary("w")
  var channel = MovingChannel(threads: [])
  try await channel.save(on: a, as: "a")
  let session = try await channel.start(on: worker, from: 9, at: "a")
  try await sync(b, from: a)
  try await b.setChannelHost("b1", b.machineID)
  channel.threads = [9]
  try await channel.save(on: b, as: "b")
  try await a.removeChannelChats("b1")
  channel.threads = []
  channel.deleted = [9: Date()]
  try await channel.save(on: b, as: "b")
  try await Task.sleep(for: .milliseconds(20))
  _ = try await worker.appendItem(sessionID: session, content: .notice(Notice(kind: .turnEnded, text: "completed")))
  for from in [a, b] { try await sync(worker, from: from) }
  for from in [a, worker] { try await sync(b, from: from) }

  let main = channel.session("b", 1)
  #expect(try await worker.transferredManager(main, channelID: "b1", of: session))
  let left = try await b.channelsLeftBehind()
  #expect(left.map(\.sessionID) == [session])
  let owed = try await b.subagents(left.map { ($0.sessionID, $0.goneAt) }, ofChannel: "b1", reportsIn: main).filter(\.due)
  #expect(owed.map(\.session.id) == [session])
}

/// A channel moving here is not ready until this library holds it, its chats
/// and its entries up to where the old machine had saved them.
@Test func aMovedChannelWaitsForItsEntries() async throws {
  let a = try await makeLibrary("a"), b = try await makeLibrary("b")
  let chat = ChannelMirror.Chat(sessionID: "channel:a:b1:1", channelID: "b1", conversationID: 1, kind: .main,
                                parentConversationID: nil, title: "Ada", pinned: false, createdAt: Date())
  try await a.saveChannelMirror(ChannelMirror(channel: ChannelMirror.Channel(id: "b1", name: "Ada", trashed: false, createdAt: Date()),
                                              chats: [chat], items: [], checkpoint: "channel:b1", upTo: 5))
  var move = try await a.channelsTransferExpected("b1")
  #expect(move.checkpoints == ["channel:b1": 5])
  #expect(try await b.channelsTransferMissing(move, sessions: "b") == "channel b1")
  try await sync(b, from: a)
  #expect(try await b.channelsTransferMissing(move, sessions: "b") == "chat channel:b:b1:1")
  // This machine's runtime saves the chat under its own session.
  var here = chat
  here.sessionID = "channel:b:b1:1"
  try await b.saveChannelMirror(ChannelMirror(channel: nil, chats: [here], items: [], checkpoint: "channel:b1", upTo: 5))
  #expect(try await b.channelsTransferMissing(move, sessions: "b") == nil)
  // A thread deleted just before the move, whose saved copy the old machine still held.
  var thread = chat
  thread.sessionID = "channel:a:b1:7"
  thread.conversationID = 7
  thread.kind = .thread
  try await a.saveChannelMirror(ChannelMirror(channel: nil, chats: [thread], items: [], checkpoint: "channel:b1", upTo: 5))
  move = try await a.channelsTransferExpected("b1")
  try await b.carryChannelChats(move, sessions: "b")
  #expect(try await b.channelsTransferMissing(move, sessions: "b") == "chat channel:b:b1:7")
  try await b.saveChannelMirror(ChannelMirror(channel: nil, chats: [here], deletedThreads: [
    .init(channelID: "b1", conversationID: 7, deletedAt: Date())], items: [],
                                              checkpoint: "channel:b1", upTo: 5))
  #expect(try await b.channelsTransferMissing(move, sessions: "b") == nil)
  #expect(try await b.session("channel:b:b1:7") == nil)
  // The old machine had saved further than this library holds.
  move.checkpoints["channel:b1"] = 9
  #expect(try await b.channelsTransferMissing(move, sessions: "b") == "the entries of channel:b1")
}

/// Two libraries that hold channel b1 on `mac`, with its main chat.
private func channelOnMac() async throws -> (mac: Library, laptop: Library) {
  let mac = try await makeLibrary("mac"), laptop = try await makeLibrary("laptop")
  let chat = "channel:\(mac.machineID):1:b1:1"
  try await mac.put("channels", id: "b1", ["name": .text("Ada"), "machine_id": .text(mac.machineID)])
  try await mac.put("sessions", id: chat, ["machine_id": .text(mac.machineID), "runtime": .text(RuntimeKind.channels.rawValue)])
  try await mac.put("channel_chats", id: chat, ["session_id": .text(chat), "channel_id": .text("b1"),
                                                "conversation_id": .integer(1), "kind": .text("main")])
  try await sync(laptop, from: mac)
  return (mac, laptop)
}

private func channelTimer(_ library: Library, _ prompt: String, id: String? = nil, enabled: Bool = true) async throws -> String {
  try await library.saveSchedule(id: id, ScheduleDraft(
    machineID: library.machineID, kind: .timer, title: prompt, prompt: prompt, sessionID: "channel:\(library.machineID):1:b1:1",
    startsAt: Date().addingTimeInterval(3600), timeZone: "UTC", enabled: enabled)).id
}

/// The chat of channel b1 that `library` saves once the channel is there.
private func saveChannelChat(_ library: Library) async throws -> String {
  let chat = "channel:\(library.machineID):2:b1:1"
  try await library.put("sessions", id: chat, ["machine_id": .text(library.machineID), "runtime": .text(RuntimeKind.channels.rawValue)])
  try await library.put("channel_chats", id: chat, ["session_id": .text(chat), "channel_id": .text("b1"),
                                                    "conversation_id": .integer(1), "kind": .text("main")])
  return chat
}

@Test func aChannelsTimerIsDeletedOnlyOnceItsThreadIsRecordedAsDeleted() async throws {
  let (mac, _) = try await channelOnMac()
  func timer(_ conversation: Int) async throws -> String {
    try await mac.saveSchedule(id: nil, ScheduleDraft(
      machineID: mac.machineID, kind: .timer, title: "Look", prompt: "Look", sessionID: "channel:\(mac.machineID):1:b1:\(conversation)",
      startsAt: Date().addingTimeInterval(3600), timeZone: "UTC", enabled: true)).id
  }
  func thread(_ stint: Int, _ conversation: Int) async throws -> String {
    let chat = "channel:\(mac.machineID):\(stint):b1:\(conversation)"
    try await mac.put("sessions", id: chat, ["machine_id": .text(mac.machineID), "runtime": .text(RuntimeKind.channels.rawValue)])
    try await mac.put("channel_chats", id: chat, ["session_id": .text(chat), "channel_id": .text("b1"),
                                                  "conversation_id": .integer(Int64(conversation)), "kind": .text("thread")])
    return chat
  }
  let main = try await timer(1), unknown = try await timer(7), left = try await timer(8), deleted = try await timer(9), unsaved = try await timer(10)
  // Thread 8's chat went with an earlier move away; the channel is back, and has not saved it again yet.
  try await mac.deleteSession(try await thread(0, 8))
  _ = try await thread(1, 9)
  #expect(try await mac.channelTimers(held: []).keys.sorted() == [main, deleted].sorted())
  // Thread 10 was deleted before its chat was ever saved here.
  for thread in [9, 10] { try await mac.put("deleted_channel_threads", id: "b1:\(thread)", ["deleted_at": .integer(1)]) }
  #expect(try await mac.channelTimers(held: ["b1"]).isEmpty)
  #expect(try await mac.schedule(deleted) != nil)
  #expect(try await mac.channelTimers(held: []).keys.sorted() == [main])
  for id in [deleted, unsaved] { #expect(try await mac.schedule(id) == nil) }
  for id in [unknown, left] { #expect(try await mac.schedule(id) != nil) }
  _ = try await thread(1, 7)
  #expect(try await mac.channelTimers(held: []).keys.sorted() == [main, unknown].sorted())
}

@Test func aChannelsTimerChangedAsItMovesKeepsTheChangeWhateverTheClocksSay() async throws {
  let (mac, laptop) = try await channelOnMac()
  let early = try await channelTimer(mac, "Old"), gone = try await channelTimer(mac, "Old")
  let late = try await channelTimer(mac, "Old"), lateGone = try await channelTimer(mac, "Old")
  // Written by a machine whose clock is a minute ahead.
  for id in [early, gone, late, lateGone] {
    var row = try #require(try await mac.row("schedules", id: id))
    var stamp = try #require(Stamp(text: row.stamp))
    stamp.time += 60_000
    row.stamp = stamp.text
    for library in [mac, laptop] { try await library.apply(SyncPage(rows: [row], next: 0, more: false), from: "ahead") }
  }
  let sent = try await mac.channelTimersToMove("b1", size: 1 << 20)
  #expect(sent.rows.count == 4)
  // Changed once the timers were read, and known on the new machine before the switch.
  _ = try await channelTimer(mac, "New", id: early, enabled: false)
  try await mac.deleteSchedule(gone)
  try await sync(laptop, from: mac)
  // Changed as well, and known there only after it.
  _ = try await channelTimer(mac, "New", id: late, enabled: false)
  try await mac.deleteSchedule(lateGone)
  let chat = try await saveChannelChat(laptop)
  try await laptop.setChannelHost("b1", laptop.machineID, timers: sent)
  _ = try await laptop.channelTimers(held: [])
  #expect(try await laptop.schedule(early)?.draft.enabled == false)
  #expect(try await laptop.schedule(gone) == nil)

  try await sync(mac, from: laptop)
  _ = try await mac.channelTimers(held: [])
  try await sync(laptop, from: mac)
  try await sync(mac, from: laptop)
  for library in [mac, laptop] {
    #expect(try await library.schedules().count == 2)
    for id in [early, late] {
      let entry = try await library.schedule(id)
      #expect(entry?.draft.prompt == "New" && entry?.draft.enabled == false)
      #expect(entry?.machineID == laptop.machineID && entry?.draft.sessionID == chat)
    }
  }
  #expect(try await contents(mac) == contents(laptop))
}

@Test func aChannelsTimersFireWhereItRunsAndOnlyThereWithNothingFromTheMachineItLeft() async throws {
  let (mac, laptop) = try await channelOnMac()
  let id = try await channelTimer(mac, "Old")
  #expect(try await mac.runnableSchedules(held: []).map(\.entry.id) == [id])
  try await sync(laptop, from: mac)
  #expect(try await laptop.runnableSchedules(held: []).isEmpty)
  // Deleted there, which the new machine learns from the move alone; the timer it holds already does not fit.
  let gone = try await channelTimer(mac, "Old")
  try await sync(laptop, from: mac)
  try await mac.deleteSchedule(gone)
  let sent = try await mac.channelTimersToMove("b1", size: 600)
  #expect(sent.rows.map(\.id) == [gone] && sent.rows[0].deleted)

  let chat = try await saveChannelChat(laptop)
  try await laptop.setChannelHost("b1", laptop.machineID, timers: sent)
  #expect(try await laptop.runnableSchedules(held: ["b1"]).isEmpty)
  #expect(try await laptop.channelTimers(held: ["b1"]).isEmpty)
  let here = try await laptop.runnableSchedules(held: []).map(\.entry)
  #expect(here.map(\.id) == [id] && here.first?.machineID == laptop.machineID && here.first?.draft.sessionID == chat)
  #expect(try await laptop.channelTimers(held: []).keys.sorted() == [id])
  // The machine it left knows only that it left.
  try await mac.setChannelHost("b1", laptop.machineID)
  try await mac.removeChannelChats("b1")
  #expect(try await mac.runnableSchedules(held: []).isEmpty)
  #expect(try await mac.channelTimers(held: []).isEmpty)
  // Nor does the timer go when that machine does.
  try await laptop.delete("machines", id: mac.machineID)
  #expect(try await laptop.runnableSchedules(held: []).map(\.entry.id) == [id])
}

/// Nor does a move's switch bring one back, when the deletion is known here before the channel's row goes.
@Test func aChannelDeletedForGoodGetsNoNewMachine() async throws {
  let a = try await makeLibrary("a"), b = try await makeLibrary("b")
  try await MovingChannel(threads: [7]).save(on: a, as: "a")
  try await sync(b, from: a)
  try await b.write { try $0.recordDeletedChannel("b1") }
  await #expect(throws: LibraryError.self) { try await b.setChannelHost("b1", b.machineID) }
  #expect(try await b.channelHost("b1") == a.machineID)
}

/// A save made only over what is stored writes nothing when that is what it says already, so it never
/// counts as newer than an edit another machine made meanwhile.
@Test func aSaveOverTheSameValueIsNoNewerEdit() async throws {
  let a = try await makeLibrary("a"), b = try await makeLibrary("b")
  try await a.setSetting("theme", to: .string("dark"))
  try await sync(b, from: a)
  try await b.setSetting("theme", to: .string("light"))
  try await Task.sleep(for: .milliseconds(5))
  #expect(try await a.setSetting("theme", to: .string("dark"), replacing: .string("dark")).value == .string("dark"))
  try await sync(a, from: b)
  try await sync(b, from: a)
  for library in [a, b] { #expect(try await library.setting("theme")?.value == .string("light")) }
}
