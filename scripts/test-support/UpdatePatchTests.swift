import Foundation

// Patches round trip through the installed app's `apply`, stay small where the
// files share most bytes, and are made quickly even from repetitive files.

/// Repeatable bytes, so a failure can be reproduced.
private struct Bytes {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }
    mutating func data(_ count: Int) -> Data {
        var data = Data(count: count)
        data.withUnsafeMutableBytes { buffer in
            for index in 0..<count { buffer[index] = UInt8(truncatingIfNeeded: next()) }
        }
        return data
    }
}

private func repeated(_ block: Data, _ count: Int) -> Data {
    var data = Data(capacity: count)
    while data.count < count { data.append(block.prefix(count - data.count)) }
    return data
}

/// The patch's control and extra streams: what a patch carries beyond the old file's bytes.
private func carried(_ patch: Data) -> Int {
    func int(_ at: Int) -> Int {
        (0..<8).reduce(0) { $0 | Int(patch[patch.startIndex + at + $1]) << (8 * $1) }
    }
    return int(0) + int(16)
}

/// Makes and applies the patch from `old` to `new` within five seconds;
/// `limit` bounds the patch's control and extra bytes. Prints any failure and
/// returns whether it passed.
private func passes(_ name: String, _ old: Data, _ new: Data, carrying limit: Int?) -> Bool {
    let started = Date()
    let patch = UpdateAssembly.Patch.make(old: old, new: new)
    let elapsed = Date().timeIntervalSince(started)
    var problems: [String] = []
    do {
        if try UpdateAssembly.Patch.apply(old: old, patch: patch) != new { problems.append("does not rebuild the new file") }
    } catch {
        problems.append("is refused: \(error)")
    }
    if let limit, carried(patch) > limit { problems.append("carries \(carried(patch)) bytes, more than \(limit)") }
    if elapsed > 5 { problems.append(String(format: "took %.2fs, more than 5s", elapsed)) }
    if problems.isEmpty { return true }
    print("FAIL \(name) (\(old.count) → \(new.count) bytes): the patch " + problems.joined(separator: ", "))
    return false
}

@main
enum UpdatePatchTests {
    static func main() {
        var bytes = Bytes(state: 1)
        let started = Date()
        var failures = 0
        func check(_ name: String, _ old: Data, _ new: Data, carrying limit: Int? = nil) {
            if !passes(name, old, new, carrying: limit) { failures += 1 }
        }

        check("both empty", Data(), Data())
        check("empty old", Data(), bytes.data(1000))
        check("empty new", bytes.data(1000), Data(), carrying: 0)
        for size in 1..<16 {
            let small = bytes.data(size)
            check("tiny \(size), same", small, small, carrying: 24)
            check("tiny \(size), changed", small, bytes.data(size))
            check("tiny \(size) from empty", Data(), small)
            check("tiny \(size) to empty", small, Data())
            check("tiny \(size) from larger", bytes.data(4096), small)
            check("tiny \(size) into larger", small, small + bytes.data(4096) + small)
        }

        check("all zero", Data(count: 1 << 20), Data(count: 1 << 20), carrying: 24)
        check("all zero, grown", Data(count: 1 << 20), Data(count: 3 << 19), carrying: 2 * 24)
        check("all zero from random", bytes.data(1 << 20), Data(count: 1 << 20))
        check("random from all zero", Data(count: 1 << 20), bytes.data(1 << 20))

        // Repetitive files: a short and a page-long period, shifted, edited and grown.
        let size = 8 << 20
        for period in [1, 7, 4096] {
            let block = bytes.data(period)
            let old = repeated(block, size)
            check("period \(period), same", old, old, carrying: 24)
            check("period \(period), shifted", old, Data(block.suffix(period / 2 + 1)) + old, carrying: 4096)
            var edited = old
            for at in stride(from: 1000, to: size, by: 1 << 16) { edited[at] ^= 0x5A }
            check("period \(period), edited", old, edited)
            let inserted = bytes.data(3000)
            check("period \(period), inserted", old, old.prefix(size / 2) + inserted + old.suffix(from: size / 2),
                  carrying: 3000 + 4096)
            check("period \(period), grown", old, old + old.prefix(size / 4), carrying: 4096)
        }

        // Unrelated files, and files sharing most of their bytes.
        check("random", bytes.data(1 << 18), bytes.data(1 << 18))
        let old = bytes.data(4 << 20)
        let block = 64 << 10, from = 1 << 20, to = 3 << 20
        let moved = old.prefix(from) + old[from + block..<to] + old[from..<from + block] + old.suffix(from: to)
        check("moved block", old, moved, carrying: 1024)
        // Exercise every old-file alignment with both an unaligned start in
        // the new file and a match reaching the final window of the old file.
        for offset in 0..<8 {
            let tail = old.suffix(from: from + offset)
            check("shifted tail \(offset)", old, bytes.data(37) + tail, carrying: 256)
        }
        let insertion = bytes.data(5000)
        let edited = old.prefix(1 << 20) + insertion + old[(1 << 20)..<(2 << 20)] + old.suffix(from: (2 << 20) + 7000)
        check("insertion and deletion", old, edited, carrying: 5000 + 1024)
        check("prefix removed", old, old.suffix(from: 12345), carrying: 1024)
        var changed = old
        for at in stride(from: 777, to: changed.count, by: 100_003) { changed[at] &+= 1 }
        check("bytes changed", old, changed, carrying: 4096)

        guard failures == 0 else {
            print("\(failures) update patch tests failed.")
            exit(1)
        }
        print(String(format: "Update patch tests passed in %.1fs.", Date().timeIntervalSince(started)))
    }
}
