import XCTest
@testable import Diptychon

/// The table used to redraw only when the set of files changed. A file that got a
/// tag, or grew, kept its old row until the user left the folder and came back.
final class ListRedrawTests: XCTestCase {
    private func item(_ name: String, size: Int64 = 1, tags: [FinderTag] = []) -> FileItem {
        FileItem(url: URL(fileURLWithPath: "/fake/\(name)"), name: name, size: size,
                 modificationDate: nil, isDirectory: false, tags: tags)
    }

    private let red = FinderTag(name: "Red", color: .red)

    func testANewTagRedrawsThatRowOnly() {
        let shown = [item("a"), item("b"), item("c")]
        let now = [item("a"), item("b", tags: [red]), item("c")]

        XCTAssertEqual(ListRedraw.from(shown, to: now), .rows([1]))
    }

    func testANewSizeRedrawsThatRow() {
        XCTAssertEqual(ListRedraw.from([item("a", size: 1)], to: [item("a", size: 2)]), .rows([0]))
    }

    func testAnUnchangedListingRedrawsNothing() {
        let rows = [item("a"), item("b", tags: [red])]

        XCTAssertEqual(ListRedraw.from(rows, to: rows), .nothing)
        XCTAssertEqual(ListRedraw.from([], to: []), .nothing)
    }

    func testOtherFilesOrAnotherOrderRedrawEverything() {
        let shown = [item("a"), item("b")]

        XCTAssertEqual(ListRedraw.from(shown, to: [item("a"), item("b"), item("c")]), .everything)
        XCTAssertEqual(ListRedraw.from(shown, to: [item("a")]), .everything)
        XCTAssertEqual(ListRedraw.from(shown, to: [item("b"), item("a")]), .everything)
        XCTAssertEqual(ListRedraw.from([], to: shown), .everything)
    }
}
