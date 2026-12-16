import Foundation
import WovenLibrary
import WovenProtocol

/// The git work that moves with a chat (`CarriedCode`): packed where the
/// chat leaves, set up where it arrives. The commit it is on, its branch,
/// and its uncommitted changes, staged and not, untracked files included,
/// come along as commits in a git bundle that leaves out what the
/// repository's remotes already have. Nothing here runs a git hook, changes
/// the person's index or switches the branch of a checkout: the work lands
/// in the folder itself only when that is clean and on the same commit and
/// branch, and in a new worktree of its repository otherwise.
extension CodeMove {
  /// The most a move carries of work no remote has.
  static let limit: Int64 = 50 << 20

  // MARK: Packing

  /// The repository `pack` would name for the work in `directory`, without
  /// packing it; nil when `directory` is not in a git repository with a commit.
  static func repository(of directory: String) async -> String? {
    guard let git = Git(directory), await git.line("rev-parse", "--verify", "-q", "HEAD^{commit}") != nil else { return nil }
    return await identity(git)
  }

  /// The git work in `directory`, its bundle stored in the content store;
  /// nil when `directory` is not in a git repository with a commit.
  static func pack(_ directory: String, library: Library) async throws -> CarriedCode? {
    guard let git = Git(directory), let top = await git.line("rev-parse", "--show-toplevel"),
          let tip = await git.line("rev-parse", "--verify", "-q", "HEAD^{commit}"),
          let repository = await identity(git) else { return nil }
    try await settled(git)
    let remote = await remoteURL(git)
    let branch = await git.line("symbolic-ref", "--quiet", "--short", "HEAD")
    let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("woven-move-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: scratch) }
    let tipTree = try await git.must("rev-parse", "HEAD^{tree}")

    // The working tree, untracked files included, through an index of its own:
    // a copy of the person's, whose file stamps spare git reading every file.
    let index = await git.line("rev-parse", "--path-format=absolute", "--git-path", "index")
    let snapshotFile = scratch.appendingPathComponent("snapshot-index").path
    let snapshotIndex = ["GIT_INDEX_FILE": snapshotFile]
    if let index, FileManager.default.fileExists(atPath: index) {
      try FileManager.default.copyItem(atPath: index, toPath: snapshotFile)
    } else {
      try await git.must(["read-tree", "HEAD"], snapshotIndex)
    }
    try await git.must(["add", "--all", "--", ":/"], snapshotIndex)
    let snapshotTree = try await git.must(["write-tree"], snapshotIndex)
    let snapshot = snapshotTree == tipTree ? tip : try await git.commit(snapshotTree, on: tip, "Woven Matter move")

    // What was staged, from a copy of the person's index, which stays as it was.
    var staged: String?
    if let index, FileManager.default.fileExists(atPath: index) {
      let copy = scratch.appendingPathComponent("staged-index")
      try FileManager.default.copyItem(atPath: index, toPath: copy.path)
      if let stagedTree = await git.line(["write-tree"], ["GIT_INDEX_FILE": copy.path]), stagedTree != tipTree {
        staged = try await git.commit(stagedTree, on: tip, "Woven Matter move, staged")
      }
    }

    // What no remote has goes in a bundle, under refs of this move's own.
    let refs = "refs/woven/move/\(UUID().uuidString.lowercased())"
    let tips = [("snapshot", snapshot), ("staged", staged)].compactMap { name, commit in commit.map { ("\(refs)/\(name)", $0) } }
    var bundle: String?
    do {
      for (ref, commit) in tips { try await git.must("update-ref", ref, commit) }
      bundle = try await packBundle(git, refs: tips, in: scratch, library: library, hasRemote: remote != nil)
    } catch {
      for (ref, _) in tips { await git.run(["update-ref", "-d", ref]) }
      throw error
    }
    for (ref, _) in tips { await git.run(["update-ref", "-d", ref]) }
    // A clone is named as the repository: by its remote, else its directory here.
    let name = remote.flatMap(repositoryName) ?? URL(fileURLWithPath: top).lastPathComponent
    return CarriedCode(repository: repository, remote: remote, name: name,
                       path: relative(directory, to: top), branch: branch, tip: tip,
                       snapshot: snapshot, staged: staged, bundle: bundle)
  }

  /// Refuses a repository in the middle of a merge, rebase, cherry-pick or
  /// revert, or with conflicts: state a snapshot of its work cannot hold.
  static func settled(_ directory: String) async throws {
    if let git = Git(directory) { try await settled(git) }
  }

  private static func settled(_ git: Git) async throws {
    for marker in ["MERGE_HEAD", "rebase-merge", "rebase-apply", "CHERRY_PICK_HEAD", "REVERT_HEAD"] {
      if let path = await git.line("rev-parse", "--path-format=absolute", "--git-path", marker),
         FileManager.default.fileExists(atPath: path) {
        throw Failure("The repository is in the middle of a merge, rebase, cherry-pick or revert. Finish or abort it, then move the chat.")
      }
    }
    if await git.line("ls-files", "--unmerged") != nil {
      throw Failure("The repository has conflicts. Resolve them, then move the chat.")
    }
  }

  /// The bundle of what no remote has of `refs`, stored; nil when there is nothing.
  private static func packBundle(_ git: Git, refs: [(String, String)], in scratch: URL, library: Library,
                                 hasRemote: Bool) async throws -> String? {
    let unpushed = Int(try await git.must(["rev-list", "--count"] + refs.map(\.1) + ["--not", "--remotes"])) ?? 1
    guard unpushed > 0 else { return nil }
    let file = scratch.appendingPathComponent("move.bundle")
    try await git.must(["bundle", "create", "-q", file.path] + refs.map(\.0) + ["--not", "--remotes"])
    let size = (try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value ?? 0
    guard size <= limit else {
      throw Failure(hasRemote
        ? "The work not on the repository's remotes is \(size >> 20) MiB, over the \(limit >> 20) MiB a move carries. Push it, then move again."
        : "The repository has no remote, and its history is \(size >> 20) MiB, over the \(limit >> 20) MiB a move carries. "
          + "Push it to a remote, then move again.")
    }
    return try await library.storeContent(movingFile: file)
  }

  // MARK: Landing

  /// The copy of `repository` (`CarriedCode.repository`) in `folder`: the
  /// folder itself, or a directory right inside it, as a clone made by a
  /// move is; nil when there is none.
  static func copy(of repository: String, in folder: String) async -> String? {
    if let git = Git(folder), let top = await git.line("rev-parse", "--show-toplevel"), await identity(git) == repository {
      return top
    }
    let entries = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
    for entry in entries.sorted() where !entry.hasPrefix(".") {
      let path = URL(fileURLWithPath: folder).appendingPathComponent(entry).path
      guard FileManager.default.fileExists(atPath: path + "/.git"), let git = Git(path),
            await git.line("rev-parse", "--show-toplevel") != nil, await identity(git) == repository else { continue }
      return path
    }
    return nil
  }

  /// Sets the work up in the copy of its repository in `folder` (`copy`),
  /// from its bundle at `bundle` when it has one; returns where the chat
  /// works now. Fails when the folder holds no copy (`Mismatch`), or when
  /// the work cannot be set up there; nothing it did is left behind then.
  static func land(_ code: CarriedCode, in folder: String, bundle: URL?, worktrees: URL) async throws -> Landed {
    guard let found = await copy(of: code.repository, in: folder), let git = Git(found),
          let top = await git.line("rev-parse", "--show-toplevel") else { throw Mismatch() }
    var undo: [@Sendable () async -> Void] = []
    do {
      let landed = try await land(code, git: git, top: top, bundle: bundle, worktrees: worktrees, undo: &undo)
      // Only the refs it fetched go, first in the list.
      await undo.first?()
      return landed
    } catch {
      for step in undo.reversed() { await step() }
      throw error
    }
  }

  private static func land(_ code: CarriedCode, git: Git, top: String, bundle: URL?, worktrees: URL,
                           undo: inout [@Sendable () async -> Void]) async throws -> Landed {
    let lacking = Failure("This copy of the repository lacks commits the work builds on, even after fetching. "
                          + "Pull them here, then move again.")
    let arriving = "refs/woven/arriving/\(UUID().uuidString.lowercased())"
    undo.append {
      let refs = await git.line("for-each-ref", "--format=%(refname)", arriving) ?? ""
      for ref in refs.split(separator: "\n") { await git.run(["update-ref", "-d", String(ref)]) }
    }
    if let bundle {
      if await git.run(["bundle", "verify", "-q", bundle.path]).status != 0 {
        await git.run(["fetch", "--all", "--quiet", "--no-tags"], timeout: .seconds(300))
        guard await git.run(["bundle", "verify", "-q", bundle.path]).status == 0 else { throw lacking }
      }
      try await git.must("fetch", "--quiet", "--no-tags", "--no-write-fetch-head", bundle.path, "+refs/woven/move/*:\(arriving)/*")
    }
    for commit in [code.tip, code.snapshot] + (code.staged.map { [$0] } ?? []) where !(await git.has(commit)) {
      await git.run(["fetch", "--all", "--quiet", "--no-tags"], timeout: .seconds(300))
      guard await git.has(commit) else { throw lacking }
    }

    // The folder itself, when it is already just where the chat was.
    let clean = await git.line("status", "--porcelain", "--untracked-files=all") == nil
    if code.snapshot == code.tip, code.staged == nil, clean, await git.line("rev-parse", "HEAD") == code.tip,
       await git.line("symbolic-ref", "--quiet", "--short", "HEAD") == code.branch {
      return Landed(directory: join(top, code.path), worktree: false)
    }

    // Otherwise a new worktree, on the chat's branch when that can be had.
    var detach = code.branch == nil
    if let branch = code.branch {
      let checkedOut = (await git.line("worktree", "list", "--porcelain") ?? "")
        .split(separator: "\n").contains { $0 == "branch refs/heads/\(branch)" }
      if let existing = await git.line("rev-parse", "--verify", "-q", "refs/heads/\(branch)") {
        if existing != code.tip {
          guard await git.run(["merge-base", "--is-ancestor", existing, code.tip]).status == 0 else {
            throw Failure("Branch \(branch) here has commits the chat's does not. Bring the two together, then move again.")
          }
          if checkedOut {
            detach = true
          } else {
            try await git.must("update-ref", "refs/heads/\(branch)", code.tip, existing)
            undo.append { await git.run(["update-ref", "refs/heads/\(branch)", existing, code.tip]) }
          }
        } else if checkedOut {
          detach = true
        }
      } else {
        try await git.must("branch", "--no-track", branch, code.tip)
        undo.append { await git.run(["branch", "-D", branch]) }
      }
    }
    let base = worktrees.appendingPathComponent(URL(fileURLWithPath: top).lastPathComponent, isDirectory: true)
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    let name = code.branch.map { $0.replacingOccurrences(of: "/", with: "-") } ?? String(code.tip.prefix(12))
    var path = base.appendingPathComponent(name).path
    if FileManager.default.fileExists(atPath: path) { path += "-" + String(UUID().uuidString.lowercased().prefix(8)) }
    let target = detach ? ["--detach", path, code.tip] : [path, code.branch ?? code.tip]
    try await git.must(["worktree", "add", "--quiet", "--no-checkout"] + target)
    undo.append { [path] in await git.run(["worktree", "remove", "--force", path]) }
    guard let worktree = Git(path) else { throw Failure("git is not on this machine.") }
    try await worktree.must("checkout", "-q", code.snapshot, "--", ".")
    try await worktree.must("reset", "-q", code.staged ?? code.tip, "--", ".")
    return Landed(directory: join(path, code.path), worktree: true, detached: detach && code.branch != nil)
  }

  /// Clones the work's repository into a new directory in `parent`, named
  /// after it, and sets the work up there: from its remote, or, with none,
  /// from its bundle alone, which then holds its whole history. The clone
  /// is the person's, on the chat's branch, with its changes uncommitted.
  /// Nothing is left behind when it fails.
  static func clone(_ code: CarriedCode, into parent: String, bundle: URL?) async throws -> Landed {
    try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
    var path = URL(fileURLWithPath: parent).appendingPathComponent(code.name).path
    for attempt in 2...1000 where FileManager.default.fileExists(atPath: path) {
      path = URL(fileURLWithPath: parent).appendingPathComponent("\(code.name) \(attempt)").path
    }
    guard let outside = Git(parent) else { throw Failure("git is not on this machine.") }
    do {
      if let remote = code.remote {
        let cloned = await outside.run(["clone", "--quiet", remote, path], timeout: .seconds(1800))
        guard cloned.status == 0 else {
          let said = cloned.errors.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: remote, with: redacted(remote))
          throw Failure("The repository could not be cloned from \(redacted(remote))" + (said.isEmpty ? "." : ": \(said)"))
        }
      } else {
        try await outside.must("init", "--quiet", path)
      }
      guard let git = Git(path) else { throw Failure("git is not on this machine.") }
      let arriving = "refs/woven/arriving/\(UUID().uuidString.lowercased())"
      if let bundle {
        try await git.must("fetch", "--quiet", "--no-tags", "--no-write-fetch-head", bundle.path, "+refs/woven/move/*:\(arriving)/*")
      }
      for commit in [code.tip, code.snapshot] + (code.staged.map { [$0] } ?? []) where !(await git.has(commit)) {
        throw Failure("The clone lacks commits the work builds on. Push them, then move again.")
      }
      if let branch = code.branch {
        try await git.must("checkout", "-q", "-B", branch, code.tip)
        if await git.has("refs/remotes/origin/\(branch)") { await git.run(["branch", "-q", "--set-upstream-to", "origin/\(branch)"]) }
      } else {
        try await git.must("checkout", "-q", "--detach", code.tip)
      }
      // Without overlay, so files deleted where the chat was are deleted here too.
      try await git.must("checkout", "-q", "--no-overlay", code.snapshot, "--", ".")
      try await git.must("reset", "-q", code.staged ?? code.tip, "--", ".")
      let refs = await git.line("for-each-ref", "--format=%(refname)", arriving) ?? ""
      for ref in refs.split(separator: "\n") { await git.run(["update-ref", "-d", String(ref)]) }
      return Landed(directory: join(path, code.path), worktree: false)
    } catch {
      try? FileManager.default.removeItem(atPath: path)
      throw error
    }
  }

  // MARK: New worktrees

  /// Whether `folder` is in a git repository with a commit, and in what a new
  /// worktree would start from (`worktree(of:)`) as `origin` was last fetched:
  /// where a new chat may work in a new worktree.
  static func offersWorktree(_ folder: String) async -> Bool {
    guard let git = Git(folder), await git.line("rev-parse", "--verify", "-q", "HEAD^{commit}") != nil else { return false }
    return await holds(git, await originDefault(git, fetching: false)?.commit ?? "HEAD")
  }

  /// Whether `commit` has the directory of `git` in its repository.
  private static func holds(_ git: Git, _ commit: String) async -> Bool {
    var prefix = await git.line("rev-parse", "--show-prefix") ?? ""
    while prefix.hasSuffix("/") { prefix.removeLast() }
    guard !prefix.isEmpty else { return true }
    return await git.run(["cat-file", "-e", "\(commit):\(prefix)"]).status == 0
  }

  /// A new worktree of the git repository `folder` is in, under `worktrees`,
  /// on a new branch `woven/…` that starts from `origin`'s default branch as
  /// fetched now: as it was last fetched when the fetch fails, and from the
  /// folder's own commit when there is no such branch. The chat works in the
  /// same place in it as the folder is in its repository, which that commit
  /// must hold. No git hook runs; Git LFS files are fetched as a checkout does.
  static func worktree(of folder: String, worktrees: URL) async throws -> NewWorktree {
    guard let git = Git(folder) else { throw Failure("git is not on this machine.") }
    guard let top = await git.line("rev-parse", "--show-toplevel"),
          let head = await git.line("rev-parse", "--verify", "-q", "HEAD^{commit}") else {
      throw Failure("\(folder) is not in a git repository with a commit.")
    }
    let origin = await originDefault(git)
    let start = origin?.commit ?? head
    guard await holds(git, start) else {
      throw Failure("\(folder) is not on \(origin.map { "origin/" + $0.branch } ?? "the commit checked out"), "
                    + "where a new worktree starts.")
    }
    var name = ""
    repeat {
      name = "woven/" + UUID().uuidString.lowercased().prefix(8)
    } while await git.line("rev-parse", "--verify", "-q", "refs/heads/\(name)") != nil
    let branch = name
    let base = worktrees.appendingPathComponent(URL(fileURLWithPath: top).lastPathComponent, isDirectory: true)
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    let path = base.appendingPathComponent(branch.replacingOccurrences(of: "/", with: "-")).path
    let added = await git.run(["worktree", "add", "--quiet", "--no-track", "-b", branch, path, start],
                              ["GIT_LFS_SKIP_SMUDGE": "0"], timeout: .seconds(1800))
    guard added.status == 0 else {
      await git.run(["worktree", "remove", "--force", path])
      await git.run(["branch", "-D", branch])
      let said = added.errors.trimmingCharacters(in: .whitespacesAndNewlines)
      throw Failure("git worktree failed" + (said.isEmpty ? "." : ": \(said)"))
    }
    return NewWorktree(directory: join(path, relative(folder, to: top))) {
      await git.run(["worktree", "remove", "--force", path])
      await git.run(["branch", "-D", branch])
    }
  }

  /// `origin`'s default branch and its commit, fetched first; nil without
  /// one. Its name comes from `origin/HEAD`, else from asking `origin`, else
  /// from `main` or `master` as last fetched. A remote that does not answer
  /// soon leaves what was last fetched. Not `fetching`, it is only what was
  /// last fetched, and `origin` is not asked.
  private static func originDefault(_ git: Git, fetching: Bool = true) async -> (branch: String, commit: String)? {
    guard (await git.line("remote") ?? "").split(separator: "\n").contains("origin") else { return nil }
    var name = await git.line("symbolic-ref", "--quiet", "--short", "refs/remotes/origin/HEAD")
      .map { String($0.dropFirst("origin/".count)) }
    if name == nil, fetching {
      // `ref: refs/heads/main	HEAD`
      let said = await git.run(["ls-remote", "--symref", "origin", "HEAD"], timeout: .seconds(20))
      name = said.status == 0 ? said.output.split(separator: "\n").first { $0.hasPrefix("ref: refs/heads/") }
        .map { String($0.dropFirst("ref: refs/heads/".count).prefix { $0 != "\t" }) } : nil
    }
    if name == nil {
      for known in ["main", "master"] {
        if await git.has("refs/remotes/origin/\(known)") {
          name = known
          break
        }
      }
    }
    guard let name, !name.isEmpty else { return nil }
    if fetching {
      await git.run(["fetch", "--quiet", "--no-tags", "origin", "+refs/heads/\(name):refs/remotes/origin/\(name)"],
                    timeout: .seconds(30))
    }
    return await git.line("rev-parse", "--verify", "-q", "refs/remotes/origin/\(name)^{commit}").map { (name, $0) }
  }

  // MARK: Identity

  /// The address of the remote that names the repository (`identity`).
  private static func remoteURL(_ git: Git) async -> String? {
    let remotes = (await git.line("remote") ?? "").split(separator: "\n").map(String.init)
    guard let remote = remotes.contains("origin") ? "origin" : remotes.first else { return nil }
    return await git.line("remote", "get-url", remote)
  }

  /// The repository, as its remote's address names it (`origin`, else its
  /// first), without scheme, user or `.git`; else by its first commit.
  static func identity(_ git: Git) async -> String? {
    if let url = await remoteURL(git) { return normalized(url) }
    return await git.line("rev-list", "--max-parents=0", "HEAD")?.split(separator: "\n").last.map(String.init)
  }

  /// The last part of a remote's address, as written, without `.git`: `MyRepo`.
  static func repositoryName(_ url: String) -> String? {
    var value = url.trimmingCharacters(in: .whitespaces)
    while value.hasSuffix("/") { value.removeLast() }
    if value.hasSuffix(".git") { value.removeLast(4) }
    let name = value.split(whereSeparator: { $0 == "/" || $0 == ":" }).last.map(String.init)
    return name?.isEmpty == false ? name : nil
  }

  /// An address with any user and password in it left out, for saying.
  static func redacted(_ url: String) -> String {
    guard let scheme = url.range(of: "://"), let at = url[scheme.upperBound...].firstIndex(of: "@"),
          !url[scheme.upperBound..<at].contains("/") else { return url }
    return String(url[..<scheme.upperBound]) + String(url[url.index(after: at)...])
  }

  /// `git@github.com:Owner/Repo.git` and `https://github.com/owner/repo` alike as `github.com/owner/repo`.
  static func normalized(_ url: String) -> String {
    var value = url.trimmingCharacters(in: .whitespaces).lowercased()
    if let scheme = value.range(of: "://") { value = String(value[scheme.upperBound...]) }
    if let at = value.firstIndex(of: "@"), value[..<at].allSatisfy({ $0 != "/" }) { value = String(value[value.index(after: at)...]) }
    if let colon = value.firstIndex(of: ":"), value[..<colon].allSatisfy({ $0 != "/" }) {
      let rest = value[value.index(after: colon)...]
      // A port, as in `host:22/owner/repo`, goes; the scp form's colon becomes a slash.
      let port = rest.prefix { $0.isNumber }
      let path = !port.isEmpty && rest.dropFirst(port.count).first == "/" ? rest.dropFirst(port.count + 1) : rest
      value = String(value[..<colon]) + "/" + String(path.drop { $0 == "/" })
    }
    while value.hasSuffix("/") { value.removeLast() }
    if value.hasSuffix(".git") { value.removeLast(4) }
    return value
  }

  private static func relative(_ directory: String, to top: String) -> String {
    let directory = URL(fileURLWithPath: directory).resolvingSymlinksInPath().standardizedFileURL.path
    let top = URL(fileURLWithPath: top).resolvingSymlinksInPath().standardizedFileURL.path
    guard directory.hasPrefix(top + "/") else { return "" }
    return String(directory.dropFirst(top.count + 1))
  }

  private static func join(_ top: String, _ path: String) -> String {
    path.isEmpty ? top : URL(fileURLWithPath: top).appendingPathComponent(path).path
  }
}

/// `CodeMove`, with this machine's git.
struct GitCodeMover: CodeMoving {
  func worktree(of folder: String, worktrees: URL) async throws -> CodeMove.NewWorktree {
    try await CodeMove.worktree(of: folder, worktrees: worktrees)
  }

