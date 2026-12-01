/// Capacity limits for the on-device buffer.
public struct BufferLimits: Sendable, Equatable {
    /// Maximum number of buffered traces (at least 1).
    public let maxCount: Int
    /// Maximum total encoded size in bytes (at least 1). This is the disk/memory cap.
    public let maxBytes: Int

    public init(maxCount: Int = 500, maxBytes: Int = 1_000_000) {
        self.maxCount = max(1, maxCount)
        self.maxBytes = max(1, maxBytes)
    }
}

/// Why the buffer refused a new trace.
public enum AdmissionRejection: String, Error, Sendable, Equatable, CaseIterable {
    /// The single trace is larger than `maxBytes`.
    case oversized
    /// Full, and every evictable entry outranks the newcomer (a head-sampled
    /// trace never evicts a tail trace).
    case fullOfHigherPriority
    /// Full, and the only entries left are in flight to the server.
    case fullInFlight
    /// A trace with this id is already buffered.
    case duplicateID
}

/// A bounded, priority-aware queue of traces waiting for upload.
///
/// Value type, no concurrency of its own: `TracePipeline` (an actor) owns the
/// only instance. Keeping the policy here, outside the actor, means every
/// eviction rule is unit-testable without `await`.
///
/// **Eviction order** when a newcomer does not fit: oldest head-sampled entry
/// first; then, only if the newcomer is itself a tail trace, the oldest tail
/// entry. Entries that are leased (in flight) are never evicted, so an
/// acknowledgement can never refer to a trace that was already counted as
/// evicted. Admission is all-or-nothing: if evicting every eligible entry
/// still would not make room, nothing is evicted and the newcomer is refused.
///
/// Operations are O(n) in the number of buffered entries, which is bounded by
/// `BufferLimits.maxCount` (hundreds, not millions).
public struct TraceBuffer: Sendable {
    public enum Priority: Int, Sendable, Comparable {
        case head = 0
        case tail = 1
        public static func < (lhs: Priority, rhs: Priority) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    struct Entry: Sendable {
        var upload: UploadTrace
        var bytes: Int
        let priority: Priority
        let sequence: UInt64
        var leased: Bool
        /// Number of flushes that have leased this entry.
        var deliveryAttempts: Int
    }

    public let limits: BufferLimits
    private(set) var entries: [Entry] = []
    public private(set) var totalBytes: Int = 0
    private var nextSequence: UInt64 = 0

    public init(limits: BufferLimits) {
        self.limits = limits
    }

    public var count: Int { entries.count }
    public var isEmpty: Bool { entries.isEmpty }
    public var leasedCount: Int { entries.reduce(0) { $1.leased ? $0.saturatingAdd(1) : $0 } }
    public var ids: [String] { entries.map(\.upload.id) }

    public func contains(_ id: String) -> Bool { entries.contains { $0.upload.id == id } }

    public func upload(for id: String) -> UploadTrace? {
        entries.first { $0.upload.id == id }?.upload
    }

    /// Adds `upload`, evicting lower-priority or older entries if needed.
    /// Returns the ids evicted to make room.
    public mutating func admit(
        _ upload: UploadTrace, bytes: Int, priority: Priority
    ) -> Result<[String], AdmissionRejection> {
        let size = max(0, bytes)
        guard size <= limits.maxBytes else { return .failure(.oversized) }
        guard !contains(upload.id) else { return .failure(.duplicateID) }

        // Plan first, mutate only if the plan succeeds.
        var victims: [Int] = []
        var freedBytes = 0
        func fits() -> Bool {
            let countAfter = entries.count - victims.count + 1
            // Subtract before adding, and saturate, so no byte total can trap.
            let bytesAfter = max(0, totalBytes - freedBytes).saturatingAdd(size)
            return countAfter <= limits.maxCount && bytesAfter <= limits.maxBytes
        }
        if !fits() {
            let eligible = evictionCandidates(forNewcomer: priority)
            for index in eligible {
                victims.append(index)
                freedBytes = freedBytes.saturatingAdd(entries[index].bytes)
                if fits() { break }
            }
            guard fits() else {
                let anyIdle = entries.contains { !$0.leased }
                return .failure(anyIdle ? .fullOfHigherPriority : .fullInFlight)
            }
        }

        let evictedIDs = victims.map { entries[$0].upload.id }
        let victimSet = Set(victims)
        if !victimSet.isEmpty {
            entries = entries.enumerated().filter { !victimSet.contains($0.offset) }.map(\.element)
            totalBytes = max(0, totalBytes - freedBytes)
        }
        entries.append(Entry(
            upload: upload, bytes: size, priority: priority,
            sequence: nextSequence, leased: false, deliveryAttempts: 0
        ))
        nextSequence &+= 1 // wraps after 2^64 admissions; order only matters among live entries
        totalBytes = totalBytes.saturatingAdd(size)
        return .success(evictedIDs)
    }

