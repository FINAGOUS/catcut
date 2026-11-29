import Foundation

/// Raw byte buffer for native interop (future Metal / VideoToolbox paths).
///
/// The byte size is ALWAYS derived from `MemoryLayout<Element>.stride` —
/// never a hand-written constant. This is the rule that burned the Windows
/// build (a vertex stride written as 24 when the real struct was 28 bytes),
/// so it is enforced here by construction: there is no API that takes a size.
public final class NativeBuffer<Element> {
    public let count: Int
    /// Total bytes: `count * MemoryLayout<Element>.stride`.
    public let byteCount: Int
    public let baseAddress: UnsafeMutableRawPointer

    public init(count: Int) {
        self.count = count
        self.byteCount = count * MemoryLayout<Element>.stride
        self.baseAddress = UnsafeMutableRawPointer.allocate(
            byteCount: byteCount,
            alignment: MemoryLayout<Element>.alignment
        )
    }

    public func withElementPointer<R>(_ body: (UnsafeMutablePointer<Element>) throws -> R) rethrows -> R {
        try body(baseAddress.assumingMemoryBound(to: Element.self))
    }

    deinit {
        baseAddress.deallocate()
    }
}
