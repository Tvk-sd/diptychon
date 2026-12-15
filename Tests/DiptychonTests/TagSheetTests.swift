import XCTest
@testable import Diptychon

/// The tag sheet works from the tags on disk. The list can be behind the disk: it
/// never reads the tags of the Desktop, Documents and Downloads rows (issue 77), and
/// it does not see a tag that another app added since. A row in that state is made
/// here by tagging the file after the list has loaded.
@MainActor
final class TagSheetTests: XCTestCase {
    private let fm = FileManager.default
    private let red = FinderTag(name: "Red", color: .red)
    private var dir: URL!
    private var file: URL!
    private var model: WorkspaceModel!

    override func setUp() async throws {
        dir = fm.temporaryDirectory.appendingPathComponent("dipt-tagsheet-\(UUID().uuidString)").resolvingSymlinksInPath()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        file = dir.appendingPathComponent("a.txt")
        try Data("x".utf8).write(to: file)

        model = WorkspaceModel()
        XCTAssertTrue(model.activeModel.navigateIfPath(dir.path))
        let listed = await eventually { self.model.activeModel.visibleItems.contains { $0.url.lastPathComponent == "a.txt" } }
        XCTAssertTrue(listed, "the panel lists the test folder")
        model.activeModel.selection = Set(model.activeModel.visibleItems.map(\.id))

        try FinderTag.write([red], to: file)
        XCTAssertEqual(model.activeModel.selectedItems.first?.tags, [], "the list has not seen the tag")
    }

    override func tearDown() async throws {
        try? fm.removeItem(at: dir)
    }

