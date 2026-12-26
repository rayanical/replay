import Foundation
import Synchronization

/// A bounded single-producer, single-consumer sample queue. Storage is allocated
/// once; the producer does not allocate, wait on a lock, or shift existing data.
final class AudioRing: @unchecked Sendable {
    private let storage: UnsafeMutablePointer<Float>
    private let capacity: Int
    private let mask: UInt64
    private let written = Atomic<UInt64>(0)
    private let read = Atomic<UInt64>(0)

    init(capacity: Int) {
        precondition(capacity > 0 && (capacity & (capacity - 1)) == 0)
        self.capacity = capacity
        self.mask = UInt64(capacity - 1)
        storage = .allocate(capacity: capacity)
        storage.initialize(repeating: 0, count: capacity)
    }
    deinit { storage.deinitialize(count: capacity); storage.deallocate() }

    /// Call only from the one producer. A failed push leaves the queue unchanged.
    func push(_ input: UnsafePointer<Float>, count: Int, stride: Int = 1) -> Bool {
        guard count >= 0, count <= capacity, stride > 0 else { return false }
        let tail = written.load(ordering: .relaxed)
        let head = read.load(ordering: .acquiring)
        guard UInt64(count) <= UInt64(capacity) - (tail &- head) else { return false }
        let start = Int(tail & mask)
        let first = min(count, capacity - start)
        if stride == 1 {
            storage.advanced(by: start).update(from: input, count: first)
            if count > first { storage.update(from: input.advanced(by: first), count: count - first) }
        } else {
            for index in 0..<count { storage[(start + index) & Int(mask)] = input[index * stride] }
        }
        written.store(tail &+ UInt64(count), ordering: .releasing)
        return true
    }

    /// Call only from the one consumer. Returns the number of samples copied.
    func pop(into output: UnsafeMutablePointer<Float>, maximum: Int) -> Int {
        guard maximum > 0 else { return 0 }
        let head = read.load(ordering: .relaxed)
        let tail = written.load(ordering: .acquiring)
        let count = min(maximum, Int(tail &- head))
        let start = Int(head & mask)
        let first = min(count, capacity - start)
        output.update(from: storage.advanced(by: start), count: first)
        if count > first { output.advanced(by: first).update(from: storage, count: count - first) }
        read.store(head &+ UInt64(count), ordering: .releasing)
        return count
    }

    /// Consumer-side observation; never used to claim that samples were produced.
    func available() -> Int {
        let head = read.load(ordering: .relaxed)
        let tail = written.load(ordering: .acquiring)
        return Int(tail &- head)
    }
}
