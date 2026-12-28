import Darwin
import Foundation

/// An `mmap`-backed set of UTF-8 file paths used for scan deletion
/// reconciliation.
///
/// Storing seen paths in SQLite's `temp.file_scan_seen` with
/// `PRAGMA temp_store = FILE` spills hundreds of megabytes of temp-file writes
/// during an unchanged rescan; storing 128K `String`s in a Swift `Set`
/// fragments `MALLOC_SMALL` magazines by ~20 MB that `libmalloc` retains after
/// the scan. Packing all UTF-8 bytes and `(offset, length)` spans into two
/// anonymous `mmap` regions writes zero bytes to disk and returns 100% of the
/// pages to the OS via `munmap` the moment the scan finishes or is discarded.
/// Strictly owned by one actor (`FileNameIndex`) while being populated, then
/// transferred exclusively and read-only into `finishScan`'s database write
/// after `prepareForLookup()`.
final class SeenPathSet: @unchecked Sendable {
    private static let lengthBits = 24
    private static let lengthMask: UInt64 = (1 << lengthBits) - 1
    private static let initialBytesCapacity = 64 * 1024
    private static let initialSpanCapacity = 1024

    private var bytesPtr: UnsafeMutablePointer<UInt8>?
    private var bytesCapacity = 0
    private var bytesCount = 0

    private var spansPtr: UnsafeMutablePointer<UInt64>?
    private var spansCapacity = 0
    private var spansCount = 0

    private var isSorted = true
    /// Set if an `mmap` growth fails or a path exceeds the packed length cap;
    /// callers must skip deletion reconciliation rather than erase valid rows.
    private(set) var isIncomplete = false

    var count: Int {
        self.spansCount
    }

    var isEmpty: Bool {
        self.spansCount == 0
    }

    deinit {
        self.release()
    }

    func insert(_ path: String) {
        var mutable = path
        mutable.withUTF8 { utf8 in
            guard utf8.count <= Int(Self.lengthMask) else {
                self.isIncomplete = true
                return
            }
            let start = self.bytesCount
            let needed = start + utf8.count
            if needed > self.bytesCapacity {
                self.growBytes(toAtLeast: needed)
            }
            guard needed <= self.bytesCapacity, let dst = self.bytesPtr else {
                self.isIncomplete = true
                return
            }
            if let src = utf8.baseAddress, !utf8.isEmpty {
                memcpy(dst + start, src, utf8.count)
            }
            if self.spansCount == self.spansCapacity {
                self.growSpans()
            }
            guard self.spansCount < self.spansCapacity, let spans = self.spansPtr else {
                self.isIncomplete = true
                return
            }
            self.bytesCount = needed
            spans[self.spansCount] = (UInt64(start) << Self.lengthBits) | UInt64(utf8.count)
            self.spansCount += 1
            self.isSorted = false
        }
    }

    /// Prepares the set for `contains(_:)` lookups. Sorts spans in exact
    /// UTF-8 byte order (`memcmp`), matching SQLite's `BINARY` collation.
    func prepareForLookup() {
        guard !self.isSorted, self.spansCount > 1,
              let base = self.bytesPtr, let spans = self.spansPtr
        else {
            self.isSorted = true
            return
        }
        var buffer = UnsafeMutableBufferPointer(start: spans, count: self.spansCount)
        buffer.sort { lhs, rhs in
            Self.compare(lhs, rhs, base: base) < 0
        }
        self.isSorted = true
    }

    /// Returns whether `path` was recorded in this set. Call
    /// `prepareForLookup()` once before querying.
    func contains(_ path: String) -> Bool {
        guard self.spansCount > 0, let base = self.bytesPtr, let spans = self.spansPtr else {
            return false
        }
        if !self.isSorted {
            self.prepareForLookup()
        }
        var mutable = path
        return mutable.withUTF8 { target in
            var low = 0
            var high = self.spansCount - 1
            while low <= high {
                let mid = low + (high - low) / 2
                let cmp = Self.compare(spans[mid], to: target, base: base)
                if cmp == 0 {
                    return true
                }
                if cmp < 0 {
                    low = mid + 1
                } else {
                    high = mid - 1
                }
            }
            return false
        }
    }

