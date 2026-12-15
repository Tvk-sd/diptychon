import XCTest
@testable import Diptychon

/// Tests `SetTagsOperation` apply/revert against real files — the undoable
/// set/remove that backs the tag picker (AC2, ADR 0004).
final class SetTagsOperationTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("dipt-tagop-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { [dir] in try? FileManager.default.removeItem(at: dir!) }
    }

    private func makeFile(_ name: String, tags: [FinderTag] = []) throws -> URL {
        let url = dir.appendingPathComponent(name)
        FileManager.default.createFile(atPath: url.path, contents: Data())
        if !tags.isEmpty { try FinderTag.write(tags, to: url) }
        return url
    }

    func testApplyThenRevertRestoresPriorTags() async throws {
        let red = FinderTag(name: "Red", color: .red)
        let blue = FinderTag(name: "Blue", color: .blue)

        let a = try makeFile("a.txt")               // starts untagged
        let b = try makeFile("b.txt", tags: [blue]) // starts with Blue

        let op = SetTagsOperation(urls: [a, b], toggling: red)
        try await op.apply { _ in }

        XCTAssertEqual(FinderTag.read(from: a), [red])
        XCTAssertEqual(Set(FinderTag.read(from: b)), [red, blue])

        try await op.revert()

        XCTAssertEqual(FinderTag.read(from: a), [], "revert restores untagged")
        XCTAssertEqual(FinderTag.read(from: b), [blue], "revert restores the prior tag set")
    }

    /// Issue 103, finding 11. The list can be behind the disk: it never reads the tags
    /// of Desktop, Documents and Downloads, and it misses a tag added in Finder since.
    func testAddingATagKeepsTagsTheListNeverSaw() async throws {
        let red = FinderTag(name: "Red", color: .red)
        let blue = FinderTag(name: "Blue", color: .blue)
        let file = try makeFile("a.txt", tags: [blue])

        let op = SetTagsOperation(urls: [file], toggling: red)
        try await op.apply { _ in }

        XCTAssertEqual(Set(FinderTag.read(from: file)), [red, blue], "Blue was on disk and stays")

        try await op.revert()
        XCTAssertEqual(FinderTag.read(from: file), [blue])
    }

    func testRemovingATagLeavesTheOthers() async throws {
        let red = FinderTag(name: "Red", color: .red)
        let blue = FinderTag(name: "Blue", color: .blue)
        let file = try makeFile("a.txt", tags: [red, blue])

        try await SetTagsOperation(urls: [file], toggling: red).apply { _ in }

        XCTAssertEqual(FinderTag.read(from: file), [blue])
    }

    func testUndoTakesBackOnlyItsOwnTag() async throws {
        let red = FinderTag(name: "Red", color: .red)
        let blue = FinderTag(name: "Blue", color: .blue)
        let green = FinderTag(name: "Green", color: .green)
        let file = try makeFile("a.txt", tags: [blue])
        let op = SetTagsOperation(urls: [file], toggling: red)
        try await op.apply { _ in }
        try FinderTag.write([blue, red, green], to: file) // Finder adds Green afterwards

        try await op.revert()

        XCTAssertEqual(Set(FinderTag.read(from: file)), [blue, green], "undo removes Red and nothing else")
    }
}
