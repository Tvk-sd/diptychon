import XCTest
@testable import Diptychon

/// Issue 103 and ADR 0013. No Operation may destroy a file for good, and none may
/// fail in silence. Every test drives the real Operations through the coordinator
/// against a temp folder and reads the result back from disk.
@MainActor
final class DataSafetyTests: XCTestCase {
    private let fm = FileManager.default
    private var root: URL!
    private var trash: URL!
    private var coordinator: OperationCoordinator!
    private var toasts: [String] = []
    private let realTrash = SystemTrash.move

    override func setUp() async throws {
        let base = fm.temporaryDirectory.appendingPathComponent("dipt-safety-\(UUID().uuidString)").resolvingSymlinksInPath()
        root = base.appendingPathComponent("disk")
        trash = base.appendingPathComponent("Trash")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        try fm.createDirectory(at: trash, withIntermediateDirectories: true)
        // A Trash these tests can look into, with the two habits of the real one that
        // matter here: it keeps the name, and it picks another when the name is taken.
        SystemTrash.move = { [fm, trash] url in
            var place = trash!.appendingPathComponent(url.lastPathComponent)
            if itemExists(at: place) { place = WritePlan.uniqueDestination(for: place) }
            try fm.moveItem(at: url, to: place)
            return place
        }
        coordinator = OperationCoordinator()
        toasts = []
        coordinator.onToast = { [weak self] text, _ in self?.toasts.append(text) }
    }