    /// Indices of entries the newcomer may evict, in eviction order.
    func evictionCandidates(forNewcomer priority: Priority) -> [Int] {
        let idle = entries.indices.filter { !entries[$0].leased }
        let heads = idle.filter { entries[$0].priority == .head }
            .sorted { entries[$0].sequence < entries[$1].sequence }
        guard priority == .tail else { return heads }
        let tails = idle.filter { entries[$0].priority == .tail }
            .sorted { entries[$0].sequence < entries[$1].sequence }
        return heads + tails
    }

    /// Leases up to `maxCount` idle entries (oldest first) for one upload and
    /// bumps their delivery-attempt counters. Ids in `excluding` are skipped.
    /// Returns the leased ids.
    public mutating func lease(maxCount: Int, excluding: Set<String> = []) -> [String] {
        guard maxCount > 0 else { return [] }
        var leased: [String] = []
        for index in entries.indices where !entries[index].leased && !excluding.contains(entries[index].upload.id) {
            guard leased.count < maxCount else { break }
            entries[index].leased = true
            entries[index].deliveryAttempts = entries[index].deliveryAttempts.saturatingAdd(1)
            leased.append(entries[index].upload.id)
        }
        return leased
    }

    /// The current wire payload for `ids`, rebuilt from the buffer each time
    /// so a consent change made mid-retry is honoured on the next attempt.
    public func uploads(for ids: [String]) -> [UploadTrace] {
        let wanted = Set(ids)
        return entries.filter { wanted.contains($0.upload.id) }.map(\.upload)
    }

    /// Removes `ids` (acknowledged or permanently rejected). Returns how many were present.
    @discardableResult
    public mutating func remove(_ ids: Set<String>) -> Int {
        guard !ids.isEmpty else { return 0 }
        var removed = 0
        var freed = 0
        entries.removeAll { entry in
            guard ids.contains(entry.upload.id) else { return false }
            removed += 1
            freed = freed.saturatingAdd(entry.bytes)
            return true
        }
        totalBytes = max(0, totalBytes - freed)
        return removed
    }

    /// Returns `ids` to the idle pool after a failed or partial upload.
    public mutating func release(_ ids: Set<String>) {
        for index in entries.indices where ids.contains(entries[index].upload.id) {
            entries[index].leased = false
        }
    }

    /// Removes idle entries that have already been leased `maxAttempts` times
    /// without being acknowledged. Returns their ids.
    public mutating func removeExhausted(maxAttempts: Int) -> [String] {
        let limit = max(1, maxAttempts)
        let exhausted = entries.filter { !$0.leased && $0.deliveryAttempts >= limit }.map(\.upload.id)
        remove(Set(exhausted))
        return exhausted
    }

    /// Drops prompt/response text from every buffered trace (consent revoked).
    /// `resize` recomputes each trace's encoded size; removing text can only
    /// shrink a trace, so the result is clamped to `0...oldSize` and the byte
    /// cap keeps holding whatever `resize` returns. Returns how many traces changed.
    @discardableResult
    public mutating func stripContent(resize: (UploadTrace) -> Int) -> Int {
        var changed = 0
        for index in entries.indices where entries[index].upload.content != nil {
            entries[index].upload.content = nil
            let newBytes = min(entries[index].bytes, max(0, resize(entries[index].upload)))
            totalBytes = max(0, totalBytes - entries[index].bytes).saturatingAdd(newBytes)
            entries[index].bytes = newBytes
            changed += 1
        }
        return changed
    }

    /// Every buffered trace in admission order, for persistence.
    public var snapshot: [UploadTrace] { entries.map(\.upload) }
}