    private func eventually(_ condition: @escaping () -> Bool) async -> Bool {
        for _ in 0..<400 {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return condition()
    }

    func testToggleRemovesATagTheListNeverSaw() async throws {
        model.perform(.showTags)
        await model.loadTagsOnDisk()
        let settled = expectation(description: "tag toggle settled")
        let refresh = model.coordinator.onOperationSettled
        model.coordinator.onOperationSettled = { refresh(); settled.fulfill() }

        model.toggleTag(red)
        await fulfillment(of: [settled], timeout: 10)

        XCTAssertEqual(FinderTag.read(from: file), [], "Red was on the file, so the toggle takes it off")
    }

    func testSheetShowsTheTagsOnDiskAndFollowsAToggle() async throws {
        let item = try XCTUnwrap(model.activeModel.selectedItems.first)
        model.perform(.showTags)

        await model.loadTagsOnDisk()
        XCTAssertEqual(model.sheetTags(for: item), [red], "the sheet shows what is on the file")

        model.toggleTag(red)
        let followed = await eventually { self.model.sheetTags(for: item).isEmpty }
        XCTAssertTrue(followed, "after the toggle the sheet shows the tag as off")
    }

    /// Desktop and Documents carry "everyone deny writeextattr" on a Mac where iCloud
    /// Drive managed them. The same rule on a temp folder gives the same refusal.
    func testAFolderThatDeniesTagsSaysSoWhereTheSheetShowsIt() async throws {
        let locked = dir.appendingPathComponent("Locked")
        try fm.createDirectory(at: locked, withIntermediateDirectories: false)
        let chmod = try Process.run(URL(fileURLWithPath: "/bin/chmod"), arguments: ["+a", "everyone deny writeextattr", locked.path])
        chmod.waitUntilExit()
        XCTAssertEqual(chmod.terminationStatus, 0)
        let listed = await eventually { self.model.activeModel.visibleItems.contains { $0.url.lastPathComponent == "Locked" } }
        XCTAssertTrue(listed)
        model.activeModel.selection = Set(model.activeModel.visibleItems.filter { $0.url.lastPathComponent == "Locked" }.map(\.id))
        model.perform(.showTags)
        await model.loadTagsOnDisk()

        let settled = expectation(description: "tag toggle settled")
        let refresh = model.coordinator.onOperationSettled
        model.coordinator.onOperationSettled = { refresh(); settled.fulfill() }
        model.toggleTag(red)
        await fulfillment(of: [settled], timeout: 10)

        XCTAssertEqual(FinderTag.read(from: locked), [])
        let problem = try XCTUnwrap(model.tagProblem, "the sheet shows this line")
        XCTAssertTrue(problem.contains("macOS doesn’t allow") && problem.contains("Locked"), "got: \(problem)")
        XCTAssertFalse(model.coordinator.canUndo, "nothing was changed")

        try await Task.sleep(nanoseconds: 100_000_000)
        model.presentedSheet = nil
        model.perform(.showTags)
        XCTAssertNil(model.tagProblem, "a sheet that is opened again starts clean")
    }

    /// The list reads the tags of a protected folder (Desktop, Documents, Downloads)
    /// only when that cannot raise the macOS consent dialog at launch. Opening the tag
    /// sheet on the folder is the moment macOS asks, so after it the list shows the dot.
    func testListShowsTheTagOfAProtectedFolderOnceTheSheetHasAskedForIt() async throws {
        let suite = "dipt-tagsheet-\(UUID().uuidString)"
        let saved = (LocalDirectorySource.consentStore, LocalDirectorySource.hasFullDiskAccess, LocalDirectorySource.tccProtectedFolders)
        LocalDirectorySource.consentStore = try XCTUnwrap(UserDefaults(suiteName: suite))
        LocalDirectorySource.hasFullDiskAccess = { false }
        defer {
            (LocalDirectorySource.consentStore, LocalDirectorySource.hasFullDiskAccess, LocalDirectorySource.tccProtectedFolders) = saved
            UserDefaults().removePersistentDomain(forName: suite)
        }
        let major = dir.appendingPathComponent("Major")
        try fm.createDirectory(at: major, withIntermediateDirectories: false)
        try FinderTag.write([red], to: major)
        LocalDirectorySource.tccProtectedFolders.insert(major.standardizedFileURL)
        func listed() -> FileItem? { model.activeModel.visibleItems.first { $0.url.lastPathComponent == "Major" } }

        model.activeModel.refresh()
        let appeared = await eventually { listed() != nil }
        XCTAssertTrue(appeared)
        XCTAssertEqual(listed()?.tags, [], "before the user asks, the list does not touch the folder's tags")

        model.activeModel.selection = Set([try XCTUnwrap(listed()).id])
        model.perform(.showTags)
        await model.loadTagsOnDisk()
        model.activeModel.refresh()

        let shown = await eventually { listed()?.tags == [self.red] }
        XCTAssertTrue(shown, "after the tag sheet has read them, the list shows the dot")
    }

    func testListShowsProtectedFolderTagsWithFullDiskAccess() async throws {
        let suite = "dipt-tagsheet-\(UUID().uuidString)"
        let saved = (LocalDirectorySource.consentStore, LocalDirectorySource.hasFullDiskAccess, LocalDirectorySource.tccProtectedFolders)
        LocalDirectorySource.consentStore = try XCTUnwrap(UserDefaults(suiteName: suite))
        LocalDirectorySource.hasFullDiskAccess = { true }
        defer {
            (LocalDirectorySource.consentStore, LocalDirectorySource.hasFullDiskAccess, LocalDirectorySource.tccProtectedFolders) = saved
            UserDefaults().removePersistentDomain(forName: suite)
        }
        let major = dir.appendingPathComponent("Major")
        try fm.createDirectory(at: major, withIntermediateDirectories: false)
        try FinderTag.write([red], to: major)
        LocalDirectorySource.tccProtectedFolders.insert(major.standardizedFileURL)

        model.activeModel.refresh()

        let shown = await eventually { self.model.activeModel.visibleItems.first { $0.url.lastPathComponent == "Major" }?.tags == [self.red] }
        XCTAssertTrue(shown, "with Full Disk Access macOS never asks, so the list reads the tag")
    }

    /// Seen live on 2026-12-02: with the macOS consent question for Downloads still
    /// open, a click on a tag started an Operation that waited on the question. The
    /// sheet looked alive and did nothing, and no other Operation could start.
    func testNoTagChangeStartsBeforeTheSheetHasReadTheTags() async throws {
        try FinderTag.write([], to: file)
        model.perform(.showTags)
        XCTAssertFalse(model.tagsLoaded)

        model.toggleTag(red)
        XCTAssertNil(model.coordinator.running, "nothing starts while the first read is still out")

        await model.loadTagsOnDisk()
        XCTAssertTrue(model.tagsLoaded)
        let settled = expectation(description: "tag toggle settled")
        let refresh = model.coordinator.onOperationSettled
        model.coordinator.onOperationSettled = { refresh(); settled.fulfill() }
        model.toggleTag(red)
        await fulfillment(of: [settled], timeout: 10)
        XCTAssertEqual(FinderTag.read(from: file), [red])
    }
}
