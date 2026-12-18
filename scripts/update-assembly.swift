// Builds and checks assembled updates (app/App/Platform/UpdateAssembly.swift,
// compiled together with this file by scripts/update-assembly.sh).
//
//   build    --app APP --version V --build B --pack-url URL --full BYTES --appcast APPCAST
//            --key KEYFILE --sign-update TOOL --public-key KEY --out DIR
//            [--previous-index FILE --previous-pack FILE] [--previous-app APP]
//      Writes DIR/assembly.json (signed), the pack named by URL, and the canonical
//      archive (for verification only; it is never uploaded). With the previous
//      index's own pack, files it already holds are copied from it, not compressed again.
//   assemble --index FILE --public-key KEY --out DIR [--installed APP] [--pack URL=FILE ...]
//      Rebuilds the archive as a client would and prints what it transferred.
import CryptoKit
import Foundation

typealias UA = UpdateAssembly

struct Arguments {
    var values: [String: [String]] = [:]
    init(_ arguments: ArraySlice<String>) {
        var key: String?
        for argument in arguments {
            if argument.hasPrefix("--") { key = String(argument.dropFirst(2)); values[key!, default: []] += [] }
            else if let name = key { values[name, default: []].append(argument); key = nil }
        }
    }
    func optional(_ name: String) -> String? { values[name]?.last }
    func required(_ name: String) -> String {
        guard let value = optional(name) else { fail("Missing --\(name)") }
        return value
    }
    func all(_ name: String) -> [String] { values[name] ?? [] }
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(65)
}

func log(_ message: String) { FileHandle.standardError.write(Data((message + "\n").utf8)) }

/// Seconds since `start`, to the tenth, for the stage timings in the log.
func since(_ start: Date) -> String { String(format: "%.1fs", Date().timeIntervalSince(start)) }

/// Local packs by URL (a release not yet uploaded), the web for the rest.
final class Mapped: UA.Source, @unchecked Sendable {
    let local: [String: URL]
    let web = UA.Web()
    init(_ local: [String: URL]) { self.local = local }
    func fetch(_ url: String, _ range: Range<Int>) async throws -> Data {
        guard let file = local[url] else { return try await web.fetch(url, range) }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(range.lowerBound))
        guard let data = try handle.read(upToCount: range.count), data.count == range.count else {
            throw UA.Failure("\(file.lastPathComponent) is shorter than its index says.")
        }
        return data
    }
}

func run(_ tool: String, _ arguments: [String]) throws -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: tool)
    process.arguments = arguments
    let pipe = Pipe()
    process.standardOutput = pipe
    try process.run()
    let output = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { throw UA.Failure("\(tool) failed with status \(process.terminationStatus)") }
    return String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
}

/// Shares a memory budget between parallel patch jobs.
final class Budget: @unchecked Sendable {
    private let condition = NSCondition()
    let total: Int
    private var available: Int
    init(_ bytes: Int) { total = bytes; available = bytes }
    func take(_ bytes: Int) {
        condition.lock()
        while available < bytes { condition.wait() }
        available -= bytes
        condition.unlock()
    }
    func give(_ bytes: Int) {
        condition.lock()
        available += bytes
        condition.broadcast()
        condition.unlock()
    }
}

/// The feed offering the canonical archive: the main feed's item, with the
/// archive (named relative to the feed, which the updater serves beside it) as
/// its only enclosure.
func assemblyFeed(appcast: URL, archive: UA.Index.Archive, signature: String) throws -> Data {
    let document = try XMLDocument(contentsOf: appcast, options: [])
    guard let item = try document.nodes(forXPath: "/rss/channel/item").first as? XMLElement else {
        throw UA.Failure("The feed has no item.")
    }
    for child in item.children ?? [] {
        if let element = child as? XMLElement, element.name == "enclosure" {
            element.detach()
        }
    }
    let enclosure = XMLElement(name: "enclosure")
    for (name, value) in [("url", archive.name), ("length", String(archive.length)),
                          ("type", "application/octet-stream"), ("sparkle:edSignature", signature)] {
        enclosure.addAttribute(XMLNode.attribute(withName: name, stringValue: value) as! XMLNode)
    }
    item.addChild(enclosure)
    // Only the item is kept: a signed feed's earlier signature comment is not.
    for child in document.children ?? [] where child.kind == .comment { child.detach() }
    return document.xmlData(options: [.nodeCompactEmptyElement])
}

