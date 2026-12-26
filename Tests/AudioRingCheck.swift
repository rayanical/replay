import Foundation
import Synchronization

@main struct AudioRingCheck {
    static func main() {
        let ring = AudioRing(capacity: 8)
        let source: [Float] = [0, 1, 2, 3, 4, 5]
        precondition(source.withUnsafeBufferPointer { ring.push($0.baseAddress!, count: $0.count) })
        var output = [Float](repeating: -1, count: 8)
        precondition(output.withUnsafeMutableBufferPointer { ring.pop(into: $0.baseAddress!, maximum: 4) } == 4)
        precondition(Array(output.prefix(4)) == [0, 1, 2, 3])
        let wrapped: [Float] = [6, 7, 8, 9, 10, 11]
        precondition(wrapped.withUnsafeBufferPointer { ring.push($0.baseAddress!, count: $0.count) })
        precondition(!wrapped.withUnsafeBufferPointer { ring.push($0.baseAddress!, count: 1) }, "Full ring must reject without overwriting")
        precondition(output.withUnsafeMutableBufferPointer { ring.pop(into: $0.baseAddress!, maximum: 8) } == 8)
        precondition(output == [4, 5, 6, 7, 8, 9, 10, 11], "Wraparound must preserve ordering")
        let strided: [Float] = [1, 99, 2, 99, 3, 99]
        precondition(strided.withUnsafeBufferPointer { ring.push($0.baseAddress!, count: 3, stride: 2) })
        precondition(output.withUnsafeMutableBufferPointer { ring.pop(into: $0.baseAddress!, maximum: 8) } == 3)
        precondition(Array(output.prefix(3)) == [1, 2, 3])

        let concurrent = AudioRing(capacity: 4096)
        let finished = DispatchGroup()
        let producerDone = Atomic<Bool>(false)
        finished.enter()
        DispatchQueue.global().async {
            for start in stride(from: 0, to: 1_000_000, by: 32) {
                let values = (start..<min(start + 32, 1_000_000)).map(Float.init)
                while !values.withUnsafeBufferPointer({ concurrent.push($0.baseAddress!, count: $0.count) }) { Thread.sleep(forTimeInterval: 0.00001) }
            }
            producerDone.store(true, ordering: .releasing)
            finished.leave()
        }
        var expected = 0
        var work = [Float](repeating: 0, count: 127)
        while !producerDone.load(ordering: .acquiring) || concurrent.available() > 0 {
            let read = work.withUnsafeMutableBufferPointer { concurrent.pop(into: $0.baseAddress!, maximum: $0.count) }
            if read == 0 { Thread.sleep(forTimeInterval: 0.00001); continue }
            for sample in work.prefix(read) { precondition(sample == Float(expected), "Concurrent stream lost ordering"); expected += 1 }
        }
        finished.wait()
        precondition(expected == 1_000_000)
        print("Audio ring wraparound, overflow, stride, and one-million-sample concurrent transfer passed")
    }
}
