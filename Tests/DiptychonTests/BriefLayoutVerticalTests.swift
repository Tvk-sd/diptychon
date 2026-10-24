import XCTest
import AppKit
@testable import Diptychon

/// `BriefLayout.verticalScroll` (Till, 2026-10-24 — "its not scrollable"): a column
/// browser lane must scroll **down**, not spill the tail of the folder into a second
/// sub-column hidden inside the 240pt lane.
///
/// The layout reads the *scroll view's* viewport, never the collection view's bounds
/// (see the type's header note), so the fixture has to be a real scroll view with a
/// real document view — a bare collection view would measure zero and prove nothing.
final class BriefLayoutVerticalTests: XCTestCase {
    /// Minimal data source: the layout only ever asks for a count.
    private final class CountSource: NSObject, NSCollectionViewDataSource {
        let count: Int
        init(count: Int) { self.count = count }
        func collectionView(_ collectionView: NSCollectionView,
                            numberOfItemsInSection section: Int) -> Int { count }
        func collectionView(_ collectionView: NSCollectionView,
                            itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
            NSCollectionViewItem()
        }
    }

    /// A prepared layout in a 240×264 lane (11 rows of 24pt) holding `count` items.
    private func makeLayout(count: Int, vertical: Bool) -> (BriefLayout, CountSource) {
        let layout = BriefLayout()
        layout.verticalScroll = vertical
        layout.columns = 1
        let cv = NSCollectionView()
        cv.collectionViewLayout = layout
        let source = CountSource(count: count)
        cv.dataSource = source
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 240, height: 264))
        scroll.hasVerticalScroller = vertical
        scroll.hasHorizontalScroller = !vertical
        scroll.documentView = cv
        scroll.layoutSubtreeIfNeeded()
        cv.reloadData()
        layout.prepare()
        return (layout, source)
    }

    /// 38 items in an 11-row lane: every one sits in a single column, stacked downward.
    func testVerticalModeStacksEveryItemInOneColumn() {
        let (layout, _) = makeLayout(count: 38, vertical: true)
        XCTAssertEqual(layout.filledColumnCount, 1, "a vertical lane has exactly one column")
        for i in 0..<38 {
            let frame = layout.layoutAttributesForItem(at: IndexPath(item: i, section: 0))?.frame
            XCTAssertEqual(frame?.minX, 0, "item \(i) left the single column")
            XCTAssertEqual(frame?.minY, CGFloat(i) * 24, "item \(i) is not at its row")
        }
    }

    /// The content grows downward, so the scroll view has something to scroll.
    func testVerticalModeContentIsTallerThanTheViewport() {
        let (layout, _) = makeLayout(count: 38, vertical: true)
        XCTAssertEqual(layout.collectionViewContentSize.height, 38 * 24)
        XCTAssertGreaterThan(layout.collectionViewContentSize.height, 264,
                             "content must exceed the lane or nothing scrolls")
    }

    /// Every item is reachable: the union of what the layout reports across the whole
    /// content rect is the full set. This is the regression the user actually hit —
    /// the tail of the folder was unreachable.
    func testVerticalModeReportsEveryItemAcrossTheContent() {
        let (layout, _) = makeLayout(count: 38, vertical: true)
        let all = CGRect(origin: .zero, size: layout.collectionViewContentSize)
        let indices = Set(layout.layoutAttributesForElements(in: all).compactMap { $0.indexPath?.item })
        XCTAssertEqual(indices, Set(0..<38))
    }

    /// Still O(visible): one lane's worth of rows, not the whole folder.
    func testVerticalModeOnlyReportsTheVisibleRows() {
        let (layout, _) = makeLayout(count: 500, vertical: true)
        let viewport = CGRect(x: 0, y: 0, width: 240, height: 264)
        let visible = layout.layoutAttributesForElements(in: viewport).count
        XCTAssertLessThan(visible, 20, "reported \(visible) rows for a 11-row viewport")
    }

    /// The grid mode is untouched: it still fits the height and grows sideways.
    func testGridModeStillSpillsAcross() {
        let (layout, _) = makeLayout(count: 38, vertical: false)
        XCTAssertGreaterThan(layout.filledColumnCount, 1)
        // The exact number is the clip view's height (the scroller eats a few points),
        // so assert the *property*: the grid never grows taller than the lane.
        XCTAssertLessThan(layout.collectionViewContentSize.height, CGFloat(38 * 24),
                          "the grid's height is the viewport's, not the content's")
    }
}