func build(_ arguments: Arguments) async throws {
    let app = URL(fileURLWithPath: arguments.required("app"))
    let out = URL(fileURLWithPath: arguments.required("out"))
    let packURL = arguments.required("pack-url")
    let publicKey = arguments.required("public-key")
    let key = arguments.required("key"), signer = arguments.required("sign-update")
    guard let build = Int(arguments.required("build")), let full = Int(arguments.required("full")) else { fail("Invalid number") }
    let version = arguments.required("version")
    let started = Date()
    try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

    let members = try UA.members(of: app)
    let hashes = try UA.hashes(of: app, members)
    log("Indexed and hashed \(members.count) members of \(app.lastPathComponent) in \(since(started)).")

    // The previous release: its manifest's patch chains, its pack's compressed
    // files, and its app for new patches.
    var previous: [String: UA.Manifest.Entry] = [:]
    var reusable: [String: UA.Piece] = [:]  // sha -> its compressed copy in the previous pack
    var previousPack: FileHandle?
    defer { try? previousPack?.close() }
    if let indexFile = arguments.optional("previous-index") {
        let index = try UA.signedIndex(Data(contentsOf: URL(fileURLWithPath: indexFile)), publicKey: publicKey)
        let packFile = arguments.optional("previous-pack").map { URL(fileURLWithPath: $0) }
        let (manifest, _, _) = try await UA.manifest(index, source: Mapped(packFile.map { [index.pack: $0] } ?? [:]))
        if let packFile {
            previousPack = try FileHandle(forReadingFrom: packFile)
            for entry in manifest.entries where entry.blob != nil && entry.blob?.url == nil {
                if let sha = entry.sha256 { reusable[sha] = entry.blob }
            }
        }
        for var entry in manifest.entries {
            // Pieces of that release's own pack name it from here on.
            if entry.blob != nil, entry.blob?.url == nil { entry.blob?.url = index.pack }
            entry.patches = entry.patches?.map { patch in
                var patch = patch
                patch.piece.url = patch.piece.url ?? index.pack
                return patch
            }
            previous[entry.path] = entry
        }
        log("Read the manifest of \(index.version) (build \(index.build)).")
    }
    let previousApp = arguments.optional("previous-app").map { URL(fileURLWithPath: $0) }
    var previousHashes: [String: String] = [:]
    let previousStarted = Date()
    if let previousApp {
        let changed = Set(members.filter { $0.kind == .file && $0.size >= 256 << 10 }.map(\.path))
        let candidates = try UA.members(of: previousApp).filter { $0.kind == .file && changed.contains($0.path) }
        previousHashes = try UA.hashes(of: previousApp, candidates)
        log("Hashed \(candidates.count) larger files of the previous app in \(since(previousStarted)).")
    }

    // Every distinct file, compressed on its own.
    let files = members.filter { $0.kind == .file && $0.size > 0 }
    // In path order, so files that change together sit together and few ranges fetch them.
    var unique: [String: String] = [:]  // sha -> first path
    var shas: [String] = []
    for member in files where unique[hashes[member.path]!] == nil {
        unique[hashes[member.path]!] = member.path
        shas.append(hashes[member.path]!)
    }
    var compressed = [Data](repeating: Data(), count: shas.count)
    let lock = NSLock()
    var failure: Error?
    // A file the previous pack holds is copied from it, checked against its signed
    // piece hash; verification rebuilds every file from this pack alone.
    let sizes = Dictionary(files.map { (hashes[$0.path]!, $0.size) }, uniquingKeysWith: { first, _ in first })
    var copied = 0
    if let previousPack {
        for (index, sha) in shas.enumerated() {
            guard let piece = reusable[sha] else { continue }
            try previousPack.seek(toOffset: UInt64(piece.offset))
            guard let data = try previousPack.read(upToCount: piece.length), data.count == piece.length,
                  UA.sha256(data) == piece.sha256 else {
                throw UA.Failure("The previous pack's copy of \(unique[sha]!) does not match its signed index.")
            }
            compressed[index] = data
            copied += 1
        }
    }
    // The rest, largest first, so one big file does not hold up the end.
    let pending = shas.indices.filter { compressed[$0].isEmpty }.sorted { sizes[shas[$0]]! > sizes[shas[$1]]! }
    let compressStarted = Date()
    DispatchQueue.concurrentPerform(iterations: pending.count) { item in
        let index = pending[item]
        do {
            let data = try UA.compress(Data(contentsOf: app.appendingPathComponent(unique[shas[index]]!)))
            lock.withLock { compressed[index] = data }
        } catch { lock.withLock { failure = error } }
    }
    if let failure { throw failure }
    log("Copied \(copied) unchanged files from the previous pack and compressed \(pending.count) "
        + "(\(pending.reduce(0) { $0 + sizes[shas[$1]]! }) bytes) in \(since(compressStarted)).")

    // Patches from the previous release's copy of each larger changed file.
    struct Job { var path: String; var from: String; var size: Int }
    let jobs = files.compactMap { member -> Job? in
        guard member.size >= 256 << 10, let from = previousHashes[member.path], from != hashes[member.path] else { return nil }
        return Job(path: member.path, from: from, size: member.size)
    }.sorted { $0.size > $1.size }
    var patches: [String: Data] = [:]
    let budget = Budget(Int(Double(ProcessInfo.processInfo.physicalMemory) * 0.45))
    let patchStarted = Date()
    // Every changed larger file gets its patch: one left out would make every
    // installed app download that file whole, so any that cannot be made fails.
    DispatchQueue.concurrentPerform(iterations: jobs.count) { index in
        let job = jobs[index]
        // A patch needs about twelve times the file in memory; one larger than the budget runs alone.
        let cost = min(job.size * 12, budget.total)
        guard let previousApp else { return }
        budget.take(cost)
        defer { budget.give(cost) }
        guard let old = try? Data(contentsOf: previousApp.appendingPathComponent(job.path)),
              let new = try? Data(contentsOf: app.appendingPathComponent(job.path)) else {
            lock.withLock { failure = UA.Failure("Could not read both copies of \(job.path) to patch it.") }
            return
        }
        let started = Date()
        log("Patching \(job.path) (\(old.count) → \(new.count) bytes).")
        let patch = UA.Patch.make(old: old, new: new)
        log("Made \(job.path) patch (\(patch.count) bytes) in \(since(started)).")
        guard let applied = try? UA.Patch.apply(old: old, patch: patch), applied == new else {
            lock.withLock { failure = UA.Failure("The patch for \(job.path) does not rebuild it.") }
            return
        }
        let compressing = Date()
        log("Verified \(job.path) patch. Compressing it now.")
        do {
            let packed = try UA.compress(patch)
            lock.withLock { patches[job.path] = packed }
            log("Compressed \(job.path) patch to \(packed.count) bytes in \(since(compressing)).")
        } catch {
            lock.withLock { failure = UA.Failure("Could not compress the patch for \(job.path). \(error)") }
        }
    }
    if let failure { throw failure }
    log("Made \(patches.count) of \(jobs.count) patches in \(Int(Date().timeIntervalSince(patchStarted)))s.")

    // The pack: blobs in path order, then patches in path order, then the manifest and feed.
    let packFile = out.appendingPathComponent(URL(string: packURL)!.lastPathComponent)
    FileManager.default.createFile(atPath: packFile.path, contents: nil)
    let pack = try FileHandle(forWritingTo: packFile)
    var offset = 0
    func append(_ data: Data) throws -> UA.Piece {
        try pack.write(contentsOf: data)
        defer { offset += data.count }
        return UA.Piece(url: nil, offset: offset, length: data.count, sha256: UA.sha256(data))
    }
    var blobs: [String: UA.Piece] = [:]
    let writeStarted = Date()
    for (index, sha) in shas.enumerated() { blobs[sha] = try append(compressed[index]) }
    compressed = []
    var newPatches: [String: UA.Piece] = [:]
    for path in patches.keys.sorted() {
        guard patches[path]!.count < blobs[hashes[path]!]!.length else { continue }
        newPatches[path] = try append(patches[path]!)
    }

    var entries: [UA.Manifest.Entry] = []
    for member in members {
        var entry = UA.Manifest.Entry(path: member.path, kind: member.kind, mode: member.mode)
        switch member.kind {
        case .link: entry.link = member.link
        case .directory: break
        case .file:
            let sha = hashes[member.path]!
            entry.size = member.size
            entry.sha256 = sha
            guard member.size > 0, let blob = blobs[sha] else { break }
            entry.blob = blob
            var chain: [UA.Manifest.Patch] = []
            let before = previous[member.path]
            if let before, before.sha256 == sha {
                chain = before.patches ?? []
            } else if let piece = newPatches[member.path], let from = previousHashes[member.path] {
                chain = (before?.sha256 == from ? before?.patches ?? [] : []) + [UA.Manifest.Patch(from: from, piece: piece)]
            }
            // A chain costing more than the whole file is never taken.
            while !chain.isEmpty, chain.reduce(0, { $0 + $1.piece.length }) >= blob.length { chain.removeFirst() }
            entry.patches = chain.isEmpty ? nil : chain
        }
        entries.append(entry)
    }

    // The canonical archive, signed by the update key.
    let mtime = Int(Date().timeIntervalSince1970)
    let root = app.lastPathComponent
    let archiveName = "WovenMatter_\(version)_\(build)_arm64.tar"
    let archiveFile = out.appendingPathComponent(archiveName)
    FileManager.default.createFile(atPath: archiveFile.path, contents: nil)
    let archive = try FileHandle(forWritingTo: archiveFile)
    var archiveHash = SHA256()
    var archiveLength = 0
    func write(_ data: Data) throws {
        try archive.write(contentsOf: data)
        archiveHash.update(data: data)
        archiveLength += data.count
    }
    for entry in entries {
        try write(UA.Archive.header(path: entry.path.isEmpty ? root : root + "/" + entry.path, kind: entry.kind,
                                    mode: entry.mode, size: entry.size ?? 0, link: entry.link, mtime: mtime))
        guard entry.kind == .file, let size = entry.size, size > 0 else { continue }
        try write(Data(contentsOf: app.appendingPathComponent(entry.path)))
        try write(Data(count: UA.Archive.padding(size)))
    }
    try write(UA.Archive.end)
    try archive.close()
    log("Wrote the pack's files and patches and the \(archiveLength)-byte archive in \(since(writeStarted)).")
    let archiveInfo = UA.Index.Archive(name: archiveName, root: root, length: archiveLength,
                                       sha256: UA.hex(archiveHash.finalize()), mtime: mtime)
    let archiveSignature = try run(signer, ["-p", "--ed-key-file", key, archiveFile.path])

    let feedFile = out.appendingPathComponent(UA.feedName)
    try assemblyFeed(appcast: URL(fileURLWithPath: arguments.required("appcast")), archive: archiveInfo,
                     signature: archiveSignature).write(to: feedFile)
    _ = try run(signer, ["--ed-key-file", key, feedFile.path])
    _ = try run(signer, ["--verify", "--ed-key-file", key, feedFile.path])

    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    // Every file is in this pack: a full download never depends on an earlier release's pack.
    guard entries.allSatisfy({ $0.blob?.url == nil }) else { throw UA.Failure("A file points outside this pack.") }
    let manifestPiece = try append(UA.compress(encoder.encode(UA.Manifest(entries: entries))))
    let feedPiece = try append(Data(contentsOf: feedFile))
    try pack.close()

    let index = UA.Index(version: version, build: build, pack: packURL, full: full,
                         manifest: manifestPiece, feed: feedPiece, archive: archiveInfo)
    let indexJSON = out.appendingPathComponent("assembly-unsigned.json")
    try encoder.encode(index).write(to: indexJSON)
    let indexSignature = try run(signer, ["-p", "--ed-key-file", key, indexJSON.path])
    try (Data((indexSignature + "\n").utf8) + Data(contentsOf: indexJSON)).write(to: out.appendingPathComponent(UA.indexName))
    try FileManager.default.removeItem(at: indexJSON)
    _ = try UA.signedIndex(Data(contentsOf: out.appendingPathComponent(UA.indexName)), publicKey: publicKey)
    let chained = entries.filter { $0.patches != nil }.count
    log("Built \(packFile.lastPathComponent) (\(offset) bytes, \(newPatches.count) new patches, \(chained) files with patch chains) "
        + "and a \(archiveLength)-byte archive in \(Int(Date().timeIntervalSince(started)))s.")
}