  func repository(of directory: String) async -> String? { await CodeMove.repository(of: directory) }

  func gitDirectory(of directory: String) async -> String? {
    await Git(directory)?.line("rev-parse", "--path-format=absolute", "--git-common-dir")
  }

  func checkout(of directory: String) async -> String? { await Git(directory)?.line("rev-parse", "--show-toplevel") }

  func settled(_ directory: String) async throws { try await CodeMove.settled(directory) }

  func pack(_ directory: String, library: Library) async throws -> CarriedCode? {
    try await CodeMove.pack(directory, library: library)
  }

  func copy(of repository: String, in folder: String) async -> String? { await CodeMove.copy(of: repository, in: folder) }

  func land(_ code: CarriedCode, in folder: String, bundle: URL?, worktrees: URL) async throws -> CodeMove.Landed {
    try await CodeMove.land(code, in: folder, bundle: bundle, worktrees: worktrees)
  }

  func clone(_ code: CarriedCode, into parent: String, bundle: URL?) async throws -> CodeMove.Landed {
    try await CodeMove.clone(code, into: parent, bundle: bundle)
  }
}

/// git in one directory, with no hooks, prompts or optional locks.
struct Git: Sendable {
  let executable: String
  let directory: String

  init?(_ directory: String) {
    guard FileManager.default.fileExists(atPath: directory),
          let executable = ChildProcess.find("git", path: ChildProcess.environment()["PATH"]) else { return nil }
    self.executable = executable
    self.directory = directory
  }

