import SwiftUI
import XCTest
@testable import XMPPChatUI

/// L1 tests for the tablet layout decision. The view itself needs a host
/// app to render, so only the pure policy is covered here.
final class ChatLayoutPolicyTests: XCTestCase {

    func testSideBySideOnPadAtRegularWidth() {
        XCTAssertTrue(ChatLayoutPolicy.usesSideBySide(supportsTablet: nil, isPad: true, horizontalSizeClass: .regular))
        XCTAssertTrue(ChatLayoutPolicy.usesSideBySide(supportsTablet: true, isPad: true, horizontalSizeClass: .regular))
    }

    func testStackedOnPhone() {
        XCTAssertFalse(ChatLayoutPolicy.usesSideBySide(supportsTablet: nil, isPad: false, horizontalSizeClass: .regular))
        XCTAssertFalse(ChatLayoutPolicy.usesSideBySide(supportsTablet: nil, isPad: false, horizontalSizeClass: .compact))
    }

    func testStackedOnPadInCompactSplitView() {
        XCTAssertFalse(ChatLayoutPolicy.usesSideBySide(supportsTablet: nil, isPad: true, horizontalSizeClass: .compact))
        XCTAssertFalse(ChatLayoutPolicy.usesSideBySide(supportsTablet: nil, isPad: true, horizontalSizeClass: nil))
    }

    func testHostCanTurnTabletLayoutOff() {
        XCTAssertFalse(ChatLayoutPolicy.usesSideBySide(supportsTablet: false, isPad: true, horizontalSizeClass: .regular))
    }
}

// MARK: - Avatar crop (delta 2612)

final class AvatarCropTests: XCTestCase {
    func testCenteredSquareOfALandscapeImage() {
        // 400x200 filling a 100 box: scale 0.5, the centre 200x200 is selected.
        let rect = AvatarCrop.cropRect(imageSize: CGSize(width: 400, height: 200), side: 100, zoom: 1, offset: .zero)
        XCTAssertEqual(rect, CGRect(x: 100, y: 0, width: 200, height: 200))
    }

    func testOffsetIsClampedAndZoomShrinksTheSelection() {
        let rect = AvatarCrop.cropRect(imageSize: CGSize(width: 400, height: 200), side: 100, zoom: 2, offset: CGSize(width: 10_000, height: 0))
        XCTAssertEqual(rect, CGRect(x: 0, y: 50, width: 100, height: 100))
    }
}