func assemble(_ arguments: Arguments) async throws {
    let index = try UA.signedIndex(Data(contentsOf: URL(fileURLWithPath: arguments.required("index"))),
                                   publicKey: arguments.required("public-key"))
    var local: [String: URL] = [:]
    for mapping in arguments.all("pack") {
        let parts = mapping.split(separator: "=", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { fail("Invalid --pack \(mapping)") }
        local[parts[0]] = URL(fileURLWithPath: parts[1])
    }
    let installed = arguments.optional("installed").map { URL(fileURLWithPath: $0) }
    let started = Date()
    guard let result = try await UA.assemble(index, installed: installed, source: Mapped(local),
                                             into: URL(fileURLWithPath: arguments.required("out"))) else { fail("Not assembled") }
    let report: [String: Any] = ["version": index.version, "build": index.build, "downloaded": result.downloaded,
                                 "requests": result.requests, "reused": result.reused, "full": index.full,
                                 "archive": result.archive.path, "feed": result.feed.path,
                                 "seconds": Date().timeIntervalSince(started)]
    print(String(decoding: try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]), as: UTF8.self))
}

@main
struct UpdateAssemblyTool {
    static func main() async {
        let arguments = CommandLine.arguments
        guard arguments.count >= 2 else { fail("usage: update-assembly build|assemble ...") }
        do {
            switch arguments[1] {
            case "build": try await build(Arguments(arguments.dropFirst(2)))
            case "assemble": try await assemble(Arguments(arguments.dropFirst(2)))
            default: fail("usage: update-assembly build|assemble ...")
            }
        } catch {
            fail("\(error)")
        }
    }
}
