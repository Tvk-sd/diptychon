import XCTest
import SwiftUI
@testable import Diptychon

/// The real table, in a window that is never shown. A file that gets a tag while it
/// is listed must show the dot on its row at once, not after the user has left the
/// folder and come back (Till, 2026-12-03).
@MainActor
final class ListRowRedrawTests: XCTestCase {
    @Observable
    final class Rows {
        var items: [FileItem]
        init(_ items: [FileItem]) { self.items = items }
    }

    private struct Host: View {
        let rows: Rows
        @State private var selection = Set<FileItem.ID>()
        @State private var sortOrder: [KeyPathComparator<FileItem>] = []

        var body: some View {
            NSTableViewFileList(items: rows.items, selection: $selection, sortOrder: $sortOrder,
                                onDrop: { _, _ in }, onPin: { _ in },
                                renameRequest: nil, onRename: { _, _ in false })
        }
    }

    private func item(_ name: String, tags: [FinderTag] = []) -> FileItem {
        FileItem(url: URL(fileURLWithPath: "/fake/\(name)"), name: name, size: 1,
                 modificationDate: nil, isDirectory: false, tags: tags)
    }

    private func first<V: NSView>(_ type: V.Type, in view: NSView) -> V? {
        if let hit = view as? V { return hit }
        for sub in view.subviews { if let hit = first(type, in: sub) { return hit } }
        return nil
    }

    private func settle(_ view: NSView) async {
        try? await Task.sleep(nanoseconds: 150_000_000)
        view.layoutSubtreeIfNeeded()
    }

    func testATagAddedToAListedFileShowsItsDotAtOnce() async throws {
        let red = FinderTag(name: "Red", color: .red)
        let rows = Rows([item("a.txt"), item("b.txt")])
        let host = NSHostingView(rootView: Host(rows: rows))
        let window = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 600, height: 300),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        await settle(host)
        let table = try XCTUnwrap(first(NSTableView.self, in: host))
        XCTAssertEqual(table.numberOfRows, 2)
        func dots(row: Int) throws -> Int {
            let cell = try XCTUnwrap(table.view(atColumn: 0, row: row, makeIfNecessary: true))
            return try XCTUnwrap(first(FinderTagDotsView.self, in: cell)).arrangedSubviews.count
        }
        XCTAssertEqual(try dots(row: 1), 0)
        table.selectRowIndexes([0], byExtendingSelection: false)

        rows.items = [item("a.txt"), item("b.txt", tags: [red])]
        await settle(host)

        XCTAssertEqual(try dots(row: 1), 1, "the row of the newly tagged file shows its dot")
        XCTAssertEqual(try dots(row: 0), 0)
        XCTAssertEqual(table.selectedRowIndexes, [0], "and the selection is as it was")
    }
}
