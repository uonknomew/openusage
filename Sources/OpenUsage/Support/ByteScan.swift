import Foundation

/// Cheap byte-level helpers for the readers that follow growing JSON-lines files (hook spools, session transcripts).
/// `Data.range(of:)`, `split` and re-parsing whole windows were what kept the app busy on a machine whose transcripts
/// are written to all day: these search with `memmem`/`memchr` and only ever look at bytes appended since the last look.
enum ByteScan {
    /// Whether `haystack` holds `needle` (`memmem`, no allocation).
    static func contains(_ haystack: UnsafeRawBufferPointer, _ needle: StaticString) -> Bool {
        guard let base = haystack.baseAddress, haystack.count >= needle.utf8CodeUnitCount else { return false }
        return memmem(base, haystack.count, needle.utf8Start, needle.utf8CodeUnitCount) != nil
    }

    static func contains(_ haystack: Data, _ needle: StaticString) -> Bool {
        haystack.withUnsafeBytes { contains($0, needle) }
    }

    static func hasPrefix(_ haystack: UnsafeRawBufferPointer, _ prefix: StaticString) -> Bool {
        guard let base = haystack.baseAddress, haystack.count >= prefix.utf8CodeUnitCount else { return false }
        return memcmp(base, prefix.utf8Start, prefix.utf8CodeUnitCount) == 0
    }

    /// Calls `body` for every complete line (newline-terminated) in `data`, without copying, with the index just past
    /// the line's newline; returns how many bytes were consumed (up to and including the last newline). A trailing
    /// line without a newline is left for later.
    @discardableResult
    static func forEachLine(in data: Data, _ body: (UnsafeRawBufferPointer, Int) -> Void) -> Int {
        data.withUnsafeBytes { raw -> Int in
            guard let base = raw.baseAddress else { return 0 }
            var start = 0
            while start < raw.count, let hit = memchr(base + start, 10, raw.count - start) {
                let end = base.distance(to: UnsafeRawPointer(hit))
                body(UnsafeRawBufferPointer(start: base + start, count: end - start), end + 1)
                start = end + 1
            }
            return start
        }
    }

    /// Reads `[from, to)` of a file in chunks and calls `body` for each complete line (with the file offset just past
    /// it), so a 24 MB range never sits in memory at once. Returns the offset just past the last complete line, which
    /// is where the next read should start. `skipFirst` drops the first line (the range began in the middle of one).
    static func scanLines(_ handle: FileHandle, from start: UInt64, to end: UInt64, skipFirst: Bool = false,
                          chunk: Int = 4 << 20, _ body: (UnsafeRawBufferPointer, UInt64) -> Void) -> UInt64 {
        var position = start
        var carry = Data()
        var consumed = start
        var skipping = skipFirst
        while position < end {
            try? handle.seek(toOffset: position)
            let want = Int(min(UInt64(chunk), end - position))
            guard let fresh = try? handle.read(upToCount: want), !fresh.isEmpty else { break }
            let bufferStart = position - UInt64(carry.count)
            position += UInt64(fresh.count)
            let buffer = carry.isEmpty ? fresh : carry + fresh
            let used = forEachLine(in: buffer) { line, next in
                if skipping { skipping = false } else { body(line, bufferStart + UInt64(next)) }
            }
            carry = used < buffer.count ? Data(buffer[buffer.startIndex.advanced(by: used)...]) : Data()
            consumed = position - UInt64(carry.count)
        }
        return consumed
    }

    /// File facts used to tell "unchanged", "grew" and "was replaced" apart.
    struct Stat: Equatable {
        var size: UInt64
        var modified: Date
        var inode: UInt64
    }

    static func stat(_ url: URL) -> Stat? {
        var info = Darwin.stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        return Stat(size: UInt64(info.st_size),
                    modified: Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9),
                    inode: UInt64(info.st_ino))
    }
}

/// Follows an append-only JSON-lines file: the first look replays the last `window` bytes, every later look feeds only
/// the lines appended since. A file that was replaced (rotated) or shrank starts over; so does one that grew by more
/// than a window between looks (the old window logic would have skipped those bytes anyway).
struct SpoolCursor {
    private(set) var stat: ByteScan.Stat?
    private(set) var offset: UInt64 = 0
    private var started = false

    /// Brings state up to date. `reset` is called when state must be rebuilt from scratch; `line` gets each new line
    /// with the offset just past it. Returns whether the file changed since the last call.
    @discardableResult
    mutating func advance(_ file: URL, window: UInt64?, reset: () -> Void, line: (UnsafeRawBufferPointer, UInt64) -> Void) -> Bool {
        guard let now = ByteScan.stat(file) else {
            if started || stat != nil { reset() }
            started = false; stat = nil; offset = 0
            return true
        }
        if started, now == stat { return false }
        defer { stat = now }
        let restart = !started || now.inode != stat?.inode || now.size < offset || (window.map { now.size - offset > $0 } ?? false)
        guard let handle = try? FileHandle(forReadingFrom: file) else { return false }
        defer { try? handle.close() }
        var from = offset
        var skipFirst = false
        if restart {
            reset()
            from = window.map { now.size > $0 ? now.size - $0 : 0 } ?? 0
            skipFirst = from > 0
        }
        started = true
        guard now.size > from else { offset = from; return true }
        offset = ByteScan.scanLines(handle, from: from, to: now.size, skipFirst: skipFirst, line)
        return true
    }
}
