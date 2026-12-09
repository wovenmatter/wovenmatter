import Compression
import CryptoKit
import Foundation
import Network
import Synchronization

/// Assembled updates: an installed copy of any earlier release downloads only
/// the pieces of the new release it lacks.
///
/// Each release publishes, beside its disk image, a signed index
/// (`assembly.json`) and one pack. The pack holds every file of the app,
/// compressed on its own; patches from earlier copies of the larger files that
/// changed; the manifest of the app; and a feed offering the whole app as one
/// canonical archive, whose bytes the release signed. The updater hashes the
/// installed app, keeps every file it already has, fetches the rest by byte
/// range (a file whole, or the chain of patches from the copy it has, whichever
/// is smaller), and writes that exact archive. Sparkle then verifies the
/// signature and installs it like any download, served to it over loopback
/// (`Offer`), as Sparkle downloads only web links. The release tool
/// (`scripts/update-assembly.swift`) builds packs with this same code, so both
/// sides write the archive identically.
enum UpdateAssembly {
    static let indexName = "assembly.json"
    static let feedName = "assembly.xml"

    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    /// Bytes inside a pack: this release's (`url` nil) or an earlier release's.
    struct Piece: Codable, Hashable, Sendable {
        var url: String?
        var offset: Int
        var length: Int
        var sha256: String
    }

    struct Index: Codable, Sendable {
        var version: String
        var build: Int
        /// This release's pack.
        var pack: String
        /// The disk image's length: what a plain update downloads.
        var full: Int
        var manifest: Piece
        var feed: Piece
        var archive: Archive

        struct Archive: Codable, Sendable {
            /// The archive's file name, which the feed's enclosure names.
            var name: String
            /// The app's folder name inside the archive.
            var root: String
            var length: Int
            var sha256: String
            /// Every member's modification time.
            var mtime: Int
        }
    }

    struct Manifest: Codable, Sendable {
        /// The bundle's members in archive order, the bundle itself first (path "").
        var entries: [Entry]

        struct Entry: Codable, Sendable {
            var path: String
            var kind: Kind
            var mode: Int
            var size: Int?
            var sha256: String?
            var link: String?
            /// The whole file, compressed. Absent for an empty file.
            var blob: Piece?
            /// Oldest first: each patch turns the file with hash `from` into the
            /// next patch's `from`, the last into `sha256`.
            var patches: [Patch]?
        }

        enum Kind: String, Codable, Sendable { case directory = "d", file = "f", link = "l" }

        struct Patch: Codable, Sendable {
            var from: String
            var piece: Piece
        }
    }

    // MARK: Signed index

    /// The published index: the base64 Ed25519 signature of the JSON, a newline, the JSON.
    static func signedIndex(_ data: Data, publicKey: String) throws -> Index {
        guard let newline = data.firstIndex(of: 0x0A),
              let signature = Data(base64Encoded: data[..<newline]),
              let keyData = Data(base64Encoded: publicKey) else { throw Failure("The update index is malformed.") }
        let json = data[data.index(after: newline)...]
        let key = try Curve25519.Signing.PublicKey(rawRepresentation: keyData)
        guard key.isValidSignature(signature, for: json) else { throw Failure("The update index signature is invalid.") }
        return try JSONDecoder().decode(Index.self, from: json)
    }

    // MARK: Hashing and compression

    static func hex(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }

    static func sha256(_ data: Data) -> String { hex(SHA256.hash(data: data)) }

    static func sha256(file url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 4 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hex(hasher.finalize())
    }

    static func compress(_ data: Data) throws -> Data { try transform(data, operation: COMPRESSION_STREAM_ENCODE) }
    static func decompress(_ data: Data) throws -> Data { try transform(data, operation: COMPRESSION_STREAM_DECODE) }

    private static func transform(_ input: Data, operation: compression_stream_operation) throws -> Data {
        let stream = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { stream.deallocate() }
        guard compression_stream_init(stream, operation, COMPRESSION_LZMA) == COMPRESSION_STATUS_OK else {
            throw Failure("Could not start LZMA.")
        }
        defer { compression_stream_destroy(stream) }
        let size = 1 << 20
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: size)
        defer { buffer.deallocate() }
        var output = Data()
        try input.withUnsafeBytes { (source: UnsafeRawBufferPointer) in
            stream.pointee.src_ptr = source.bindMemory(to: UInt8.self).baseAddress ?? UnsafePointer(buffer)
            stream.pointee.src_size = source.count
            while true {
                stream.pointee.dst_ptr = buffer
                stream.pointee.dst_size = size
                let status = compression_stream_process(stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                output.append(buffer, count: size - stream.pointee.dst_size)
                if status == COMPRESSION_STATUS_END { return }
                guard status == COMPRESSION_STATUS_OK else { throw Failure("LZMA failed.") }
            }
        }
        return output
    }

