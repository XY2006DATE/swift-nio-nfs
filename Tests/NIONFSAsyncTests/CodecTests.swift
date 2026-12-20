import Foundation
import XCTest
@testable import NIONFSAsync

final class CodecTests: XCTestCase {
    func testWireFormat() throws {
        var x = XDR()
        x.string("abc")
        XCTAssertEqual(x.data,Data([0,0,0,3,97,98,99,0]))
        x.u64(UInt64.max)
        x.bool(false)
        XCTAssertEqual(try x.string(), "abc")
        XCTAssertEqual(try x.u64(), UInt64.max)
        XCTAssertFalse(try x.bool())
        XCTAssertThrowsError(try x.u32())
    }
    func testBounds() throws {
        for payload in [[0,0,0,1,42],[255,255,255,255],[0,0,0,1,255,0,0,0]] as [[UInt8]] {
            var x = XDR(Data(payload))
            XCTAssertThrowsError(try x.string())
        }
        var y = XDR(Data([0,0,0,2]))
        XCTAssertThrowsError(try y.bool())
    }
}
