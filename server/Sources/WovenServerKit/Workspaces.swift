import Foundation
import WovenLibrary
import WovenProtocol

/// Workspaces and their folders. A workspace is one name in the sidebar; a folder is a
/// directory on one machine, in one workspace. A folder is created by the server of the
/// machine that will own it, so a new blank directory is made on that machine's own disk.
/// Where a new chat in a workspace starts depends on which machines are online now.
func registerWorkspaces(_ router: inout Router, library: Library, peers: PeerSync, root: URL) {
  let folderQueue = FolderQueue()
  @Sendable func online() async -> Set<String> {
    await peers.onlineMachineIDs().union([library.machineID])
  }
  @Sendable func workspace(_ id: String) async throws -> Workspace {
    guard let workspace = try await library.workspace(id, online: await online()) else {
      throw ProtocolError(.notFound, "No workspace \(id).")
    }
    return workspace
  }
  router.on(ListWorkspaces.self) { _, _ in
    try await library.workspaces(online: await online())
  }
  router.on(UpdateWorkspace.self) { request, _ in
    let name = request.name?.trimmingCharacters(in: .whitespacesAndNewlines)
    if name?.isEmpty == true { throw ProtocolError(.badRequest, "A workspace needs a name.") }
    let defaultMachine: String?? = request.defaultMachineID.map { $0.isEmpty ? nil : $0 }
    if let machine = defaultMachine ?? nil, try await workspace(request.workspaceID).machineIDs.contains(machine) == false {
      throw ProtocolError(.badRequest, "That device is not in this workspace.")
    }
    try await library.updateWorkspace(request.workspaceID, name: name, pinned: request.pinned,
                                      defaultMachineID: defaultMachine)
    return try await workspace(request.workspaceID)
  }
  router.on(OrderWorkspaces.self) { request, _ in
    try await library.orderWorkspaces(request.workspaceIDs)
    return Done()
  }
  router.on(UnlinkWorkspaceDevice.self) { request, _ in
    try await library.unlinkDevice(request.machineID, from: request.workspaceID)
    return try await workspace(request.workspaceID)
  }
  router.on(DeleteWorkspace.self) { request, _ in
    try await library.deleteWorkspace(request.workspaceID)
    return Done()
  }
  router.on(CreateFolder.self) { request, _ in
    let name = request.name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !name.isEmpty else { throw ProtocolError(.badRequest, "A workspace needs a name.") }
    return try await folderQueue.run {
      if let given = request.path {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: given, isDirectory: &isDirectory), isDirectory.boolValue else {
          throw ProtocolError(.notFound, "There is no directory \(given).")
        }
        return try await library.createFolder(name: name, path: given, workspaceID: request.workspaceID)
      }
      if let id = request.workspaceID { _ = try await workspace(id) }
      return try await library.createFolder(name: name, path: try makeDirectory(named: name, in: root).path, managed: true,
                                            workspaceID: request.workspaceID)
    }
  }
  router.on(UpdateFolder.self) { request, _ in
    let references = request.references.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    if references.contains(where: { !$0.hasPrefix("/") }) {
      throw ProtocolError(.badRequest, "Give each other directory as a full path.")
    }
    return try await library.setFolderReferences(request.folderID, references)
  }
  router.on(DeleteFolder.self) { request, _ in
    guard request.deleteDirectory else {
      try await library.deleteFolder(request.folderID, in: request.workspaceID)
      return Done()
    }
    return try await folderQueue.run {
      // Already gone: a retry of a removal that got this far before.
      guard let folder = try await library.folder(request.folderID) else { return Done() }
      let directory = try managedDirectory(of: folder, machineID: library.machineID, root: root)
      // The folder goes first, and only if it is still where the person removed it from,
      // so a directory that has since moved to another workspace is kept. Nothing links
      // the directory again before it goes: folders here are made one at a time.
      try await library.deleteFolder(request.folderID, in: request.workspaceID)
      if FileManager.default.fileExists(atPath: directory.path) { try FileManager.default.removeItem(at: directory) }
      return Done()
    }
  }
  router.on(ListDirectories.self) { request, _ in
    try listDirectories(request.path)
  }
}

/// Makes this machine's folders, and removes their directories, one at a time.
private actor FolderQueue {
  private var last: Task<Void, Never>?

  func run<T: Sendable>(_ body: @escaping @Sendable () async throws -> T) async throws -> T {
    let previous = last
    let task = Task {
      await previous?.value
      return try await body()
    }
    last = Task { _ = try? await task.value }
    return try await task.value
  }
}

/// The directory the server made for a folder of this machine, which it may delete.
/// A directory the person linked is never deleted.
private func managedDirectory(of folder: Folder, machineID: String, root: URL) throws -> URL {
  guard folder.machineID == machineID else {
    throw ProtocolError(.notOwner, "Only the machine that owns \(folder.path) can delete it.",
                        machineID: folder.machineID)
  }
  guard folder.managed else {
    throw ProtocolError(.refused, "\(folder.path) is a directory of yours; Woven does not delete it.")
  }
  let directory = URL(fileURLWithPath: folder.path, isDirectory: true).standardizedFileURL
  guard directory.deletingLastPathComponent().path == root.standardizedFileURL.path else {
    throw ProtocolError(.refused, "\(folder.path) is not in \(root.path), where Woven makes folders.")
  }
  return directory
}

/// A new empty directory in `root`, named after the workspace; a number is
/// added when that name is taken.
private func makeDirectory(named name: String, in root: URL) throws -> URL {
  let base = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  for attempt in 1...1000 {
    let url = root.appendingPathComponent(attempt == 1 ? base : "\(base) \(attempt)", isDirectory: true)
    do {
      try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
      return url
    } catch CocoaError.fileWriteFileExists {
      continue
    }
  }
  throw ProtocolError(.failed, "Could not make a directory for \(name) in \(root.path).")
}

/// At most this many directories are listed.
private let directoryLimit = 500

private func listDirectories(_ path: String?) throws -> DirectoryListing {
  let home = FileManager.default.homeDirectoryForCurrentUser
  let given = path?.trimmingCharacters(in: .whitespacesAndNewlines)
  guard given.map({ $0.isEmpty || $0.hasPrefix("/") }) ?? true else {
    throw ProtocolError(.badRequest, "\(given ?? "") is not an absolute path.")
  }
  let url = (given.flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) } ?? home).standardizedFileURL
  var isDirectory: ObjCBool = false
  guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue else {
    throw ProtocolError(.notFound, "There is no directory \(url.path).")
  }
  let contents: [URL]
  do {
    contents = try FileManager.default.contentsOfDirectory(
      at: url, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
  } catch CocoaError.fileReadNoPermission {
    // macOS privacy protection (Desktop, Documents, Downloads) and file permissions.
    throw ProtocolError(.refused, "Woven is not allowed to open \(url.path).")
  }
  let directories = contents
    .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
    .map { DirectoryListing.Entry(name: $0.lastPathComponent, path: $0.standardizedFileURL.path) }
    .sorted { ($0.name.lowercased(), $0.name) < ($1.name.lowercased(), $1.name) }
  let parent = url.path == "/" ? nil : url.deletingLastPathComponent().standardizedFileURL.path
  return DirectoryListing(path: url.path, parent: parent, directories: Array(directories.prefix(directoryLimit)),
                          truncated: directories.count > directoryLimit)
}
