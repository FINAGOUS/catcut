import XCTest
@testable import CatCutKit

/// A struct with padding: its fields total 9 bytes, but Swift rounds its
/// size up to its alignment (8), so size == stride == 16. A hand-written
/// stride of 9 would be exactly the class of bug `NativeBuffer` exists to
/// prevent — the stride must come from `MemoryLayout`, never from arithmetic.
private struct Padded {
    var a: UInt8 = 0
    var b: UInt64 = 0
}

private struct Vertex {
    var x: Float = 0
    var y: Float = 0
    var z: Float = 0
    var w: Float = 0
}

final class NativeBufferTests: XCTestCase {
    func testByteCountUsesStrideNotSize() {
        XCTAssertEqual(MemoryLayout<Padded>.size, 16)
        XCTAssertEqual(MemoryLayout<Padded>.stride, 16)
        let buffer = NativeBuffer<Padded>(count: 3)
        XCTAssertEqual(buffer.byteCount, 3 * MemoryLayout<Padded>.stride)
        XCTAssertEqual(buffer.byteCount, 48)
    }

    func testVertexStride() {
        XCTAssertEqual(MemoryLayout<Vertex>.stride, 16)
        let buffer = NativeBuffer<Vertex>(count: 4)
        XCTAssertEqual(buffer.byteCount, 64)
    }

    func testWriteAndReadRoundTrip() {
        let buffer = NativeBuffer<UInt32>(count: 4)
        buffer.withElementPointer { ptr in
            ptr[0] = 11
            ptr[1] = 22
            ptr[2] = 33
            ptr[3] = 44
        }
        buffer.withElementPointer { ptr in
            XCTAssertEqual(ptr[0], 11)
            XCTAssertEqual(ptr[1], 22)
            XCTAssertEqual(ptr[2], 33)
            XCTAssertEqual(ptr[3], 44)
        }
    }
}
