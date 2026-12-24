import CoreGraphics
import XCTest

@testable import Egasu

final class ReorderGeometryTests: XCTestCase {
    @MainActor
    func testAccountDragTracksScrollWithoutPointerMovement() {
        let ids = ["claude", "codex", "antigravity"]
        let frames = [
            "claude": CGRect(x: 0, y: 60, width: 100, height: 40),
            "codex": CGRect(x: 0, y: 100, width: 100, height: 40),
            "antigravity": CGRect(x: 0, y: 140, width: 100, height: 40),
        ]
        let point = CGPoint(x: 20, y: 120)
        var drag = AccountListView.DragPreview(dragged: "claude", ids: ids, frames: frames, startTop: 60)
        XCTAssertTrue(drag.update(at: point, listTop: 60))
        XCTAssertEqual(drag.move, .provider(dragged: "claude", target: "codex"))
        XCTAssertFalse(drag.update(at: point, listTop: 33))
        XCTAssertTrue(drag.update(at: point, listTop: 32))
        XCTAssertEqual(drag.move, .provider(dragged: "claude", target: "antigravity"))
        XCTAssertFalse(drag.update(at: point, listTop: 20))
        XCTAssertTrue(drag.update(at: point, listTop: 60))
        XCTAssertEqual(drag.move, .provider(dragged: "claude", target: "codex"))
        XCTAssertTrue(drag.update(at: point, listTop: 100))
        XCTAssertNil(drag.pendingMove(in: ids))
    }

    func testRegularRowsKeepCrossingThreshold() {
        let frames = [
            "dragged": CGRect(x: 0, y: 0, width: 100, height: 40),
            "target": CGRect(x: 0, y: 40, width: 100, height: 40),
        ]

        XCTAssertNil(
            reorderTarget(
                at: CGPoint(x: 20, y: 44),
                in: frames,
                excluding: "dragged",
                orderedIDs: ["dragged", "target"]
            )
        )
        XCTAssertEqual(
            reorderTarget(
                at: CGPoint(x: 20, y: 48),
                in: frames,
                excluding: "dragged",
                orderedIDs: ["dragged", "target"]
            ),
            "target"
        )
    }

    func testDividerCanUseRegularRowThresholdWhenDraggingDown() {
        let frames = [
            "dragged": CGRect(x: 0, y: 0, width: 100, height: 40),
            "divider": CGRect(x: 0, y: 40, width: 100, height: 40),
        ]

        XCTAssertNil(
            reorderTarget(
                at: CGPoint(x: 20, y: 44),
                in: frames,
                excluding: "dragged",
                orderedIDs: ["dragged", "divider"]
            )
        )
        XCTAssertEqual(
            reorderTarget(
                at: CGPoint(x: 20, y: 48),
                in: frames,
                excluding: "dragged",
                orderedIDs: ["dragged", "divider"]
            ),
            "divider"
        )
    }

    func testDividerCanUseRegularRowThresholdWhenDraggingUp() {
        let frames = [
            "above": CGRect(x: 0, y: 0, width: 100, height: 40),
            "divider": CGRect(x: 0, y: 40, width: 100, height: 40),
            "dragged": CGRect(x: 0, y: 80, width: 100, height: 40),
        ]

        XCTAssertNil(
            reorderTarget(
                at: CGPoint(x: 20, y: 76),
                in: frames,
                excluding: "dragged",
                orderedIDs: ["above", "divider", "dragged"],
            )
        )
        XCTAssertEqual(
            reorderTarget(
                at: CGPoint(x: 20, y: 72),
                in: frames,
                excluding: "dragged",
                orderedIDs: ["above", "divider", "dragged"],
            ),
            "divider"
        )
    }
}