  @discardableResult
  func run(_ arguments: [String], _ environment: [String: String] = [:],
           timeout: Duration = .seconds(120)) async -> (status: Int32, output: String, errors: String) {
    await ChildProcess.run(executable, ["-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false"] + arguments,
                           directory: directory,
                           environment: ["GIT_TERMINAL_PROMPT": "0", "GIT_LFS_SKIP_SMUDGE": "1", "GIT_OPTIONAL_LOCKS": "0"]
                             .merging(environment) { _, given in given },
                           mergeErrors: false, timeout: timeout)
  }

  /// Its output, trimmed; nil when it failed or said nothing.
  func line(_ arguments: [String], _ environment: [String: String] = [:]) async -> String? {
    let result = await run(arguments, environment)
    let output = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
    return result.status == 0 && !output.isEmpty ? output : nil
  }

  func line(_ arguments: String...) async -> String? { await line(arguments) }

  /// Its output, trimmed, or a failure saying what git said.
  @discardableResult
  func must(_ arguments: [String], _ environment: [String: String] = [:]) async throws -> String {
    let result = await run(arguments, environment)
    guard result.status == 0 else {
      let said = result.errors.trimmingCharacters(in: .whitespacesAndNewlines)
      throw CodeMove.Failure("git \(arguments.first ?? "") failed" + (said.isEmpty ? "." : ": \(said)"))
    }
    return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  @discardableResult
  func must(_ arguments: String...) async throws -> String { try await must(arguments) }

  func has(_ commit: String) async -> Bool { await run(["cat-file", "-e", "\(commit)^{commit}"]).status == 0 }

  /// A commit of `tree` on `parent`, by Woven Matter.
  func commit(_ tree: String, on parent: String, _ message: String) async throws -> String {
    try await must(["commit-tree", "--no-gpg-sign", tree, "-p", parent, "-m", message], [
      "GIT_AUTHOR_NAME": "Woven Matter", "GIT_AUTHOR_EMAIL": "woven-matter@localhost",
      "GIT_COMMITTER_NAME": "Woven Matter", "GIT_COMMITTER_EMAIL": "woven-matter@localhost",
    ])
  }
}
