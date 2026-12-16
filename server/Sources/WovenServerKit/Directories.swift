import Foundation
import WovenLibrary
import WovenProtocol

/// The directories of this machine, for choosing a folder's.
func registerDirectories(_ router: inout Router, library: Library) {
  router.on(CheckFolderRepository.self) { request, _ in
    guard let folder = try await library.folder(request.folderID) else {
      throw ProtocolError(.notFound, "No folder \(request.folderID).")
    }
    guard folder.machineID == library.machineID else {
      throw ProtocolError(.notOwner, "That folder is on another machine.", machineID: folder.machineID)
    }
    return FolderRepository(isRepository: await CodeMove.offersWorktree(folder.path))
  }
  router.on(ListDirectories.self) { request, _ in
    try listDirectories(request.path)
  }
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
