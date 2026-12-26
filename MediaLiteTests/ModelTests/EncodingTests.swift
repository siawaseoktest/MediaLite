import XCTest
@testable import MediaLite

final class EncodingTests: XCTestCase {
    func testResolution() {
        let portrait = CGSize(width: 2160, height: 3840)
        XCTAssertEqual(ResolutionLimit.fullHD.size(for: portrait, video: true), CGSize(width: 1080, height: 1920))
        let small = CGSize(width: 321, height: 241)
        XCTAssertEqual(ResolutionLimit.hd.size(for: small), small)
        XCTAssertEqual(ResolutionLimit.hd.size(for: small, video: true), CGSize(width: 320, height: 240))
    }
}
