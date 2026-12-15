import Foundation

/// Move sources into a destination directory. Inverse moves them back to where
/// they came from.
final class MoveOperation: Operation {
    let sources: [URL]
    let destinationDirectory: URL
    let resolution: CollisionResolution
    private let journal = Journal()

    init(sources: [URL], destinationDirectory: URL, resolution: CollisionResolution) {
        self.sources = sources
        self.destinationDirectory = destinationDirectory
        self.resolution = resolution
    }

    var title: String {
        sources.count == 1 ? "Move “\(sources[0].lastPathComponent)”" : "Move \(sources.count) items"
    }

    func apply(progress: @escaping (Double) -> Void) async throws {
        let sources = self.sources, destDir = self.destinationDirectory, resolution = self.resolution
        let journal = self.journal
        try await runOffMainCancellable {
            let plan = try WritePlan(sources: sources, destinationDirectory: destDir,
                                     resolution: resolution, duplicatesInPlace: false)
            for (index, item) in plan.items.enumerated() {
                try Task.checkCancellation()
                if item.replacesExisting { try journal.trash(item.destination) }
                try journal.move(item.source, to: item.destination)
                progress(Double(index + 1) / Double(plan.items.count))
            }
            progress(1)
        }
    }

    func revert() async throws {
        let journal = self.journal
        try await Task.detached(priority: .userInitiated) { try journal.revert() }.value
    }
}

/// Move sources to the macOS Trash (never a hard delete). Inverse restores each
/// item from its Trash location back to where it was.
final class TrashOperation: Operation {
    let sources: [URL]
    private let journal = Journal()

    init(sources: [URL]) { self.sources = sources }

    var title: String {
        sources.count == 1 ? "Move “\(sources[0].lastPathComponent)” to Trash"
                           : "Move \(sources.count) items to Trash"
    }

    func apply(progress: @escaping (Double) -> Void) async throws {
        let sources = self.sources, journal = self.journal
        try await runOffMainCancellable {
            let total = max(sources.count, 1)
            for (index, src) in sources.enumerated() {
                try Task.checkCancellation()
                try journal.trash(src)
                progress(Double(index + 1) / Double(total))
            }
        }
    }

    func revert() async throws {
        let journal = self.journal
        try await Task.detached(priority: .userInitiated) { try journal.revert() }.value
    }
}

/// Rename a batch of files (all in one directory) in a single undoable step.
/// Applies in two phases — every item to a unique temp name, then to its final
/// name — so an intra-batch swap (A→B while B→C) never collides mid-flight.
final class RenameOperation: Operation {
    /// (from, to) pairs; `from`/`to` are full URLs in the same directory.
    let renames: [(from: URL, to: URL)]

    init(renames: [(from: URL, to: URL)]) { self.renames = renames }

    var title: String {
        renames.count == 1 ? "Rename “\(renames[0].from.lastPathComponent)”"
                           : "Rename \(renames.count) items"
    }

    /// `run` is all or nothing in both directions, so the batch is either applied
    /// or not. The coordinator calls `revert` after a failed or cancelled `apply`
    /// too; without this, that second pass would rename files that are already back.
    private var isApplied = false

    func apply(progress: @escaping (Double) -> Void) async throws {
        let pairs = renames
        try await runOffMainCancellable {
            try Self.run(pairs, progress: progress)
        }
        isApplied = true
    }

    func revert() async throws {
        guard isApplied else { return }
        let pairs = renames.map { (from: $0.to, to: $0.from) }
        try await Task.detached(priority: .userInitiated) {
            try Self.run(pairs, progress: { _ in })
        }.value
        isApplied = false
    }

    /// Two-phase batch move: from → temp → to. A mid-flight failure (name now
    /// occupied, file gone, volume error) unwinds every move already made, so the
    /// batch applies fully or not at all, and the thrown error reports the failure
    /// honestly. If the unwind itself fails for an item, the error names where that
    /// item is now.
    private static func run(_ pairs: [(from: URL, to: URL)], progress: @escaping (Double) -> Void) throws {
        let fm = FileManager.default
        var temps: [(temp: URL, from: URL, to: URL)] = []
        var finished = 0
        do {
            for (i, pair) in pairs.enumerated() {
                try Task.checkCancellation()
                let temp = pair.from.deletingLastPathComponent()
                    .appendingPathComponent(".diptychon-rename-\(UUID().uuidString)")
                try fm.moveItem(at: pair.from, to: temp)
                temps.append((temp: temp, from: pair.from, to: pair.to))
                progress(Double(i + 1) / Double(max(pairs.count, 1)) * 0.5)
            }
            for (i, t) in temps.enumerated() {
                try Task.checkCancellation()
                try fm.moveItem(at: t.temp, to: t.to)
                finished = i + 1
                progress(0.5 + Double(i + 1) / Double(max(temps.count, 1)) * 0.5)
            }
        } catch {
            // An item that cannot be moved back sits under a hidden temp name or under
            // its new name. Nothing else records where, so the error has to say it.
            var stranded: OperationError?
            for (i, t) in temps.enumerated() {
                let now = i < finished ? t.to : t.temp
                do {
                    try fm.moveItem(at: now, to: t.from)
                } catch {
                    stranded = stranded ?? .stranded(original: t.from, now: now)
                }
            }
            throw stranded ?? error
        }
    }
}

/// Create a new empty folder or file in a directory, under a unique
/// "untitled …" name. Inverse removes what was created while it is still empty.
final class CreateOperation: Operation {
    enum Kind { case folder, file }

    let directory: URL
    let kind: Kind
    private let journal = Journal()

    init(directory: URL, kind: Kind) {
        self.directory = directory
        self.kind = kind
    }

    var title: String { kind == .folder ? "New Folder" : "New File" }

    func apply(progress: @escaping (Double) -> Void) async throws {
        let directory = self.directory, kind = self.kind, journal = self.journal
        try await Task.detached(priority: .userInitiated) {
            var url = directory.appendingPathComponent(kind == .folder ? "untitled folder" : "untitled file")
            if itemExists(at: url) { url = WritePlan.uniqueDestination(for: url) }
            switch kind {
            case .folder: try journal.createFolder(at: url)
            case .file: try journal.createFile(at: url)
            }
            progress(1.0)
        }.value
    }

    func revert() async throws {
        let journal = self.journal
        try await Task.detached(priority: .userInitiated) { try journal.revert() }.value
    }
}
