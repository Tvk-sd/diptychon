import Foundation

/// The MVP's only `PanelSource` (ADR 0003): the contents of one local directory.
struct LocalDirectorySource: PanelSource {
    let directory: URL
    /// Whether to include hidden (dot) files. Driven by the Panel's toggle.
    var includeHidden: Bool = false

    var title: String { directory.path }

    /// Resource keys we prefetch in a single batched call so that building rows
    /// needs no per-file `stat()` syscall. This is what keeps a ~50k-file folder
    /// scrolling smoothly (PRD §2): the cost is paid once, up front.
    private static let resourceKeys: [URLResourceKey] = [
        .nameKey,
        .localizedNameKey, // Finder-style display name (e.g. "Musik" for Music).
        .fileSizeKey,
        .contentModificationDateKey,
        .isDirectoryKey,
        .isHiddenKey, // batched; lets the list dim hidden rows when they're shown.
        .contentTypeKey, // batched UTType → the Kind column (issue 29).
    ]

    /// `resourceKeys` plus the tag names. Tags are xattr-backed, and reading
    /// xattrs on a TCC-protected folder *node* (~/Desktop et al.) is what makes
    /// macOS throw three permission dialogs at first launch (issue 77) — plain
    /// stat-based keys above never prompt. So tags are fetched per row, and for a
    /// row in `tccProtectedFolders` only under `mayReadTags(of:)`.
    private static let resourceKeysWithTags: [URLResourceKey] =
        resourceKeys + [.tagNamesKey]

    /// The user folders macOS gates behind a per-app TCC consent dialog.
    /// Listing their *parent* is free; touching their xattrs is not. So the tags of
    /// these rows are read only when that cannot raise the dialog at launch, see
    /// `mayReadTags(of:)`. A `var` so a test can treat a temp folder the same way.
    static var tccProtectedFolders: Set<URL> = {
        let fm = FileManager.default
        return Set(
            [FileManager.SearchPathDirectory.desktopDirectory, .documentDirectory, .downloadsDirectory]
                .compactMap { try? fm.url(for: $0, in: .userDomainMask, appropriateFor: nil, create: false) }
                .map { $0.standardizedFileURL }
        )
    }()

    /// Where the consented folders are remembered, and how Full Disk Access is
    /// asked. Both are seams for the tests.
    static var consentStore: UserDefaults = .standard
    static var hasFullDiskAccess: () -> Bool = { FullDiskAccess.isGranted }
    private static let consentedKey = "tagConsentedFolders"

    /// Called once the tag sheet has read the tags of `urls`. For a protected folder
    /// that read is where macOS puts its consent question, on the user's own action.
    /// From then on the question is answered, and listing may read those tags too.
    static func rememberTagConsent(for urls: [URL]) {
        let asked = urls.map(\.standardizedFileURL).filter(tccProtectedFolders.contains).map(\.path)
        guard !asked.isEmpty else { return }
        let known = Set(consentStore.stringArray(forKey: consentedKey) ?? [])
        let merged = known.union(asked)
        if merged != known { consentStore.set(merged.sorted(), forKey: consentedKey) }
    }

    /// Whether listing may read the tags of a protected folder without raising the
    /// consent dialog at launch (issue 77): with Full Disk Access macOS never asks,
    /// and for a folder the user already tagged from here it has asked.
    private static func mayReadTags(of protectedFolder: URL, fullDiskAccess: () -> Bool) -> Bool {
        let consented = consentStore.stringArray(forKey: consentedKey) ?? []
        return consented.contains(protectedFolder.path) || fullDiskAccess()
    }

    func load() async throws -> [FileItem] {
        let directory = self.directory
        let options: FileManager.DirectoryEnumerationOptions = includeHidden ? [] : [.skipsHiddenFiles]
        // `Task.detached` guarantees the enumeration runs off the main thread —
        // marking a function `async` alone does not (ADR-adjacent; PRD §2).
        return try await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            let urls = try fm.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: Self.resourceKeys,
                options: options
            )

            // Asked at most once per listing, and only if a protected row needs it.
            var fullDiskAccess: Bool?
            return urls.map { url in
                let standardized = url.standardizedFileURL
                let skipTags = Self.tccProtectedFolders.contains(standardized)
                    && !Self.mayReadTags(of: standardized, fullDiskAccess: {
                        let granted = fullDiskAccess ?? Self.hasFullDiskAccess()
                        fullDiskAccess = granted
                        return granted
                    })
                let keys = skipTags ? Self.resourceKeys : Self.resourceKeysWithTags
                let values = try? url.resourceValues(forKeys: Set(keys))
                let isDir = values?.isDirectory ?? false
                // Only pay the per-file xattr read (for colors) when the batched
                // tagNames says this file is actually tagged. A protected folder whose
                // tags must not be read (issue 77) never gets here: no tagNames.
                let tags = (values?.tagNames?.isEmpty == false) ? FinderTag.read(from: url) : []
                return FileItem(
                    url: url,
                    name: values?.localizedName ?? values?.name ?? url.lastPathComponent,
                    size: isDir ? nil : values?.fileSize.map(Int64.init),
                    modificationDate: values?.contentModificationDate,
                    isDirectory: isDir,
                    isHidden: values?.isHidden ?? false,
                    tags: tags,
                    kind: FileItem.kind(for: url, isDirectory: isDir, contentType: values?.contentType)
                )
            }
        }.value
    }
}