    // MARK: The installed tree

    struct Member: Sendable {
        var path: String
        var kind: Manifest.Kind
        var mode: Int
        var size: Int
        var link: String?
    }

    /// Every member of `root` (the bundle itself first, path ""), parents before
    /// children and siblings in byte order of their names. Only directories,
    /// regular files and symbolic links are allowed.
    static func members(of root: URL) throws -> [Member] {
        var result: [Member] = []
        func visit(_ relative: String) throws {
            let url = relative.isEmpty ? root : root.appendingPathComponent(relative)
            var info = stat()
            guard lstat(url.path, &info) == 0 else { throw Failure("Cannot read \(relative).") }
            let mode = Int(info.st_mode) & 0o7777
            switch info.st_mode & S_IFMT {
            case S_IFDIR:
                result.append(Member(path: relative, kind: .directory, mode: mode, size: 0))
                for name in try names(in: url).sorted(by: { $0.utf8.lexicographicallyPrecedes($1.utf8) }) {
                    try visit(relative.isEmpty ? name : relative + "/" + name)
                }
            case S_IFREG:
                result.append(Member(path: relative, kind: .file, mode: mode, size: Int(info.st_size)))
            case S_IFLNK:
                var target = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
                let count = readlink(url.path, &target, Int(PATH_MAX))
                guard count >= 0 else { throw Failure("Cannot read the link \(relative).") }
                let link = String(decoding: target[..<count].map { UInt8(bitPattern: $0) }, as: UTF8.self)
                result.append(Member(path: relative, kind: .link, mode: mode, size: 0, link: link))
            default:
                throw Failure("\(relative) is not a file, folder or link.")
            }
        }
        try visit("")
        return result
    }