    func release() {
        if let ptr = self.bytesPtr, self.bytesCapacity > 0 {
            munmap(ptr, self.bytesCapacity)
        }
        self.bytesPtr = nil
        self.bytesCapacity = 0
        self.bytesCount = 0

        if let ptr = self.spansPtr, self.spansCapacity > 0 {
            munmap(ptr, self.spansCapacity * MemoryLayout<UInt64>.stride)
        }
        self.spansPtr = nil
        self.spansCapacity = 0
        self.spansCount = 0
        self.isSorted = true
        self.isIncomplete = false
    }

    private func growBytes(toAtLeast needed: Int) {
        var next = max(self.bytesCapacity, Self.initialBytesCapacity)
        while next < needed {
            next *= 2
        }
        let aligned = Self.pageAligned(next)
        guard let raw = Self.allocatePages(byteCount: aligned) else { return }
        let typed = raw.assumingMemoryBound(to: UInt8.self)
        if let old = self.bytesPtr {
            if self.bytesCount > 0 {
                memcpy(typed, old, self.bytesCount)
            }
            munmap(old, self.bytesCapacity)
        }
        self.bytesPtr = typed
        self.bytesCapacity = aligned
    }

    private func growSpans() {
        let next = self.spansCapacity == 0 ? Self.initialSpanCapacity : self.spansCapacity * 2
        let byteCount = Self.pageAligned(next * MemoryLayout<UInt64>.stride)
        guard let raw = Self.allocatePages(byteCount: byteCount) else { return }
        let typed = raw.assumingMemoryBound(to: UInt64.self)
        if let old = self.spansPtr {
            if self.spansCount > 0 {
                memcpy(typed, old, self.spansCount * MemoryLayout<UInt64>.stride)
            }
            munmap(old, self.spansCapacity * MemoryLayout<UInt64>.stride)
        }
        self.spansPtr = typed
        self.spansCapacity = byteCount / MemoryLayout<UInt64>.stride
    }

    private static func allocatePages(byteCount: Int) -> UnsafeMutableRawPointer? {
        let ptr = mmap(nil, byteCount, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0)
        guard ptr != MAP_FAILED else { return nil }
        return ptr
    }

    private static let pageSize = max(4096, Int(sysconf(_SC_PAGESIZE)))

    private static func pageAligned(_ size: Int) -> Int {
        let page = Self.pageSize
        return (size + page - 1) & ~(page - 1)
    }

    private static func compare(_ lhs: UInt64, _ rhs: UInt64, base: UnsafePointer<UInt8>) -> Int32 {
        let lhsOffset = Int(lhs >> Self.lengthBits)
        let lhsLength = Int(lhs & Self.lengthMask)
        let rhsOffset = Int(rhs >> Self.lengthBits)
        let rhsLength = Int(rhs & Self.lengthMask)
        let shared = min(lhsLength, rhsLength)
        if shared > 0 {
            let cmp = memcmp(base + lhsOffset, base + rhsOffset, shared)
            if cmp != 0 {
                return cmp
            }
        }
        if lhsLength < rhsLength { return -1 }
        if lhsLength > rhsLength { return 1 }
        return 0
    }

    private static func compare(
        _ span: UInt64,
        to target: UnsafeBufferPointer<UInt8>,
        base: UnsafePointer<UInt8>
    ) -> Int32 {
        let offset = Int(span >> Self.lengthBits)
        let length = Int(span & Self.lengthMask)
        let shared = min(length, target.count)
        if shared > 0, let targetBase = target.baseAddress {
            let cmp = memcmp(base + offset, targetBase, shared)
            if cmp != 0 {
                return cmp
            }
        }
        if length < target.count { return -1 }
        if length > target.count { return 1 }
        return 0
    }
}
