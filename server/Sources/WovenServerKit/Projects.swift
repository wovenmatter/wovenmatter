import Foundation
import WovenLibrary
import WovenProtocol

/// Projects and their folders. A project is one name in the sidebar; a folder is a
/// directory on one machine, in one project. A folder is created by the server of the
/// machine that will own it, so a new blank directory is made on that machine's own disk.
/// Where a new chat in a project starts depends on which machines are online now.
func registerProjects(_ router: inout Router, library: Library, peers: PeerSync, root: URL) {
  let folderQueue = FolderQueue()
  @Sendable func online() async -> Set<String> {
    await peers.onlineMachineIDs().union([library.machineID])
  }
  @Sendable func project(_ id: String) async throws -> Project {
    guard let project = try await library.project(id, online: await online()) else {
      throw ProtocolError(.notFound, "No project \(id).")
    }
    return project
  }
  router.on(ListProjects.self) { _, _ in
    try await library.projects(online: await online())
  }
  router.on(UpdateProject.self) { request, _ in
    let name = request.name?.trimmingCharacters(in: .whitespacesAndNewlines)
    if name?.isEmpty == true { throw ProtocolError(.badRequest, "A project needs a name.") }
    let defaultMachine: String?? = request.defaultMachineID.map { $0.isEmpty ? nil : $0 }
    if let machine = defaultMachine ?? nil, try await project(request.projectID).machineIDs.contains(machine) == false {
      throw ProtocolError(.badRequest, "That device is not in this project.")
    }
    try await library.updateProject(request.projectID, name: name, pinned: request.pinned,
                                      defaultMachineID: defaultMachine)
    return try await project(request.projectID)
  }
  router.on(OrderProjects.self) { request, _ in
    try await library.orderProjects(request.projectIDs)
    return Done()
  }
  router.on(UnlinkProjectDevice.self) { request, _ in
    try await library.unlinkDevice(request.machineID, from: request.projectID)
    return try await project(request.projectID)
  }
  router.on(DeleteProject.self) { request, _ in
    try await library.deleteProject(request.projectID)
    return Done()
  }
  router.on(CreateFolder.self) { request, _ in
    let name = request.name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !name.isEmpty else { throw ProtocolError(.badRequest, "A project needs a name.") }
    return try await folderQueue.run {
      if let given = request.path {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: given, isDirectory: &isDirectory), isDirectory.boolValue else {
          throw ProtocolError(.notFound, "There is no directory \(given).")
        }
        return try await library.createFolder(name: name, path: given, projectID: request.projectID)
      }
      if let id = request.projectID { _ = try await project(id) }
      return try await library.createFolder(name: name, path: try makeDirectory(named: name, in: root).path, managed: true,
                                            projectID: request.projectID)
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
      try await library.deleteFolder(request.folderID, in: request.projectID)
      return Done()
    }
    return try await folderQueue.run {
      // Already gone: a retry of a removal that got this far before.
      guard let folder = try await library.folder(request.folderID) else { return Done() }
      let directory = try managedDirectory(of: folder, machineID: library.machineID, root: root)
      // The folder goes first, and only if it is still where the person removed it from,
      // so a directory that has since moved to another project is kept. Nothing links
      // the directory again before it goes: folders here are made one at a time.
      try await library.deleteFolder(request.folderID, in: request.projectID)
      if FileManager.default.fileExists(atPath: directory.path) { try FileManager.default.removeItem(at: directory) }
      return Done()
    }
  }
  router.on(ListDirectories.self) { request, _ in
    try listDirectories(request.path)
  }
  router.on(CheckFolderRepository.self) { request, _ in
    guard let folder = try await library.folder(request.folderID) else {
      throw ProtocolError(.notFound, "No folder \(request.folderID).")
    }
    guard folder.machineID == library.machineID else {
      throw ProtocolError(.notOwner, "That folder is on another machine.", machineID: folder.machineID)
    }
    let git = Git(folder.path)
    return FolderRepository(isRepository: await git?.line("rev-parse", "--verify", "-q", "HEAD^{commit}") != nil)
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

/// A new empty directory in `root`, named after the project; a number is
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
