import XCTest
@testable import Diptychon

/// Issue 103, findings 8 to 10. A rename changes the name of one item in the folder
/// it is in. It never moves the item, and it never drops a file extension that the
/// list was hiding.
@MainActor
final class RenameSafetyTests: XCTestCase {
    private let fm = FileManager.default
    private var root: URL!
    private var model: WorkspaceModel!

    override func setUp() async throws {
        root = fm.temporaryDirectory.appendingPathComponent("dipt-rename-\(UUID().uuidString)").resolvingSymlinksInPath()
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        model = WorkspaceModel()
    }

    override func tearDown() async throws {
        try? fm.removeItem(at: root)
    }

    private func exists(_ relative: String) -> Bool { fm.fileExists(atPath: root.appendingPathComponent(relative).path) }

    /// A row as the list shows it: `shown` is what the Name column prints.
    private func row(_ relative: String, shown: String) throws -> FileItem {
        let url = root.appendingPathComponent(relative)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: url)
        return FileItem(url: url, name: shown, size: 1, modificationDate: nil, isDirectory: false)
    }

    private func settle(_ body: () -> Bool) async -> Bool {
        let refresh = model.coordinator.onOperationSettled
        let settled = XCTestExpectation(description: "rename settled")
        model.coordinator.onOperationSettled = { refresh(); settled.fulfill() }
        let started = body()
        if started { await fulfillment(of: [settled], timeout: 10) }
        model.coordinator.onOperationSettled = refresh
        return started
    }

    func testInlineRenameKeepsAHiddenExtension() async throws {
        let invoice = try row("Invoice.pdf", shown: "Invoice")

        let started = await settle { model.renameInline(invoice, to: "Invoice 2024") }

        XCTAssertTrue(started)
        XCTAssertTrue(exists("Invoice 2024.pdf"), "the extension the list was hiding stays on the file")
        XCTAssertFalse(exists("Invoice 2024"))
    }

    func testInlineRenameTakesATypedExtensionAsIs() async throws {
        let invoice = try row("Invoice.pdf", shown: "Invoice")

        _ = await settle { model.renameInline(invoice, to: "Invoice 2024.pdf") }

        XCTAssertTrue(exists("Invoice 2024.pdf"))
        XCTAssertFalse(exists("Invoice 2024.pdf.pdf"))
    }

    func testInlineRenameWithAShownExtensionCanChangeIt() async throws {
        let note = try row("note.txt", shown: "note.txt")

        _ = await settle { model.renameInline(note, to: "note.md") }

        XCTAssertTrue(exists("note.md"))
    }

    func testInlineRenameRefusesAPathAsAName() async throws {
        let note = try row("inbox/note.txt", shown: "note.txt")
        try fm.createDirectory(at: root.appendingPathComponent("inbox/docs"), withIntermediateDirectories: true)

        for typed in ["docs/moved.txt", "../escaped.txt", "..", "."] {
            let started = await settle { model.renameInline(note, to: typed) }
            XCTAssertFalse(started, "“\(typed)” is a path, not a name")
        }

        XCTAssertTrue(exists("inbox/note.txt"), "the file never left its folder")
        XCTAssertFalse(exists("inbox/docs/moved.txt"))
        XCTAssertFalse(exists("escaped.txt"))
    }

    // MARK: - Batch rename (findings 8 and 19)

    func testBatchRenameKeepsEachFileInItsOwnFolder() async throws {
        let top = try row("a.jpg", shown: "a.jpg")
        let nested = try row("2024/trip/b.jpg", shown: "b.jpg")
        let request = WorkspaceModel.RenameRequest(items: [top, nested])

        _ = await settle { model.commitRename(request, newNames: ["x-a.jpg", "x-b.jpg"]); return true }

        XCTAssertTrue(exists("x-a.jpg"))
        XCTAssertTrue(exists("2024/trip/x-b.jpg"), "a search result is renamed where it is")
        XCTAssertFalse(exists("x-b.jpg"), "and not moved into the folder the panel shows")
    }

    func testBatchRenameStartsFromTheNameOnDisk() throws {
        let invoice = try row("Invoice.pdf", shown: "Invoice")

        let renames = RenamePlan.renames(items: [invoice], newNames: ["2024 Invoice.pdf"])

        XCTAssertEqual(renames.map(\.to.lastPathComponent), ["2024 Invoice.pdf"])
        XCTAssertTrue(RenamePlan.renames(items: [invoice], newNames: ["Invoice.pdf"]).isEmpty,
                      "the name on disk is unchanged, whatever the list shows")
    }

    func testBatchRenameFlagsPathsAndPerFolderCollisions() throws {
        let top = try row("a.txt", shown: "a.txt")
        let nested = try row("sub/b.txt", shown: "b.txt")
        _ = try row("sub/taken.txt", shown: "taken.txt")

        XCTAssertEqual(renameProblemIndices(items: [top, nested], newNames: ["ok.txt", "x/y.txt"]), [1],
                       "a path is not a name")
        XCTAssertEqual(renameProblemIndices(items: [top, nested], newNames: ["taken.txt", "taken.txt"]), [1],
                       "taken.txt is free beside a.txt and taken beside b.txt")
    }

    // MARK: - Duplicate (finding 12)

    func testDuplicateLandsBesideEachSource() async throws {
        let top = try row("a.txt", shown: "a.txt")
        let nested = try row("sub/b.txt", shown: "b.txt")

        _ = await settle { model.coordinator.run(CopyOperation(duplicating: [top.url, nested.url])) }

        XCTAssertTrue(exists("a 2.txt"))
        XCTAssertTrue(exists("sub/b 2.txt"), "the duplicate stays in the folder of its source")
        XCTAssertFalse(exists("b 2.txt"))
    }

    // MARK: - Keys while a sheet is open (finding 20)

    func testNoHotkeyReachesThePanelsWhileASheetIsOpen() throws {
        let undo = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: 0,
            context: nil, characters: "z", charactersIgnoringModifiers: "z", isARepeat: false, keyCode: 6))

        XCTAssertTrue(model.handleKeyDown(undo), "with nothing open, ⌘Z belongs to the workspace")

        model.presentedSheet = .goToFolder
        XCTAssertFalse(model.handleKeyDown(undo), "with a sheet open, the key belongs to the sheet")
        XCTAssertFalse(model.canPerform(.trash), "and the menu bar cannot act behind it either")

        // The tag sheet stays open while you toggle, so ⌘Z there takes a toggle back.
        model.presentedSheet = .tags
        XCTAssertTrue(model.handleKeyDown(undo))
        XCTAssertFalse(model.canPerform(.trash))
    }
}