    override func tearDown() async throws {
        SystemTrash.move = realTrash
        _ = try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url("locked").path)
        try? fm.removeItem(at: root.deletingLastPathComponent())
    }

    // MARK: - Helpers

    private func url(_ relative: String) -> URL { root.appendingPathComponent(relative) }

    @discardableResult
    private func put(_ relative: String, _ text: String) throws -> URL {
        let file = url(relative)
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
        return file
    }

    @discardableResult
    private func folder(_ relative: String) throws -> URL {
        let dir = url(relative)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func text(_ relative: String) -> String? { try? String(contentsOf: url(relative), encoding: .utf8) }
    private func exists(_ relative: String) -> Bool { itemExists(at: url(relative)) }
    private func entries(_ relative: String) throws -> Set<String> { Set(try fm.contentsOfDirectory(atPath: url(relative).path)) }

    private func inTrash(_ name: String) -> URL { trash.appendingPathComponent(name) }
    private func textInTrash(_ name: String) -> String? { try? String(contentsOf: inTrash(name), encoding: .utf8) }
    private func trashTexts() throws -> [String] {
        try fm.contentsOfDirectory(at: trash, includingPropertiesForKeys: nil)
            .compactMap { try? String(contentsOf: $0, encoding: .utf8) }
    }

    private func settle(_ body: () -> Void) async {
        let settled = expectation(description: "operation settled")
        coordinator.onOperationSettled = { settled.fulfill() }
        body()
        await fulfillment(of: [settled], timeout: 10)
        coordinator.onOperationSettled = {}
    }

    private func run(_ op: Diptychon.Operation) async { await settle { coordinator.run(op) } }
    private func undo() async { await settle { coordinator.undo() } }
    private func redo() async { await settle { coordinator.redo() } }

    private var saidItFailed: Bool { toasts.contains { $0.contains("failed") || $0.contains("Couldn’t") } }

    // MARK: - Replace is undoable

    func testOverwritingMoveCanBeUndoneAndRedone() async throws {
        let source = try put("a/x.txt", "new")
        try put("b/x.txt", "old")

        await run(MoveOperation(sources: [source], destinationDirectory: url("b"), resolution: .overwrite))
        XCTAssertEqual(text("b/x.txt"), "new", "the move replaced the file")

        await undo()
        XCTAssertEqual(text("a/x.txt"), "new", "undo puts the moved file back")
        XCTAssertEqual(text("b/x.txt"), "old", "undo brings the replaced file back")

        await redo()
        XCTAssertEqual(text("b/x.txt"), "new", "redo must not destroy the file it moves")
        XCTAssertFalse(exists("a/x.txt"))

        await undo()
        XCTAssertEqual(text("a/x.txt"), "new", "a redone step can be undone again")
        XCTAssertEqual(text("b/x.txt"), "old")
    }

    func testOverwritingCopyCanBeUndone() async throws {
        let source = try put("a/x.txt", "new")
        try put("b/x.txt", "old")

        await run(CopyOperation(sources: [source], destinationDirectory: url("b"), resolution: .overwrite))
        XCTAssertEqual(text("b/x.txt"), "new")

        await undo()
        XCTAssertEqual(text("b/x.txt"), "old", "undo brings the replaced file back")
        XCTAssertEqual(text("a/x.txt"), "new")
    }

    func testReplacedFolderComesBackOnUndo() async throws {
        try put("src/Photos/new1.jpg", "n")
        try put("dst/Photos/old1.jpg", "o1")
        try put("dst/Photos/old2.jpg", "o2")

        await run(CopyOperation(sources: [url("src/Photos")], destinationDirectory: url("dst"), resolution: .overwrite))
        XCTAssertTrue(exists("dst/Photos/new1.jpg"))

        await undo()
        XCTAssertEqual(text("dst/Photos/old1.jpg"), "o1", "the replaced folder is recoverable with ⌘Z")
        XCTAssertEqual(text("dst/Photos/old2.jpg"), "o2")
        XCTAssertFalse(exists("dst/Photos/new1.jpg"))
    }

    /// Stops the copy after its first file, from inside the copy, so the cancel lands
    /// at a known point and travels the coordinator's own cancel-and-take-back path.
    private final class CancelsAfterFirstFile: Diptychon.Operation {
        let inner: CopyOperation
        init(_ inner: CopyOperation) { self.inner = inner }
        var title: String { inner.title }
        func apply(progress: @escaping (Double) -> Void) async throws {
            try await inner.apply { fraction in
                if fraction > 0 { withUnsafeCurrentTask { $0?.cancel() } }
                progress(fraction)
            }
        }
        func revert() async throws { try await inner.revert() }
    }

    func testCancelledOverwriteLeavesTheOriginalsInPlace() async throws {
        var sources: [URL] = []
        for index in 0..<4 {
            sources.append(try put("a/f\(index).txt", "new"))
            try put("b/f\(index).txt", "old")
        }

        await run(CancelsAfterFirstFile(CopyOperation(sources: sources, destinationDirectory: url("b"), resolution: .overwrite)))

        for index in 0..<4 {
            XCTAssertEqual(text("b/f\(index).txt"), "old", "a cancelled overwrite puts every original back")
        }
        XCTAssertEqual(try trashTexts(), ["new"], "the one file that was copied before the cancel is in the Trash")
        XCTAssertFalse(coordinator.canUndo, "a cancelled copy leaves nothing to undo")
    }

    // MARK: - A copy that is taken back goes to the Trash, never away

    func testUndoOfCopySendsTheCopyToTheTrash() async throws {
        let source = try put("a/report.txt", "v1")
        try folder("b")
        await run(CopyOperation(sources: [source], destinationDirectory: url("b"), resolution: .rename))

        await undo()

        XCTAssertEqual(try entries("b"), [], "undo takes the copy out of the folder")
        XCTAssertEqual(textInTrash("report.txt"), "v1")
    }

    /// The case that rules out removing an "untouched" copy: by the time of the undo
    /// the original can be gone, and then the copy is the only one left.
    func testUndoOfCopyNeverRemovesTheOnlyCopy() async throws {
        let source = try put("card/photo.txt", "the only picture")
        try folder("b")
        await run(CopyOperation(sources: [source], destinationDirectory: url("b"), resolution: .rename))
        try fm.removeItem(at: source)

        await undo()

        XCTAssertEqual(textInTrash("photo.txt"), "the only picture")
    }

    func testUndoOfCopyKeepsAnEditOfTheCopy() async throws {
        let source = try put("a/draft.txt", "v1")
        try folder("b")
        await run(CopyOperation(sources: [source], destinationDirectory: url("b"), resolution: .rename))
        try put("b/draft.txt", "v2, edited after the copy")

        await undo()

        XCTAssertEqual(textInTrash("draft.txt"), "v2, edited after the copy")
    }

    func testUndoOfAManyFileCopyLeavesOneItemInTheTrash() async throws {
        let sources = [try put("a/p.txt", "p"), try put("a/q.txt", "q"), try put("a/r.txt", "r")]
        try folder("b")
        await run(CopyOperation(sources: sources, destinationDirectory: url("b"), resolution: .rename))

        await undo()

        XCTAssertEqual(try entries("b"), [], "nothing stays behind in the folder")
        XCTAssertEqual(Set(try fm.contentsOfDirectory(atPath: inTrash("p.txt and 2 more").path)), ["p.txt", "q.txt", "r.txt"],
                       "the three copies reach the Trash as one folder")
        XCTAssertFalse(itemExists(at: inTrash("p.txt")), "and not as three loose files")
    }

    // MARK: - Replace refuses to trash what it is about to copy or move

    func testCopyNeverReplacesTheFolderThatHoldsItsSource() async throws {
        try put("Code/MyApp/MyApp/f.txt", "inner")
        try put("Code/MyApp/other.txt", "sibling")

        await run(CopyOperation(sources: [url("Code/MyApp/MyApp")], destinationDirectory: url("Code"), resolution: .overwrite))

        XCTAssertEqual(text("Code/MyApp/other.txt"), "sibling", "the folder that holds the source survives")
        XCTAssertEqual(text("Code/MyApp/MyApp/f.txt"), "inner")
        XCTAssertTrue(saidItFailed, "the user is told, got: \(toasts)")
    }

    func testMoveNeverReplacesTheFolderThatHoldsItsSource() async throws {
        try put("Code/MyApp/MyApp/f.txt", "inner")
        try put("Code/MyApp/other.txt", "sibling")

        await run(MoveOperation(sources: [url("Code/MyApp/MyApp")], destinationDirectory: url("Code"), resolution: .overwrite))

        XCTAssertEqual(text("Code/MyApp/other.txt"), "sibling")
        XCTAssertEqual(text("Code/MyApp/MyApp/f.txt"), "inner")
        XCTAssertTrue(saidItFailed, "the user is told, got: \(toasts)")
    }

    func testReplaceRefusesToTrashAFolderThatHoldsAnotherSource() async throws {
        try put("a/D/f.txt", "from a")
        try put("b/D/f.txt", "from b")

        await run(MoveOperation(sources: [url("a/D"), url("b/D/f.txt")], destinationDirectory: url("b"), resolution: .overwrite))

        XCTAssertEqual(text("b/D/f.txt"), "from b", "b/D holds the second source, so it is not replaced")
        XCTAssertEqual(text("a/D/f.txt"), "from a")
        XCTAssertFalse(exists("b/f.txt"))
        XCTAssertTrue(saidItFailed, "the user is told, got: \(toasts)")
    }

    func testMoveOntoItselfThroughASymlinkedFolderKeepsTheFile() async throws {
        try put("real/x.txt", "keep me")
        try fm.createSymbolicLink(at: url("alias"), withDestinationURL: url("real"))

        await run(MoveOperation(sources: [url("alias/x.txt")], destinationDirectory: url("real"), resolution: .overwrite))

        XCTAssertEqual(text("real/x.txt"), "keep me", "source and destination are one file")
        XCTAssertTrue(toasts.isEmpty, "nothing to do is not a failure, got: \(toasts)")
        XCTAssertFalse(itemExists(at: inTrash("x.txt")), "and nothing was sent to the Trash")
    }

    func testMoveOntoItselfUnderAnotherSpellingKeepsTheFile() async throws {
        try put("real/x.txt", "keep me")
        try XCTSkipUnless(exists("REAL/x.txt"), "this volume is case-sensitive")

        await run(MoveOperation(sources: [url("REAL/x.txt")], destinationDirectory: url("real"), resolution: .overwrite))

        XCTAssertEqual(text("real/x.txt"), "keep me", "source and destination are one file")
        XCTAssertTrue(toasts.isEmpty, "nothing to do is not a failure, got: \(toasts)")
    }

    /// A URL from `FileManager` is a bridged `NSURL`, whose parent of "/" is "/..".
    /// A walk up the tree that waits for the path to stop changing never ends on one.
    func testInsideCheckEndsOnAURLFromFileManager() throws {
        let unrelated = try folder("elsewhere")

        XCTAssertFalse(isInside(fm.temporaryDirectory, folder: unrelated))
        XCTAssertTrue(isInside(try folder("elsewhere/deep/er"), folder: unrelated))
    }

    func testFolderCannotBeMovedIntoItself() async throws {
        try put("A/f.txt", "f")
        try folder("A/sub")

        await run(MoveOperation(sources: [url("A")], destinationDirectory: url("A/sub"), resolution: .rename))

        XCTAssertEqual(text("A/f.txt"), "f")
        XCTAssertTrue(saidItFailed, "the user is told, got: \(toasts)")
    }

    func testSameNamedSourcesBothArrive() async throws {
        let first = try put("a/notes.txt", "A")
        let second = try put("b/notes.txt", "B")
        try put("dest/notes.txt", "old")

        await run(MoveOperation(sources: [first, second], destinationDirectory: url("dest"), resolution: .overwrite))

        let arrived = try fm.contentsOfDirectory(at: url("dest"), includingPropertiesForKeys: nil)
            .compactMap { try? String(contentsOf: $0, encoding: .utf8) }
        XCTAssertEqual(Set(arrived), ["A", "B"], "neither source may replace the other")

        await undo()
        XCTAssertEqual(text("a/notes.txt"), "A")
        XCTAssertEqual(text("b/notes.txt"), "B")
        XCTAssertEqual(text("dest/notes.txt"), "old")
    }

    // MARK: - Undo of New Folder

    func testUndoOfNewFolderRefusesOnceTheFolderHoldsSomething() async throws {
        let parent = try folder("s5")
        await run(CreateOperation(directory: parent, kind: .folder))
        try put("s5/untitled folder/thesis.txt", "work")

        await undo()

        XCTAssertEqual(text("s5/untitled folder/thesis.txt"), "work", "undo must not take the user's file with it")
        XCTAssertTrue(saidItFailed, "the user is told, got: \(toasts)")
        XCTAssertTrue(coordinator.canUndo, "the folder is still there, so the step stays undoable")
    }

    func testUndoOfNewFolderRemovesAnEmptyFolder() async throws {
        let parent = try folder("s5")
        await run(CreateOperation(directory: parent, kind: .folder))

        await undo()

        XCTAssertFalse(exists("s5/untitled folder"))
    }

    /// Finder drops a `.DS_Store` into every folder it shows. That is not content.
    func testUndoOfNewFolderIgnoresFinderBookkeeping() async throws {
        let parent = try folder("s5")
        await run(CreateOperation(directory: parent, kind: .folder))
        try put("s5/untitled folder/.DS_Store", "finder")

        await undo()

        XCTAssertFalse(exists("s5/untitled folder"))
    }

    // MARK: - A failure changes nothing and says so

    func testFailedCopyChangesNothingAndSaysSo() async throws {
        let sources = [try put("a/1.txt", "1"), url("a/2.txt"), try put("a/3.txt", "3")]
        try folder("b")

        await run(CopyOperation(sources: sources, destinationDirectory: url("b"), resolution: .rename))

        XCTAssertEqual(try entries("b"), [], "a copy that fails half-way leaves nothing behind")
        XCTAssertTrue(saidItFailed, "the user is told, got: \(toasts)")
        XCTAssertFalse(coordinator.canUndo, "nothing was changed, so there is nothing to undo")
    }

    func testFailedMovePutsEverythingBack() async throws {
        let sources = [try put("a/1.txt", "1"), url("a/2.txt"), try put("a/3.txt", "3")]
        try folder("b")

        await run(MoveOperation(sources: sources, destinationDirectory: url("b"), resolution: .rename))

        XCTAssertEqual(text("a/1.txt"), "1", "a move that fails half-way puts the moved files back")
        XCTAssertEqual(try entries("b"), [])
        XCTAssertTrue(saidItFailed, "the user is told, got: \(toasts)")
    }

    func testFailedRenameChangesNothingAndLeavesNoUndoEntry() async throws {
        let one = try put("r/one.txt", "1"), two = try put("r/two.txt", "2")
        try put("r/blocker.txt", "b")

        await run(RenameOperation(renames: [(from: one, to: url("r/renamed-one.txt")), (from: two, to: url("r/blocker.txt"))]))

        XCTAssertEqual(try entries("r"), ["one.txt", "two.txt", "blocker.txt"])
        XCTAssertEqual(text("r/blocker.txt"), "b")
        XCTAssertTrue(saidItFailed, "the user is told, got: \(toasts)")
        XCTAssertFalse(coordinator.canUndo, "nothing was renamed, so there is nothing to undo")
    }

    func testNewFileInAnUnwritableFolderFails() async throws {
        let locked = try folder("locked")
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locked.path)

        await run(CreateOperation(directory: locked, kind: .file))

        XCTAssertTrue(saidItFailed, "the user is told, got: \(toasts)")
        XCTAssertFalse(coordinator.canUndo, "no file was made, so there is nothing to undo")
    }

    func testBrokenSymlinkAtTheDestinationIsACollision() async throws {
        let source = try put("a/x.txt", "x")
        try folder("b")
        try fm.createSymbolicLink(at: url("b/x.txt"), withDestinationURL: url("nowhere"))

        XCTAssertEqual(detectCollisions(sources: [source], destinationDirectory: url("b")), [source])

        await run(CopyOperation(sources: [source], destinationDirectory: url("b"), resolution: .rename))
        XCTAssertEqual(text("b/x 2.txt"), "x", "the copy takes a free name next to the link")
    }

    // MARK: - Undo is honest, and one stuck step does not lock the rest

    func testUndoOfMoveSaysSoWhenTheOldPlaceIsTaken() async throws {
        let source = try put("a/x.txt", "mine")
        try folder("b")
        await run(MoveOperation(sources: [source], destinationDirectory: url("b"), resolution: .rename))
        try put("a/x.txt", "someone else's")

        await undo()

        XCTAssertEqual(text("a/x.txt"), "someone else's", "undo never replaces a file that took the old place")
        XCTAssertEqual(text("b/x.txt"), "mine")
        XCTAssertTrue(toasts.contains { $0.contains("Couldn’t undo") }, "no false \"Undone\", got: \(toasts)")
        XCTAssertTrue(coordinator.canUndo, "the move is still applied, so it stays undoable")
    }

    func testUndoOfTrashSaysSoWhenTheOldPlaceIsTaken() async throws {
        let source = try put("a/draft.txt", "mine")
        await run(TrashOperation(sources: [source]))
        try put("a/draft.txt", "someone else's")

        await undo()

        XCTAssertEqual(text("a/draft.txt"), "someone else's")
        XCTAssertTrue(toasts.contains { $0.contains("Couldn’t undo") }, "no false \"Undone\", got: \(toasts)")
        XCTAssertFalse(coordinator.canRedo, "a redo would trash the file that took the old place")
    }

    func testEmptiedTrashDoesNotLockOlderSteps() async throws {
        let parent = try folder("older")
        await run(CreateOperation(directory: parent, kind: .folder))
        let source = try put("a/gone.txt", "x")
        await run(TrashOperation(sources: [source]))
        try fm.removeItem(at: inTrash("gone.txt"))

        await undo()
        XCTAssertTrue(toasts.last?.contains("Couldn’t undo") == true, "first try: refused. got: \(toasts)")
        await undo()
        XCTAssertTrue(toasts.last?.contains("Skipped") == true, "second try: skipped, and said so. got: \(toasts)")
        await undo()

        XCTAssertFalse(exists("older/untitled folder"), "the step before the stuck one is reachable again")
    }

    /// The warning that offers the skip has to be the last thing that happened.
    func testASkipOnlyFollowsItsOwnWarning() async throws {
        let source = try put("a/gone.txt", "x")
        await run(TrashOperation(sources: [source]))
        try fm.removeItem(at: inTrash("gone.txt"))
        await undo()
        try folder("later")
        await run(CreateOperation(directory: url("later"), kind: .folder))
        await undo()

        await undo()

        XCTAssertTrue(toasts.last?.contains("Couldn’t undo") == true,
                      "other work came in between, so this is a first warning again. got: \(toasts)")
        XCTAssertTrue(coordinator.canUndo)
    }

    func testPutBackByHandCountsAsUndone() async throws {
        let source = try put("a/back.txt", "x")
        await run(TrashOperation(sources: [source]))
        try fm.moveItem(at: inTrash("back.txt"), to: source)

        await undo()

        XCTAssertEqual(text("a/back.txt"), "x")
        XCTAssertFalse(saidItFailed, "the file is where undo would put it, got: \(toasts)")
    }

    // MARK: - A dropped operation is reported

    func testSecondOperationWhileBusyIsReported() async throws {
        final class Blocked: Diptychon.Operation {
            let title = "Slow copy"
            var release: CheckedContinuation<Void, Never>?
            func apply(progress: @escaping (Double) -> Void) async throws {
                await withCheckedContinuation { release = $0 }
            }
            func revert() async throws {}
        }
        let slow = Blocked()
        let settled = expectation(description: "slow operation settled")
        coordinator.onOperationSettled = { settled.fulfill() }
        coordinator.run(slow)
        for _ in 0..<2_000 where slow.release == nil { try await Task.sleep(nanoseconds: 1_000_000) }
        XCTAssertNotNil(slow.release, "the slow operation is running")

        let parent = try folder("s14")
        XCTAssertFalse(coordinator.run(CreateOperation(directory: parent, kind: .folder)))

        XCTAssertFalse(toasts.isEmpty, "a dropped operation tells the user why nothing happened")
        slow.release?.resume()
        await fulfillment(of: [settled], timeout: 10)
        XCTAssertFalse(exists("s14/untitled folder"), "the dropped operation never ran")
    }
}