    /// A folder's entries with their names' exact bytes (Foundation would
    /// change the Unicode form of non-ASCII names, which code signatures seal).
    private static func names(in folder: URL) throws -> [String] {
        guard let directory = opendir(folder.path) else { throw Failure("Cannot list \(folder.lastPathComponent).") }
        defer { closedir(directory) }
        var names: [String] = []
        while let entry = readdir(directory) {
            let name = withUnsafeBytes(of: entry.pointee.d_name) { raw in
                String(decoding: raw.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
            }
            if name != "." && name != ".." { names.append(name) }
        }
        return names
    }

    /// The SHA-256 of each regular file, hashed in parallel.
    static func hashes(of root: URL, _ members: [Member]) throws -> [String: String] {
        let files = members.filter { $0.kind == .file }
        let state = Mutex<(hashes: [String: String], failure: (any Error)?)>(([:], nil))
        DispatchQueue.concurrentPerform(iterations: files.count) { index in
            let member = files[index]
            do {
                let digest = try sha256(file: root.appendingPathComponent(member.path))
                state.withLock { $0.hashes[member.path] = digest }
            } catch {
                state.withLock { $0.failure = error }
            }
        }
        let (hashes, failure) = state.withLock { ($0.hashes, $0.failure) }
        if let failure { throw failure }
        return hashes
    }

    // MARK: Canonical archive

    /// A deterministic ustar archive: fixed owner and time, PAX records for long
    /// or non-ASCII names, members in manifest order.
    enum Archive {
        static func header(path: String, kind: Manifest.Kind, mode: Int, size: Int, link: String?, mtime: Int) -> Data {
            var name = path
            if kind == .directory { name += "/" }
            var records = ""
            if name.utf8.count > 100 || !name.allSatisfy(\.isASCII) { records += record("path", name) }
            if let link, link.utf8.count > 100 || !link.allSatisfy(\.isASCII) { records += record("linkpath", link) }
            var data = Data()
            if !records.isEmpty {
                let body = Data(records.utf8)
                data += block(name: "PaxHeader", mode: 0o644, size: body.count, type: UInt8(ascii: "x"), link: "", mtime: mtime)
                data += body + Data(count: padding(body.count))
            }
            let type: UInt8 = switch kind {
            case .file: UInt8(ascii: "0")
            case .link: UInt8(ascii: "2")
            case .directory: UInt8(ascii: "5")
            }
            data += block(name: ascii(name), mode: mode, size: kind == .file ? size : 0, type: type,
                          link: ascii(link ?? ""), mtime: mtime)
            return data
        }

        static let end = Data(count: 1024)

        static func padding(_ size: Int) -> Int { (512 - size % 512) % 512 }

        /// A PAX record: its own decimal length, a space, key=value, a newline.
        private static func record(_ key: String, _ value: String) -> String {
            let body = " \(key)=\(value)\n"
            var length = body.utf8.count + 1
            while "\(length)".utf8.count + body.utf8.count != length { length += 1 }
            return "\(length)\(body)"
        }

        /// The leading ASCII of a name, cut to the field; the PAX record holds the rest.
        private static func ascii(_ text: String) -> String {
            String(String.UnicodeScalarView(text.unicodeScalars.prefix { $0.isASCII }.prefix(100)))
        }

        private static func block(name: String, mode: Int, size: Int, type: UInt8, link: String, mtime: Int) -> Data {
            var block = [UInt8](repeating: 0, count: 512)
            func put(_ text: String, at offset: Int, width: Int) {
                for (index, byte) in text.utf8.prefix(width).enumerated() { block[offset + index] = byte }
            }
            func octal(_ value: Int, at offset: Int, width: Int) {
                put(String(repeating: "0", count: max(0, width - 1 - String(value, radix: 8).count))
                    + String(value, radix: 8), at: offset, width: width - 1)
            }
            put(name, at: 0, width: 100)
            octal(mode, at: 100, width: 8)
            octal(0, at: 108, width: 8)
            octal(0, at: 116, width: 8)
            octal(size, at: 124, width: 12)
            octal(mtime, at: 136, width: 12)
            block[156] = type
            put(link, at: 157, width: 100)
            put("ustar", at: 257, width: 6)
            put("00", at: 263, width: 2)
            for index in 148..<156 { block[index] = 0x20 }
            let checksum = block.reduce(0) { $0 + Int($1) }
            octal(checksum, at: 148, width: 7)
            block[154] = 0
            block[155] = 0x20
            return Data(block)
        }
    }

    // MARK: Patches

    /// bsdiff, with the three streams stored plainly; the pack compresses each patch.
    enum Patch {
        /// The patch turning `old` into `new`. Needs about 8 bytes per byte of `old`.
        static func make(old: Data, new: Data) -> Data {
            old.withUnsafeBytes { (oldBuffer: UnsafeRawBufferPointer) in
                new.withUnsafeBytes { (newBuffer: UnsafeRawBufferPointer) in
                    let empty = [UInt8](repeating: 0, count: 1)
                    return empty.withUnsafeBufferPointer { fallback in
                        let oldBytes = oldBuffer.bindMemory(to: UInt8.self).baseAddress ?? fallback.baseAddress!
                        let newBytes = newBuffer.bindMemory(to: UInt8.self).baseAddress ?? fallback.baseAddress!
                        return diff(oldBytes, old.count, newBytes, new.count)
                    }
                }
            }
        }

        static func apply(old: Data, patch: Data) throws -> Data {
            func int(_ at: Int) throws -> Int {
                guard at + 8 <= patch.count else { throw Failure("The patch is truncated.") }
                var value: UInt64 = 0
                for index in 0..<8 { value |= UInt64(patch[patch.startIndex + at + index]) << (8 * index) }
                return Int(Int64(bitPattern: value))
            }
            let controlLength = try int(0), diffLength = try int(8), extraLength = try int(16), newSize = try int(24)
            guard controlLength >= 0, diffLength >= 0, extraLength >= 0, newSize >= 0,
                  controlLength % 24 == 0, 32 + controlLength + diffLength + extraLength == patch.count
            else { throw Failure("The patch is malformed.") }
            var output = Data(count: newSize)
            var control = 32, diffAt = 32 + controlLength, extraAt = diffAt + diffLength
            var newPosition = 0, oldPosition = 0
            try output.withUnsafeMutableBytes { (outputBuffer: UnsafeMutableRawBufferPointer) in
                let out = outputBuffer.bindMemory(to: UInt8.self)
                try old.withUnsafeBytes { (oldBuffer: UnsafeRawBufferPointer) in
                    let oldBytes = oldBuffer.bindMemory(to: UInt8.self)
                    try patch.withUnsafeBytes { (patchBuffer: UnsafeRawBufferPointer) in
                        let bytes = patchBuffer.bindMemory(to: UInt8.self)
                        while control < 32 + controlLength {
                            let add = try int(control), copy = try int(control + 8), seek = try int(control + 16)
                            control += 24
                            guard add >= 0, copy >= 0, newPosition + add + copy <= newSize,
                                  diffAt + add <= 32 + controlLength + diffLength,
                                  extraAt + copy <= patch.count else { throw Failure("The patch is corrupt.") }
                            for index in 0..<add {
                                let from = oldPosition + index
                                let base: UInt8 = (from >= 0 && from < oldBytes.count) ? oldBytes[from] : 0
                                out[newPosition + index] = base &+ bytes[diffAt + index]
                            }
                            diffAt += add
                            newPosition += add
                            oldPosition += add
                            for index in 0..<copy { out[newPosition + index] = bytes[extraAt + index] }
                            extraAt += copy
                            newPosition += copy
                            oldPosition += seek
                        }
                    }
                }
            }
            guard newPosition == newSize else { throw Failure("The patch is incomplete.") }
            return output
        }

        private static func diff(_ old: UnsafePointer<UInt8>, _ oldSize: Int,
                                 _ new: UnsafePointer<UInt8>, _ newSize: Int) -> Data {
            let suffixes = UnsafeMutablePointer<Int32>.allocate(capacity: oldSize + 1)
            defer { suffixes.deallocate() }
            sort(old, oldSize, suffixes)
            var control = Data(), diffs = [UInt8](), extra = Data()
            diffs.reserveCapacity(newSize)
            func put(_ value: Int) {
                var little = UInt64(bitPattern: Int64(value)).littleEndian
                withUnsafeBytes(of: &little) { control.append(contentsOf: $0) }
            }
            var scan = 0, length = 0, position = 0
            var lastScan = 0, lastPosition = 0, lastOffset = 0
            while scan < newSize {
                var oldScore = 0
                scan += length
                var scsc = scan
                while scan < newSize {
                    (length, position) = search(suffixes, old, oldSize, new + scan, newSize - scan, 0, oldSize)
                    while scsc < scan + length {
                        if scsc + lastOffset < oldSize && old[scsc + lastOffset] == new[scsc] { oldScore += 1 }
                        scsc += 1
                    }
                    if (length == oldScore && length != 0) || length > oldScore + 8 { break }
                    if scan + lastOffset < oldSize && old[scan + lastOffset] == new[scan] { oldScore -= 1 }
                    scan += 1
                }
                guard length != oldScore || scan == newSize else { continue }
                var s = 0, best = 0, forward = 0
                var index = 0
                while lastScan + index < scan && lastPosition + index < oldSize {
                    if old[lastPosition + index] == new[lastScan + index] { s += 1 }
                    index += 1
                    if s * 2 - index > best * 2 - forward { best = s; forward = index }
                }
                var backward = 0
                if scan < newSize {
                    s = 0
                    var bestBack = 0
                    index = 1
                    while scan >= lastScan + index && position >= index {
                        if old[position - index] == new[scan - index] { s += 1 }
                        if s * 2 - index > bestBack * 2 - backward { bestBack = s; backward = index }
                        index += 1
                    }
                }
                if lastScan + forward > scan - backward {
                    let overlap = (lastScan + forward) - (scan - backward)
                    s = 0
                    var bestSplit = 0, split = 0
                    for index in 0..<overlap {
                        if new[lastScan + forward - overlap + index] == old[lastPosition + forward - overlap + index] { s += 1 }
                        if new[scan - backward + index] == old[position - backward + index] { s -= 1 }
                        if s > bestSplit { bestSplit = s; split = index + 1 }
                    }
                    forward += split - overlap
                    backward -= split
                }
                for index in 0..<forward { diffs.append(new[lastScan + index] &- old[lastPosition + index]) }
                let copy = (scan - backward) - (lastScan + forward)
                extra.append(new + lastScan + forward, count: copy)
                put(forward)
                put(copy)
                put((position - backward) - (lastPosition + forward))
                lastScan = scan - backward
                lastPosition = position - backward
                lastOffset = position - scan
            }
            var header = Data()
            for value in [control.count, diffs.count, extra.count, newSize] {
                var little = UInt64(value).littleEndian
                withUnsafeBytes(of: &little) { header.append(contentsOf: $0) }
            }
            return header + control + Data(diffs) + extra
        }

        private static func matchLength(_ a: UnsafePointer<UInt8>, _ aSize: Int, _ b: UnsafePointer<UInt8>, _ bSize: Int) -> Int {
            var index = 0
            while index < aSize && index < bSize && a[index] == b[index] { index += 1 }
            return index
        }

        private static func search(_ suffixes: UnsafeMutablePointer<Int32>, _ old: UnsafePointer<UInt8>, _ oldSize: Int,
                                   _ new: UnsafePointer<UInt8>, _ newSize: Int, _ start: Int, _ end: Int) -> (Int, Int) {
            var start = start, end = end
            while end - start >= 2 {
                let middle = start + (end - start) / 2
                let at = Int(suffixes[middle])
                if memcmp(old + at, new, min(oldSize - at, newSize)) < 0 { start = middle } else { end = middle }
            }
            let first = Int(suffixes[start]), second = Int(suffixes[end])
            let x = matchLength(old + first, oldSize - first, new, newSize)
            let y = matchLength(old + second, oldSize - second, new, newSize)
            return x > y ? (x, first) : (y, second)
        }

        /// Larsson and Sadakane's suffix sort, as bsdiff uses it.
        private static func sort(_ old: UnsafePointer<UInt8>, _ oldSize: Int, _ I: UnsafeMutablePointer<Int32>) {
            let V = UnsafeMutablePointer<Int32>.allocate(capacity: oldSize + 1)
            defer { V.deallocate() }
            var buckets = [Int](repeating: 0, count: 256)
            for index in 0..<oldSize { buckets[Int(old[index])] += 1 }
            for index in 1..<256 { buckets[index] += buckets[index - 1] }
            for index in stride(from: 255, to: 0, by: -1) { buckets[index] = buckets[index - 1] }
            buckets[0] = 0
            for index in 0..<oldSize {
                buckets[Int(old[index])] += 1
                I[buckets[Int(old[index])]] = Int32(index)
            }
            I[0] = Int32(oldSize)
            for index in 0..<oldSize { V[index] = Int32(buckets[Int(old[index])]) }
            V[oldSize] = 0
            for index in 1..<256 where buckets[index] == buckets[index - 1] + 1 { I[buckets[index]] = -1 }
            I[0] = -1
            var h = 1
            while Int(I[0]) != -(oldSize + 1) {
                var length = 0, index = 0
                while index < oldSize + 1 {
                    if I[index] < 0 {
                        length -= Int(I[index])
                        index -= Int(I[index])
                    } else {
                        if length != 0 { I[index - length] = Int32(-length) }
                        length = Int(V[Int(I[index])]) + 1 - index
                        split(I, V, index, length, h)
                        index += length
                        length = 0
                    }
                }
                if length != 0 { I[index - length] = Int32(-length) }
                h += h
            }
            for index in 0..<oldSize + 1 { I[Int(V[index])] = Int32(index) }
        }

        private static func exchange(_ I: UnsafeMutablePointer<Int32>, _ a: Int, _ b: Int) {
            let value = I[a]
            I[a] = I[b]
            I[b] = value
        }

        private static func split(_ I: UnsafeMutablePointer<Int32>, _ V: UnsafeMutablePointer<Int32>,
                                  _ start: Int, _ length: Int, _ h: Int) {
            var start = start, length = length
            while true {
                if length < 16 {
                    var k = start
                    while k < start + length {
                        var j = 1
                        var x = V[Int(I[k]) + h]
                        var i = 1
                        while k + i < start + length {
                            let value = V[Int(I[k + i]) + h]
                            if value < x { x = value; j = 0 }
                            if value == x { exchange(I, k + j, k + i); j += 1 }
                            i += 1
                        }
                        for i in 0..<j { V[Int(I[k + i])] = Int32(k + j - 1) }
                        if j == 1 { I[k] = -1 }
                        k += j
                    }
                    return
                }
                let x = V[Int(I[start + length / 2]) + h]
                var jj = 0, kk = 0
                for i in start..<start + length {
                    let value = V[Int(I[i]) + h]
                    if value < x { jj += 1 }
                    if value == x { kk += 1 }
                }
                jj += start
                kk += jj
                var i = start, j = 0, k = 0
                while i < jj {
                    let value = V[Int(I[i]) + h]
                    if value < x { i += 1 } else if value == x { exchange(I, i, jj + j); j += 1 } else { exchange(I, i, kk + k); k += 1 }
                }
                while jj + j < kk {
                    if V[Int(I[jj + j]) + h] == x { j += 1 } else { exchange(I, jj + j, kk + k); k += 1 }
                }
                if jj > start { split(I, V, start, jj - start, h) }
                for i in 0..<kk - jj { V[Int(I[jj + i])] = Int32(kk - 1) }
                if jj == kk - 1 { I[jj] = -1 }
                guard start + length > kk else { return }
                length = start + length - kk
                start = kk
            }
        }
    }

    // MARK: Fetching pieces

    /// Reads byte ranges of packs. Counts what it transfers.
    protocol Source: Sendable {
        func fetch(_ url: String, _ range: Range<Int>) async throws -> Data
    }

    /// Packs over HTTPS, one range per request. A GitHub asset URL redirects to
    /// short-lived storage links: one is reused until it fails, and a failed
    /// request is tried twice more from the asset URL.
    final class Web: Source, @unchecked Sendable {
        private let session: URLSession
        private let lock = NSLock()
        private var resolved: [String: URL] = [:]

        init(session: URLSession = .shared) { self.session = session }

        func fetch(_ url: String, _ range: Range<Int>) async throws -> Data {
            guard let original = URL(string: url) else { throw Failure("Invalid pack URL \(url).") }
            var attempt = 0
            while true {
                attempt += 1
                let target = lock.withLock { resolved[url] } ?? original
                var request = URLRequest(url: target, timeoutInterval: 60)
                request.setValue("bytes=\(range.lowerBound)-\(range.upperBound - 1)", forHTTPHeaderField: "Range")
                do {
                    // Only the requested range is read: any other answer is refused before its body.
                    let (bytes, response) = try await session.bytes(for: request)
                    guard let http = response as? HTTPURLResponse, http.statusCode == 206,
                          http.expectedContentLength == Int64(range.count) else {
                        bytes.task.cancel()
                        throw Failure("The pack did not return the requested bytes.")
                    }
                    var buffer = [UInt8](repeating: 0, count: range.count)
                    var count = 0
                    for try await byte in bytes {
                        guard count < buffer.count else { bytes.task.cancel(); break }
                        buffer[count] = byte
                        count += 1
                    }
                    guard count == range.count else { throw Failure("The pack did not return the requested bytes.") }
                    if let final = http.url, final != target { lock.withLock { resolved[url] = final } }
                    return Data(buffer)
                } catch {
                    _ = lock.withLock { resolved.removeValue(forKey: url) }
                    if attempt == 3 || error is CancellationError || Task.isCancelled { throw error }
                }
            }
        }
    }

    // MARK: Assembling

    struct Plan: Sendable {
        /// Pieces to fetch, by pack URL.
        var pieces: [String: Set<Piece>]
        fileprivate var sources: [Int: Source] = [:]
        fileprivate enum Source { case local(String), blob(Piece), chain(String, [Manifest.Patch]) }
    }

    struct Result: Sendable {
        /// The local feed offering `archive`.
        var feed: URL
        var archive: URL
        /// Bytes transferred, including the gaps between merged ranges.
        var downloaded: Int
        var requests: Int
        /// Bytes of the archive's files taken from the installed app.
        var reused: Int
    }

    /// The pack's manifest and feed, which every assembly reads first.
    static func manifest(_ index: Index, source: Source) async throws -> (Manifest, Data, Int) {
        let pieces = [index.manifest, index.feed].sorted { $0.offset < $1.offset }
        let lower = pieces[0].offset, upper = pieces.map { $0.offset + $0.length }.max()!
        let data = try await source.fetch(index.pack, lower..<upper)
        func slice(_ piece: Piece) throws -> Data {
            let bytes = data.subdata(in: (piece.offset - lower)..<(piece.offset - lower + piece.length))
            guard sha256(bytes) == piece.sha256 else { throw Failure("A pack piece does not match its hash.") }
            return bytes
        }
        let manifest = try JSONDecoder().decode(Manifest.self, from: decompress(try slice(index.manifest)))
        return (manifest, try slice(index.feed), data.count)
    }

    /// What `installed` (an app bundle, or nil for none) lacks of the release.
    static func plan(_ manifest: Manifest, packURL: String, installed: [String: String]) -> Plan {
        let installedBySHA = Dictionary(installed.map { ($0.value, $0.key) }, uniquingKeysWith: { first, _ in first })
        var plan = Plan(pieces: [:])
        func add(_ piece: Piece) { plan.pieces[piece.url ?? packURL, default: []].insert(piece) }
        for (index, entry) in manifest.entries.enumerated() where entry.kind == .file && (entry.size ?? 0) > 0 {
            guard let sha = entry.sha256, let blob = entry.blob else { continue }
            if let path = installedBySHA[sha] {
                plan.sources[index] = .local(path)
                continue
            }
            let patches = entry.patches ?? []
            var chain: (String, [Manifest.Patch])?
            // The newest copy the app has: the shortest chain from it.
            if let start = patches.lastIndex(where: { installedBySHA[$0.from] != nil }) {
                let links = Array(patches[start...])
                if links.reduce(0, { $0 + $1.piece.length }) < blob.length {
                    chain = (installedBySHA[patches[start].from]!, links)
                }
            }
            if let (path, links) = chain {
                plan.sources[index] = .chain(path, links)
                links.forEach { add($0.piece) }
            } else {
                plan.sources[index] = .blob(blob)
                add(blob)
            }
        }
        return plan
    }

    typealias Request = (url: String, range: Range<Int>, pieces: [Piece])

    /// `plan`'s pieces as requests, merging ranges no more than `gap` bytes
    /// apart into requests of at most `limit` bytes (or one larger piece).
    static func requests(_ plan: Plan, packURL: String, gap: Int = 32 << 10, limit: Int = 16 << 20) -> [Request] {
        var ranges: [Request] = []
        for (url, pieces) in plan.pieces {
            for piece in pieces.sorted(by: { $0.offset < $1.offset }) {
                if let last = ranges.last, last.url == url, piece.offset <= last.range.upperBound + gap,
                   piece.offset + piece.length - last.range.lowerBound <= limit {
                    ranges[ranges.count - 1].range = last.range.lowerBound..<max(last.range.upperBound, piece.offset + piece.length)
                    ranges[ranges.count - 1].pieces.append(piece)
                } else {
                    ranges.append((url, piece.offset..<(piece.offset + piece.length), [piece]))
                }
            }
        }
        return ranges
    }

    /// Fetches the requests into one file; returns where each piece landed and
    /// what was transferred.
    private static func fetch(_ ranges: [Request], source: Source, into file: URL) async throws -> ([Piece: Int], Int) {
        FileManager.default.createFile(atPath: file.path, contents: nil)
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        var located: [Piece: Int] = [:]
        var written = 0, transferred = 0
        // Six requests at a time, written in order as each arrives.
        try await withThrowingTaskGroup(of: (Int, Data).self) { group in
            var next = 0
            func start() {
                guard next < ranges.count else { return }
                let item = ranges[next], position = next
                next += 1
                group.addTask { (position, try await source.fetch(item.url, item.range)) }
            }
            for _ in 0..<6 { start() }
            while let (position, data) = try await group.next() {
                let item = ranges[position]
                for piece in item.pieces {
                    let bytes = data.subdata(in: (piece.offset - item.range.lowerBound)..<(piece.offset - item.range.lowerBound + piece.length))
                    guard sha256(bytes) == piece.sha256 else { throw Failure("A pack piece does not match its hash.") }
                    located[piece] = written
                    try handle.write(contentsOf: bytes)
                    written += bytes.count
                }
                transferred += data.count
                start()
            }
        }
        return (located, transferred)
    }

    /// Writes the release's archive into `folder` from the installed app (nil
    /// for none) and fetched pieces, verifying every file and the whole archive.
    /// Nil when fetching would not be clearly smaller than the disk image.
    static func assemble(_ index: Index, installed app: URL?, source: Source, into folder: URL,
                         worthIt: (Int) -> Bool = { _ in true }) async throws -> Result? {
        let (manifest, feed, manifestBytes) = try await self.manifest(index, source: source)
        var installed: [String: String] = [:]
        if let app { installed = try hashes(of: app, members(of: app)) }
        // Every member stays inside the app's folder.
        for entry in manifest.entries where !entry.path.isEmpty {
            let parts = entry.path.split(separator: "/", omittingEmptySubsequences: false)
            guard !entry.path.hasPrefix("/"), !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else {
                throw Failure("The update names an invalid path.")
            }
        }
        let plan = plan(manifest, packURL: index.pack, installed: installed)
        let requests = requests(plan, packURL: index.pack)
        guard worthIt(requests.reduce(manifestBytes) { $0 + $1.range.count }) else { return nil }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let piecesFile = folder.appendingPathComponent("pieces")
        defer { try? FileManager.default.removeItem(at: piecesFile) }
        let (located, transferred) = try await fetch(requests, source: source, into: piecesFile)
        let pieces = try FileHandle(forReadingFrom: piecesFile)
        defer { try? pieces.close() }
        func read(_ piece: Piece) throws -> Data {
            guard let at = located[piece] else { throw Failure("A planned piece is missing.") }
            try pieces.seek(toOffset: UInt64(at))
            return try pieces.read(upToCount: piece.length) ?? Data()
        }

        let archiveURL = folder.appendingPathComponent(index.archive.name)
        FileManager.default.createFile(atPath: archiveURL.path, contents: nil)
        let output = try FileHandle(forWritingTo: archiveURL)
        defer { try? output.close() }
        var archiveHash = SHA256()
        var length = 0
        func write(_ data: Data) throws {
            try output.write(contentsOf: data)
            archiveHash.update(data: data)
            length += data.count
        }
        var reused = 0
        for (position, entry) in manifest.entries.enumerated() {
            try Task.checkCancellation()
            let path = entry.path.isEmpty ? index.archive.root : index.archive.root + "/" + entry.path
            let size = entry.size ?? 0
            try write(Archive.header(path: path, kind: entry.kind, mode: entry.mode, size: size, link: entry.link,
                                     mtime: index.archive.mtime))
            guard entry.kind == .file, size > 0 else { continue }
            guard let expected = entry.sha256, let origin = plan.sources[position] else {
                throw Failure("\(entry.path) has no source.")
            }
            switch origin {
            case .local(let path):
                let handle = try FileHandle(forReadingFrom: app!.appendingPathComponent(path))
                defer { try? handle.close() }
                var fileHash = SHA256()
                var copied = 0
                while let chunk = try handle.read(upToCount: 4 << 20), !chunk.isEmpty {
                    fileHash.update(data: chunk)
                    copied += chunk.count
                    try write(chunk)
                }
                guard copied == size, hex(fileHash.finalize()) == expected else {
                    throw Failure("\(path) changed while the update was assembled.")
                }
                reused += size
            case .blob(let blob):
                let data = try decompress(read(blob))
                guard data.count == size, sha256(data) == expected else { throw Failure("\(entry.path) is corrupt.") }
                try write(data)
            case .chain(let path, let links):
                var data = try Data(contentsOf: app!.appendingPathComponent(path))
                for (step, link) in links.enumerated() {
                    guard sha256(data) == link.from else { throw Failure("\(path) changed while the update was assembled.") }
                    data = try Patch.apply(old: data, patch: decompress(read(link.piece)))
                    let target = step + 1 < links.count ? links[step + 1].from : expected
                    guard sha256(data) == target else { throw Failure("A patch for \(entry.path) did not apply.") }
                }
                guard data.count == size else { throw Failure("\(entry.path) is corrupt.") }
                try write(data)
            }
            try write(Data(count: Archive.padding(size)))
        }
        try write(Archive.end)
        guard length == index.archive.length, hex(archiveHash.finalize()) == index.archive.sha256 else {
            throw Failure("The assembled update does not match the release.")
        }
        let feedURL = folder.appendingPathComponent(feedName)
        try feed.write(to: feedURL)
        return Result(feed: feedURL, archive: archiveURL, downloaded: transferred + manifestBytes,
                      requests: requests.count + 1, reused: reused)
    }

    // MARK: Offering the update to Sparkle

    /// Serves an assembled update's feed and archive to Sparkle, which
    /// downloads only web links, over loopback HTTP under an unguessable path.
    final class Offer: Sendable {
        let feed: URL
        private let listener: NWListener

        private init(feed: URL, listener: NWListener) {
            self.feed = feed
            self.listener = listener
        }

        static func start(_ result: Result) async throws -> Offer {
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
            parameters.acceptLocalOnly = true
            let listener = try NWListener(using: parameters)
            let token = UUID().uuidString
            let files = ["/\(token)/\(feedName)": result.feed, "/\(token)/\(result.archive.lastPathComponent)": result.archive]
            let queue = DispatchQueue(label: "wovenmatter.assembled-update")
            listener.newConnectionHandler = { connection in
                connection.start(queue: queue)
                receive(connection, files: files, received: Data())
            }
            let port: UInt16
            do { port = try await withCheckedThrowingContinuation { continuation in
                let pending = Mutex<CheckedContinuation<UInt16, any Error>?>(continuation)
                listener.stateUpdateHandler = { state in
                    switch state {
                    case .ready: pending.withLock { $0.take() }?.resume(returning: listener.port?.rawValue ?? 0)
                    case .failed(let error): pending.withLock { $0.take() }?.resume(throwing: error)
                    case .cancelled, .waiting: pending.withLock { $0.take() }?.resume(throwing: Failure("The update could not be offered."))
                    default: break
                    }
                }
                listener.start(queue: queue)
            } } catch {
                listener.cancel()
                throw error
            }
            guard port > 0, let feed = URL(string: "http://127.0.0.1:\(port)/\(token)/\(feedName)") else {
                listener.cancel()
                throw Failure("The update could not be offered.")
            }
            return Offer(feed: feed, listener: listener)
        }

        func stop() { listener.cancel() }

        private static func receive(_ connection: NWConnection, files: [String: URL], received: Data) {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 16 << 10) { data, _, complete, error in
                let request = received + (data ?? Data())
                guard error == nil, request.count < 64 << 10 else { return connection.cancel() }
                guard let end = request.range(of: Data("\r\n\r\n".utf8)) else {
                    return complete ? connection.cancel() : receive(connection, files: files, received: request)
                }
                let line = String(decoding: request[..<end.lowerBound], as: UTF8.self).split(separator: "\r\n").first ?? ""
                let parts = line.split(separator: " ").map(String.init)
                guard parts.count == 3, parts[0] == "GET" || parts[0] == "HEAD", let file = files[parts[1]],
                      let body = try? FileHandle(forReadingFrom: file), let size = try? body.seekToEnd(),
                      (try? body.seek(toOffset: 0)) != nil else {
                    return send(connection, "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", nil)
                }
                send(connection, "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: \(size)\r\n"
                     + "Connection: close\r\n\r\n", parts[0] == "GET" ? body : nil)
            }
        }

        private static func send(_ connection: NWConnection, _ head: String, _ body: FileHandle?) {
            connection.send(content: Data(head.utf8), completion: .contentProcessed { error in
                if error == nil, let body { stream(connection, body) } else { finish(connection, body) }
            })
        }

        private static func stream(_ connection: NWConnection, _ body: FileHandle) {
            guard let chunk = try? body.read(upToCount: 1 << 20), !chunk.isEmpty else { return finish(connection, body) }
            connection.send(content: chunk, completion: .contentProcessed { error in
                if error == nil { stream(connection, body) } else { finish(connection, body) }
            })
        }

        private static func finish(_ connection: NWConnection, _ body: FileHandle?) {
            try? body?.close()
            connection.send(content: nil, contentContext: .finalMessage, isComplete: true,
                            completion: .contentProcessed { _ in connection.cancel() })
        }
    }
}
