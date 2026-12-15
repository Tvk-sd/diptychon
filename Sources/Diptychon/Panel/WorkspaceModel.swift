import SwiftUI
import AppKit
import Quartz
import Observation

/// Owns both Panels, the active side, and the `OperationCoordinator`. Lives as a
/// reference type so the `NSEvent` key monitor can read live state (active side,
/// models) instead of a stale snapshot.
@MainActor
@Observable
final class WorkspaceModel {
    enum Side { case left, right }

    /// What occupies the right auxiliary pane (issue 20). Preview and Staging are
    /// mutually exclusive — they share the one slot. Modelled as an enum so the two
    /// can never both be "on".
    enum RightPane { case none, preview, staging }

    /// A copy-or-move write paused on the collision-resolution step.
    struct PendingWrite: Identifiable {
        enum Kind { case copy, move }
        let id = UUID()
        let kind: Kind
        let sources: [URL]
        let destinationDirectory: URL
        let collisionCount: Int
    }

    /// An open batch-rename sheet, operating on a snapshot of the selection.
    struct RenameRequest: Identifiable {
        let id = UUID()
        let items: [FileItem]
    }

    /// The one modal that can be presented at a time. Collision shows as a
    /// `confirmationDialog`; the rest as sheets.
    enum Sheet: Identifiable {
        case collision(PendingWrite)
        case rename(RenameRequest)
        case tags
        case goToFolder
        case palette
        var id: String {
            switch self {
            case .collision: "collision"
            case .rename: "rename"
            case .tags: "tags"
            case .goToFolder: "goToFolder"
            case .palette: "palette"
            }
        }
    }

    let left: PanelModel
    let right: PanelModel
    /// The shared virtual staging set (issue 20): files gathered from many folders,
    /// shown in the right auxiliary pane. Session-only.
    let staging: StagingStore
    /// The panel that renders the staging set in the right pane. A real `PanelModel`
    /// whose `PanelSource` is the staging set, so it reuses the file list's selection
    /// / sort / drag / context-menu (which the operate-on-set slice needs).
    let stagingPanel: PanelModel
    let coordinator = OperationCoordinator()
    private let quickLook = QuickLookController()
    private let openWith = OpenWithController()

    var active: Side = .left
    /// The single modal presented over the workspace, if any. One value ⇒ one modal
    /// at a time — the four independent flags this replaced gave no such guarantee.
    var presentedSheet: Sheet?

    /// A transient "Undone — …" / "Redone — …" toast (issue 18, Tier 1). Set when an
    /// undo/redo settles; auto-clears after a couple of seconds.
    struct ActivityToast: Identifiable, Equatable {
        let id = UUID()
        let text: String
        let systemImage: String
    }
    private(set) var activityToast: ActivityToast?
    private var toastDismissTask: Task<Void, Never>?

    /// Flash a toast and schedule its dismissal. A newer toast supersedes the timer
    /// (each toast clears only itself).
    func showActivityToast(_ text: String, systemImage: String) {
        let toast = ActivityToast(text: text, systemImage: systemImage)
        activityToast = toast
        toastDismissTask?.cancel()
        toastDismissTask = Task { [weak self] in
            // A problem carries a reason, and a reason takes longer to read.
            let isProblem = systemImage == OperationCoordinator.problemImage
            try? await Task.sleep(for: .seconds(isProblem ? 6 : 2.2))
            guard !Task.isCancelled else { return }
            if self?.activityToast?.id == toast.id { self?.activityToast = nil }
        }
    }

    /// Bumped by ⌘⇧F to ask the Filter field to take focus (issue 28). `TopBarView`
    /// watches it and drives its `@FocusState` — the key monitor can't set SwiftUI
    /// focus directly.
    private(set) var filterFocusRequest = UUID()
    func focusFilter() { filterFocusRequest = UUID() }

    /// Bumped by ⌘F to focus the recursive Search field (Finder convention: ⌘F =
    /// find/navigate, not narrow). The field lives in the header now — always
    /// visible, so no sidebar reveal is needed; `SearchFieldView` watches this.
    private(set) var searchFocusRequest = UUID()
    func focusSearch() { searchFocusRequest = UUID() }

    /// The collision dialog's data, when that's the presented modal (drives the
    /// `confirmationDialog`).
    var pendingCollision: PendingWrite? {
        if case .collision(let pending) = presentedSheet { pending } else { nil }
    }

    /// The presented sheet, excluding the collision case (which is a dialog). Lets
    /// one `.sheet(item:)` drive rename / tags / go-to-folder.
    var sheetItem: Sheet? {
        if case .collision = presentedSheet { nil } else { presentedSheet }
    }

    /// What the right auxiliary pane shows: nothing, the file Preview (issue 14), or
    /// the virtual Staging set (issue 20). Only the preview choice is persisted —
    /// staging starts hidden each launch (the set is session-only, empty at launch).
    var rightPane: RightPane = UserDefaults.standard.bool(forKey: "previewVisible") ? .preview : .none {
        didSet {
            // Persist only whether preview was the chosen pane; entering staging must
            // not clear a remembered preview preference.
            if rightPane != .staging {
                UserDefaults.standard.set(rightPane == .preview, forKey: "previewVisible")
            }
            // Opening Staging focuses it (so keyboard ops act on the set immediately);
            // hiding it returns focus to the file panels.
            stagingFocused = (rightPane == .staging)
        }
    }

    /// Whether the Staging pane is the current **operation source** (issue 20/32). When
    /// true, copy/move/trash/tag read the Staging selection instead of the active file
    /// panel's; the destination for copy/move is the active file panel. Set when the
    /// pane opens or is clicked; cleared by clicking a file panel.
    var stagingFocused = false

    /// The panel whose selection feeds the next operation: the Staging pane when it
    /// holds focus, otherwise the active file panel.
    var operationSourceModel: PanelModel { stagingFocused ? stagingPanel : activeModel }

    /// Source URLs for the next file operation, **excluding** staged items whose file
    /// is gone (issue 33) — a missing entry can't be a copy/move/trash/tag source.
    /// (File panels never carry `isMissing`, so this is a no-op outside Staging.)
    var operationSourceURLs: [URL] {
        operationSourceModel.selectedItems.filter { !$0.isMissing }.map(\.url)
    }

    /// Toggle the embedded terminal panel (⌘J / bottom-bar, issue 65). Closing only
    /// hides it — the shell keeps running, so a build survives a collapsed panel.
    /// Closing also returns key focus to the file list; otherwise the terminal would
    /// stay first responder and keep swallowing every hotkey after it vanished.
    func toggleTerminal() {
        terminalVisible.toggle()
        if !terminalVisible { terminal.resignKeyFocus() }
    }

    /// End the terminal session and put the panel away (issue 90, the tab's ✕).
    ///
    /// Distinct from `toggleTerminal`: that one hides a still-running shell, this one
    /// stops it. Hiding the panel as well is what makes the next ⌘J spawn a fresh
    /// shell — the panel is rebuilt, and it starts in whatever folder is active then.
    func closeTerminalSession() {
        terminal.endSession()
        terminalVisible = false
    }

    /// Toggle the file preview in the right pane (⇧⌘P / bottom-bar). Off-swaps staging.
    func togglePreviewPane() { rightPane = (rightPane == .preview) ? .none : .preview }
    /// Toggle the staging set in the right pane (⌘⇧B / bottom-bar). Off-swaps preview.
    func toggleStaging() { rightPane = (rightPane == .staging) ? .none : .staging }

    /// Whether the left sidebar (places + pinned folders) is shown (issue 16).
    /// Defaults to true (a registered default in `DiptychonApp`). Persisted.
    var sidebarVisible = UserDefaults.standard.bool(forKey: "sidebarVisible") {
        didSet { UserDefaults.standard.set(sidebarVisible, forKey: "sidebarVisible") }
    }

    /// Whether the user has *pinned* the Activity pane open (issue 34, Slice 1). The
    /// pane also auto-shows whenever an op is running (see `WorkspaceView`), so this
    /// only governs keeping it visible while idle. In-memory for the value test —
    /// cross-launch persistence is deferred (see issue 34 slice plan).
    var activityPanelPinned = false

    /// Whether the user closed the auto-shown Activity pane for the *current* op.
    /// Without this the ✕ is a no-op mid-copy: the pane is visible because
    /// `running != nil`, and unpinning something that was never pinned changes
    /// nothing. Cleared when the next Operation starts, so the pane stays a
    /// dismissable-not-disabled surface (the non-blocking promise of #34).
    var activityPanelDismissed = false

    /// Whether the Activity pane is on screen: pinned open, or auto-shown for a
    /// running op the user hasn't dismissed.
    var activityPanelVisible: Bool {
        activityPanelPinned || (coordinator.running != nil && !activityPanelDismissed)
    }

    /// The single seam for both Activity-pane verbs (header toggle and the pane's ✕),
    /// so closing always means the same thing wherever it is triggered.
    func setActivityPanelVisible(_ visible: Bool) {
        activityPanelPinned = visible
        activityPanelDismissed = !visible
    }

    /// Folders the user pinned to the sidebar (issue 16, slice 2). Backed by a
    /// `[String]` of paths in `UserDefaults`; deduped on add via `PinnedFolders`.
    var pinnedFolders: [URL] = PinnedFolders.decode(
        UserDefaults.standard.stringArray(forKey: "pinnedFolders") ?? []
    ) {
        didSet { UserDefaults.standard.set(PinnedFolders.encode(pinnedFolders), forKey: "pinnedFolders") }
    }

    /// Mounted external volumes shown in the sidebar's **Devices** section (issue 46):
    /// removable/ejectable media (SD cards, USB drives, card readers, mass-storage
    /// cameras, external disks, attached disk images). Live — refreshed on
    /// `NSWorkspace` mount/unmount/rename alongside the pane-relocation handling
    /// (issue 41). Empty when nothing external is mounted, so the section hides.
    private(set) var devices: [SidebarDevice] = WorkspaceModel.mountedDeviceVolumes()

    /// Apps the user pinned to the Open-With menu (⌘↩, issue 28). Backed by a
    /// `[String]` of app paths in `UserDefaults`; deduped on add via `FavoriteApps`.
    var favoriteApps: [URL] = FavoriteApps.decode(
        UserDefaults.standard.stringArray(forKey: "openWithFavorites") ?? []
    ) {
        didSet { UserDefaults.standard.set(FavoriteApps.encode(favoriteApps), forKey: "openWithFavorites") }
    }

    /// User-defined external-tool actions (issue 36), loaded from
    /// `~/Library/Application Support/Diptychon/gadgets.json` and surfaced in the
    /// command palette (see `WorkspaceModel+Gadgets`).
    let gadgetStore = GadgetStore()
    @ObservationIgnored var gadgetProblemsReported = false

    /// Whether the right file panel is shown (issue 13). Defaults to true (a
    /// registered default in `DiptychonApp`). Hiding it forces the Active Panel to
    /// the left so keyboard/clicks stay coherent.
    var rightPanelVisible = UserDefaults.standard.bool(forKey: "rightPanelVisible") {
        didSet {
            UserDefaults.standard.set(rightPanelVisible, forKey: "rightPanelVisible")
            if !rightPanelVisible { active = .left }
        }
    }

    /// Left/right pane split fraction (0…1), restored from the snapshot (issue 45).
    /// Persisted via `WorkspaceState.splitRatio`; `SplitPane` clamps it to valid pane
    /// widths at layout time, so an out-of-range value can never open a broken pane.
    var splitRatio: Double = WorkspaceModel.defaultSplitRatio

    /// Whether the embedded terminal panel is shown (issue 65). Hiding it keeps the
    /// shell alive — a running build survives a collapsed panel.
    var terminalVisible = false

    /// Vertical fraction (0…1) taken by the file panels above the terminal.
    /// `VSplitPane` clamps it every layout, same contract as `splitRatio`.
    var terminalSplitRatio: Double = WorkspaceModel.defaultTerminalSplitRatio

    /// The embedded terminal's shell. Created eagerly, but it spawns no process until
    /// the panel is first shown (`startIfNeeded`).
    let terminal = TerminalSession()

    init() {
        let staging = StagingStore()
        self.staging = staging

        // Restore last-session workspace (issue 41). Resolve each saved folder against
        // what exists *now* so a moved/unmounted drive never opens a broken pane; a
        // first launch (no snapshot) falls through to the home dir + default sort.
        //
        // A `DIPTYCHON_DIR` launch override means "open here, deterministically" (used
        // by UI tests and dev). Like the `-sidebarVisible`/`-previewVisible` launch
        // args that override persisted UserDefaults flags, it disables restore *and*
        // save, so persisted state never leaks into an overridden launch.
        //
        // The unit tests are hosted in this app under the real bundle ID. Without the
        // second check the test host would reopen, and later overwrite, the workspace
        // of whoever runs the tests.
        let environment = ProcessInfo.processInfo.environment
        let persistenceEnabled = environment["DIPTYCHON_DIR"] == nil
            && environment["XCTestConfigurationFilePath"] == nil
        self.persistenceEnabled = persistenceEnabled
        let saved = persistenceEnabled ? WorkspaceStateStore.load() : nil
        let home = URL.startDirectory
        let mounted = Self.mountedVolumeRoots()
        // `home` stays the last-resort fallback for a saved folder that no longer
        // resolves; `firstRun` is only used when there is nothing saved at all. The two
        // differ on the right pane so a first launch shows two *different* folders
        // (issue 75) without sending a moved-folder fallback somewhere surprising.
        let leftPlan = Self.plan(saved?.left, home: home, firstRun: home, mounted: mounted)
        let rightPlan = Self.plan(saved?.right, home: home,
                                  firstRun: .secondPaneStartDirectory, mounted: mounted)

        left = PanelModel(directory: leftPlan.directory)
        right = PanelModel(directory: rightPlan.directory)
        // The two directory panes recurse into subfolders when filtered (a real
        // subtree to walk); the staging pane below keeps its in-memory narrow.
        left.filterSearchesSubfolders = true
        right.filterSearchesSubfolders = true
        // The staging pane is a panel whose source is the staging set (ADR 0003) —
        // `StagingSource` reads the current URLs on each load.
        stagingPanel = PanelModel(directory: .startDirectory,
                                  makeSource: { _, _ in StagingSource(urls: staging.urls) })

        // Apply restored sort + display mode (folder is already set via the resolved
        // plan above).
        left.restore(directory: leftPlan.directory, sort: leftPlan.sort,
                     briefColumns: leftPlan.briefColumns,
                     displayMode: leftPlan.displayMode)
        right.restore(directory: rightPlan.directory, sort: rightPlan.sort,
                      briefColumns: rightPlan.briefColumns,
                      displayMode: rightPlan.displayMode)
        // Folders on an unmounted drive: remember them, restore on remount (step 5).
        if let t = leftPlan.pendingTarget { pendingRemount[.left] = t }
        if let t = rightPlan.pendingTarget { pendingRemount[.right] = t }
        // Staged set is persisted as path refs; `StagingSource` greys out missing ones.
        if let paths = saved?.staging, !paths.isEmpty {
            staging.add(paths.map { URL(fileURLWithPath: $0) })
        }
        // Restore the split ratio (issue 45). A stored value outside a sane range is
        // ignored; `SplitPane` does the final window-aware clamp at layout time.
        if let ratio = saved?.splitRatio, (0...1).contains(ratio) {
            splitRatio = ratio
        }
        // Terminal panel (issue 65), same contract: the ratio is sanity-checked here,
        // window-aware clamping happens in `VSplitPane`. The shell itself is not
        // restored — reopening spawns a fresh one in the restored folder.
        terminalVisible = saved?.terminalVisible ?? false
        if let ratio = saved?.terminalSplitRatio, (0...1).contains(ratio) {
            terminalSplitRatio = ratio
        }

        // One place decides when the UI re-lists: every Operation that settles
        // (run/undo/redo) refreshes both Panels. No per-call closure to forget.
        coordinator.onOperationSettled = { [weak self] in
            guard let self else { return }
            self.refreshBoth()
            if case .tags = self.presentedSheet { Task { await self.loadTagsOnDisk() } }
        }
        // A new op un-dismisses the Activity pane: closing it applied to that copy,
        // not to every copy from now on.
        coordinator.onOperationStarted = { [weak self] in self?.activityPanelDismissed = false }
        // Make undo/redo legible with a transient toast (issue 18, Tier 1), and say
        // so when an Operation failed or did not start (issue 103).
        coordinator.onToast = { [weak self] text, image in
            guard let self else { return }
            self.showActivityToast(text, systemImage: image)
            if image == OperationCoordinator.problemImage, case .tags = self.presentedSheet { self.tagProblem = text }
        }
        // NOTE: save-side persistence (debounced change tracking + terminate flush) is
        // NOT started here — it's started from the view's `.onAppear` via
        // `startPersistence()`. SwiftUI evaluates the `@State` model initializer more
        // than once and keeps only the rendered instance; a discarded throwaway that
        // registered a terminate-save would fire on quit and clobber the real snapshot
        // with its untouched defaults. Only the instance that actually renders (appears)
        // should own the save path. Restore-on-launch above stays in init (read-only).
        // Drive eject/return handling runs regardless of persistence: it keeps a pane
        // from going broken when its volume ejects mid-session, and restores a folder
        // remembered at launch (pendingRemount) when its drive comes back.
        observeVolumeMounts()
    }

    // MARK: - State persistence (issue 41)

    /// False under a `DIPTYCHON_DIR` launch override and inside the unit-test host:
    /// don't restore or save.
    private let persistenceEnabled: Bool
    /// Guards `startPersistence()` so the save path arms once, only for the rendered
    /// instance (see `startPersistence`). `@ObservationIgnored`: never a view dependency.
    @ObservationIgnored private var persistenceStarted = false
    /// Saved folders on a currently-unmounted drive, awaiting remount (step 5).
    private var pendingRemount: [Side: URL] = [:]
    private var saveTask: Task<Void, Never>?

    /// Resolution of one saved pane against the live filesystem.
    private struct PanePlan {
        let directory: URL
        let sort: PaneSort
        /// Restored brief-view column count (issue 37): nil = not brief.
        let briefColumns: Int?
        /// Restored display mode name (issue 91). Wins over `briefColumns` — see
        /// `DisplayMode.from(persistedName:briefColumns:)`.
        let displayMode: String?
        let pendingTarget: URL?
    }

    private static func plan(_ pane: PaneState?, home: URL, firstRun: URL,
                             mounted: [String]) -> PanePlan {
        guard let pane else { return PanePlan(directory: firstRun, sort: .default,
                                              briefColumns: nil, displayMode: nil,
                                              pendingTarget: nil) }
        switch RestorePath.resolve(path: pane.directoryPath, home: home,
                                   fileExists: Self.directoryExists,
                                   mountedVolumeRoots: mounted) {
        case .use(let url):
            return PanePlan(directory: url, sort: pane.sort,
                            briefColumns: pane.briefColumns,
                            displayMode: pane.displayMode, pendingTarget: nil)
        case .pending(let target, let fallback):
            return PanePlan(directory: fallback, sort: pane.sort,
                            briefColumns: pane.briefColumns,
                            displayMode: pane.displayMode, pendingTarget: target)
        case .fallback(let url):
            return PanePlan(directory: url, sort: pane.sort,
                            briefColumns: pane.briefColumns,
                            displayMode: pane.displayMode, pendingTarget: nil)
        }
    }

    private static func directoryExists(_ path: String) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
    }

    /// Absolute roots of the currently-mounted external volumes (`/Volumes/NAME`). The
    /// boot volume is `/`, not under `/Volumes`, so it's naturally excluded.
    private static func mountedVolumeRoots() -> [String] {
        let urls = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: nil, options: [.skipHiddenVolumes]) ?? []
        return urls.map(\.path).filter { $0.hasPrefix("/Volumes/") }
    }

    /// The external volumes to surface in the sidebar's Devices section (issue 46).
    ///
    /// Inclusion predicate: a volume is a "device" when it is **removable,
    /// ejectable, or an external local disk**, and never the root (boot) file
    /// system. The internal boot/data volumes are internal, so they drop out
    /// naturally; SD cards, USB sticks, and cameras report removable/ejectable.
    /// Desktop-class external hard drives report *fixed* media — neither
    /// removable nor ejectable — so the third clause (external + local) admits
    /// them (issue 59). Network shares are non-local and stay excluded, which
    /// issue 46 scopes out (see ADR 0003 / issue 47).
    static func mountedDeviceVolumes() -> [SidebarDevice] {
        // A seeded run (landing-page captures, like `DIPTYCHON_DIR`) hides the
        // real disks: their volume names are personal and would ship in a shot.
        if ProcessInfo.processInfo.environment["DIPTYCHON_NO_DEVICES"] != nil { return [] }
        let keys: [URLResourceKey] = [
            .volumeNameKey, .volumeIsRemovableKey, .volumeIsEjectableKey,
            .volumeIsInternalKey, .volumeIsRootFileSystemKey, .volumeIsLocalKey,
        ]
        let urls = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) ?? []
        return urls.compactMap { url -> SidebarDevice? in
            guard let v = try? url.resourceValues(forKeys: Set(keys)) else { return nil }
            guard isDeviceVolume(isRootFileSystem: v.volumeIsRootFileSystem,
                                 isRemovable: v.volumeIsRemovable,
                                 isEjectable: v.volumeIsEjectable,
                                 isInternal: v.volumeIsInternal,
                                 isLocal: v.volumeIsLocal) else { return nil }
            return SidebarDevice(name: v.volumeName ?? url.lastPathComponent, url: url)
        }
    }

    /// The pure inclusion predicate behind `mountedDeviceVolumes()` (issue 59).
    /// Nil resource values (a volume that won't say) count as "no".
    static func isDeviceVolume(isRootFileSystem: Bool?, isRemovable: Bool?,
                               isEjectable: Bool?, isInternal: Bool?, isLocal: Bool?) -> Bool {
        if isRootFileSystem == true { return false }
        if isRemovable == true || isEjectable == true { return true }
        return isInternal == false && isLocal == true
    }

    /// Re-enumerate the mounted devices (issue 46). Cheap; called on volume
    /// mount/unmount/rename so the sidebar tracks inserts and ejects without relaunch.
    private func refreshDevices() { devices = Self.mountedDeviceVolumes() }

    /// Eject a Devices-section volume (issue 51). Success needs no toast — the
    /// unmount observer prunes the row (and relocates any panel sitting on the
    /// volume), which *is* the feedback. Failure — typically a busy volume: an
    /// open file, or a Terminal cd'd into it — surfaces the system's reason as
    /// a toast, and the row stays because nothing unmounted.
    func eject(_ device: SidebarDevice) {
        FileManager.default.unmountVolume(at: device.url,
                                          options: [.allPartitionsAndEjectDisk]) { [weak self] error in
            guard let error else { return }
            Task { @MainActor [weak self] in
                self?.showActivityToast("Couldn’t eject “\(device.name)” — \(error.localizedDescription)",
                                        systemImage: "eject")
            }
        }
    }

    /// Even split — the default when there's no snapshot (issue 45).
    static let defaultSplitRatio = 0.5

    /// The file panels keep ~70% by default; a terminal wants less room than a
    /// file list does (issue 65).
    static let defaultTerminalSplitRatio = 0.7

    /// Build and persist the current snapshot. Cheap; called on quit and (debounced)
    /// on change.
    /// Start the save path exactly once, from the rendered view's `.onAppear`. Guarded
    /// so only the instance SwiftUI actually shows arms the debounced tracking and the
    /// terminate flush — a discarded `@State` throwaway never appears, so it never saves
    /// (and can't clobber the real snapshot on quit). Idempotent: re-appear is a no-op.
    func startPersistence() {
        reportGadgetLoadProblems()
        guard persistenceEnabled, !persistenceStarted else { return }
        persistenceStarted = true
        trackChangesForSave()
        observeTerminationForSave()
    }

    func saveState() {
        guard persistenceEnabled else { return }
        let state = WorkspaceState(
            left: left.paneState,
            right: right.paneState,
            splitRatio: splitRatio,
            staging: staging.urls.map(\.path),
            terminalVisible: terminalVisible,
            terminalSplitRatio: terminalSplitRatio
        )
        WorkspaceStateStore.save(state)
    }

    // MARK: Drive mount / unmount (issue 41)

    private func observeVolumeMounts() {
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(forName: NSWorkspace.didUnmountNotification, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                self?.handleUnmount(volume: Self.volumeURL(note))
                self?.refreshDevices()   // issue 46: drop the ejected volume's row
            }
        }
        nc.addObserver(forName: NSWorkspace.didMountNotification, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                self?.handleMount(volume: Self.volumeURL(note))
                self?.refreshDevices()   // issue 46: surface the newly-mounted volume
            }
        }
        // A rename doesn't move any pane, but the Devices label must follow (issue 46).
        nc.addObserver(forName: NSWorkspace.didRenameVolumeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshDevices() }
        }
    }

    private static func volumeURL(_ note: Notification) -> URL? {
        note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL
    }

    /// A volume ejected: any pane sitting on it would go broken, so remember where it
    /// was (to restore on remount) and relocate it to a safe fallback now.
    func handleUnmount(volume: URL?) {
        guard let root = volume?.path else { return }
        for side in [Side.left, .right] {
            let panel = model(for: side)
            guard Self.isPath(panel.directory.path, under: root) else { continue }
            pendingRemount[side] = panel.directory
            let fallback = RestorePath.nearestExisting(of: panel.directory.path,
                                                       fileExists: Self.directoryExists) ?? .startDirectory
            panel.relocate(to: fallback)
        }
    }

    /// A volume returned: restore any pane whose remembered folder lives on it.
    func handleMount(volume: URL?) {
        guard let root = volume?.path else { return }
        for side in [Side.left, .right] {
            guard let target = pendingRemount[side], Self.isPath(target.path, under: root) else { continue }
            if Self.directoryExists(target.path) { model(for: side).relocate(to: target) }
            pendingRemount[side] = nil
        }
    }

    private func model(for side: Side) -> PanelModel { side == .left ? left : right }

    /// Is `path` the volume root or inside it?
    static func isPath(_ path: String, under root: String) -> Bool {
        path == root || path.hasPrefix(root.hasSuffix("/") ? root : root + "/")
    }

    /// Flush the snapshot synchronously on quit — the debounced save may not have
    /// fired yet. The observer runs on the main queue during `willTerminate`, before
    /// the process exits, so a plain async `Task` would be too late.
    private func observeTerminationForSave() {
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.saveState() }
        }
    }

    /// Debounce a save so a burst of changes (typing a path, dragging sort) writes once.
    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            self?.saveState()
        }
    }

    /// Observe the restorable properties and reschedule a save whenever one changes.
    /// `withObservationTracking` fires `onChange` once, so we re-arm after each change.
    private func trackChangesForSave() {
        withObservationTracking {
            _ = left.directory
            _ = left.sortOrder
            _ = left.displayMode
            _ = right.directory
            _ = right.sortOrder
            _ = right.displayMode
            _ = staging.urls
            _ = splitRatio
            _ = terminalVisible
            _ = terminalSplitRatio
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.scheduleSave()
                self?.trackChangesForSave()   // re-arm for the next change
            }
        }
    }

    /// Full Disk Access onboarding (issue 10): called when the app reactivates
    /// (the user may have just granted access in System Settings). If a panel was
    /// blocked by a permission error and access is now available, re-list it so
    /// the folder fills in — no restart (AC3). No global banner: guidance is
    /// shown inline only when a protected folder is actually opened.
    func recheckFullDiskAccess() {
        guard left.accessDenied || right.accessDenied, FullDiskAccess.isGranted else { return }
        refreshBoth()
    }

    /// Called when the app reactivates. The staging set has no FSEvents watch (its
    /// files are scattered across folders — issue 20), so files changed in Finder
    /// while we were backgrounded aren't noticed live. Re-validate on activation so a
    /// since-deleted staged item greys out (issue 33) without a new in-app interaction.
    func windowDidBecomeActive() {
        recheckFullDiskAccess()
        if !staging.isEmpty { stagingPanel.refresh() }
    }

    var activeModel: PanelModel { active == .left ? left : right }
    var inactiveModel: PanelModel { active == .left ? right : left }

    /// Handle a raw key event (from the local monitor). Returns true if consumed.
    func handleKeyDown(_ event: NSEvent) -> Bool {
        guard let action = HotkeyManager.shared.action(for: event) else { return false }
        guard canPerform(action) else { return false }
        // Plain ⌫ only means "unstage" while Staging holds focus — elsewhere don't
        // swallow it, so it stays free for the file panels.
        if case .removeFromStaging = action, !stagingFocused { return false }
        perform(action)
        return true
    }

    /// While a sheet or dialog is up, the keyboard and the menu bar belong to it: Esc
    /// closes it, Return confirms it, and nothing acts on the file panels behind it.
    /// The tag sheet stays open while you toggle, so undo and redo work there, and the
    /// palette's own command closes it.
    func canPerform(_ action: AppAction) -> Bool {
        switch presentedSheet {
        case nil: true
        case .tags: action == .undo || action == .redo
        case .palette: action == .openPalette
        default: false
        }
    }

    func perform(_ action: AppAction) {
        switch action {
        case .copyToInactive:
            if stagingFocused {
                // Staging is the source → write into the active file panel.
                write(.copy, sources: operationSourceURLs, into: activeModel.directory)
            } else {
                // No visible inactive target when the right panel is hidden.
                guard rightPanelVisible else { return }
                write(.copy, sources: operationSourceURLs, into: inactiveModel.directory)
            }
        case .undo: coordinator.undo()
        case .redo: coordinator.redo()
        case .goUp: activeModel.navigateUp()
        case .goBack: activeModel.goBack()
        case .goForward: activeModel.goForward()
        case .switchPanel:
            if !rightPanelVisible {
                rightPanelVisible = true   // Tab brings the right panel back…
                active = .right            // …and moves focus to it.
            } else {
                active = (active == .left) ? .right : .left
            }
            // Issue 86: the border is gone, so the selection is what shows where the
            // keyboard is. Tab-ing into a panel with nothing selected would leave no
            // visible home — give it the first row. Only here, not on a click: see
            // `selectFirstRowIfEmpty`.
            activeModel.selectFirstRowIfEmpty()
        case .clipboardCopy: clipboardCopy()
        case .paste: write(.copy, sources: clipboardURLs(), into: activeModel.directory)
        case .pasteMove: write(.move, sources: clipboardURLs(), into: activeModel.directory)
        case .trash: trashSelection()
        case .duplicate: duplicateSelection()
        case .newFolder: create(.folder)
        case .newFile: create(.file)
        case .rename:
            // ⌘R: a single selection renames inline (issue 11); 2+ opens the batch
            // sheet (issue 07). Inline rename is table-only — the brief view (issue
            // 37) has no editable cell, so a lone selection there opens the sheet too.
            if activeModel.selectedItems.count == 1, activeModel.displayMode == .table {
                activeModel.requestInlineRename()
            } else {
                beginRename()
            }
        case .showTags: beginTagging()
        case .openSelection: openSelection()
        case .preview: togglePreview()
        case .goToFolder: presentedSheet = .goToFolder
        case .toggleHidden: activeModel.showHidden.toggle()
        case .toggleBriefView: activeModel.toggleBriefView()
        case .toggleColumnView: activeModel.toggleColumnView()
        case .briefOneColumn: activeModel.setBriefColumns(1)
        case .briefTwoColumns: activeModel.setBriefColumns(2)
        case .briefThreeColumns: activeModel.setBriefColumns(3)
        case .selectAll: activeModel.selectAll()
        case .selectNone: activeModel.selectNone()
        case .invertSelection: activeModel.invertSelection()
        case .focusSearch: focusSearch()
        case .focusFilter: focusFilter()
        case .revealInFinder: revealInFinder()
        case .copyPaths: copyPaths()
        case .showInfo: showFinderInfo()
        case .openWith:
            let urls = activeModel.selectionURLs
            guard !urls.isEmpty else { return }
            openWith.present(for: urls, favorites: favoriteApps,
                             onAddFavorite: { [weak self] in self?.addFavoriteApp($0) },
                             onRemoveFavorite: { [weak self] in self?.removeFavoriteApp($0) })
        case .moveToInactive:
            if stagingFocused {
                write(.move, sources: operationSourceURLs, into: activeModel.directory)
            } else {
                // No visible inactive target when the right panel is hidden.
                guard rightPanelVisible else { return }
                write(.move, sources: operationSourceURLs, into: inactiveModel.directory)
            }
        case .openPalette: togglePalette()
        case .addToStaging: addSelectionToStaging()
        case .toggleStaging: toggleStaging()
        case .removeFromStaging: removeStagingSelection()
        case .toggleSidebar: sidebarVisible.toggle()
        case .toggleTerminal: toggleTerminal()
        }
    }

    /// Unstage the focused Staging selection (⌫). Non-destructive — files stay on disk;
    /// only the in-memory set is edited. No-op unless Staging holds focus.
    private func removeStagingSelection() {
        guard stagingFocused else { return }
        removeFromStaging(stagingPanel.selectionURLs)
    }

    /// Remove specific files from the staging set (context-menu "Remove from Staging").
    /// Non-destructive. Missing entries are removable too — that's how you clear stale ones.
    func removeFromStaging(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        staging.remove(urls)
        stagingPanel.refresh()
    }

    /// Empty the staging set (clear-all). Non-destructive — files stay on disk.
    func clearStaging() {
        guard !staging.isEmpty else { return }
        staging.clear()
        stagingPanel.refresh()
    }

    // MARK: - Virtual staging (issue 20)

    /// Add the Active Panel's selection (from whatever folder) to the shared staging
    /// set — the ⌘⇧S path.
    private func addSelectionToStaging() {
        addToStaging(activeModel.selectionURLs)
    }

    /// Add specific files to the shared staging set (context menu / drag-to-stage),
    /// re-list the staging pane, and reveal it so the user sees where they landed.
    func addToStaging(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        staging.add(urls)
        stagingPanel.refresh()
        if rightPane != .staging { rightPane = .staging }
    }

    // MARK: - Command palette (issue 19)

    /// ⌘K: open the palette, or close it if it's already the presented sheet. Does
    /// nothing if another modal is up (one modal at a time — the `presentedSheet`
    /// invariant).
    func togglePalette() {
        if case .palette = presentedSheet { presentedSheet = nil }
        else if presentedSheet == nil { presentedSheet = .palette }
    }

    /// Run a palette command: dismiss the palette first, then execute — so a command
    /// that opens its own sheet (rename / tags / go-to-folder) can present into the
    /// now-free modal slot.
    func runPaletteCommand(_ command: PaletteCommand) {
        presentedSheet = nil
        command.run(self)
    }

    // MARK: - Reveal / Copy paths / Get Info (issue 28)

    private func revealInFinder() {
        let urls = activeModel.selectionURLs
        guard !urls.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }

    /// Copy the selection's absolute path(s) as plain text, one per line. With no
    /// selection, falls back to the active panel's current folder path.
    private func copyPaths() {
        let selected = activeModel.selectionURLs
        let urls = selected.isEmpty ? [activeModel.directory] : selected
        guard !urls.isEmpty else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(urls.map(\.path).joined(separator: "\n"), forType: .string)
    }

    /// Open Finder's "Get Info" window(s) for the selection. There is no public
    /// Get-Info API, so drive Finder via AppleScript. Sandbox is off (ADR 0001) so
    /// no entitlement is needed; the first call shows a one-time automation-consent
    /// prompt for controlling Finder.
    private func showFinderInfo() {
        let urls = activeModel.selectionURLs
        guard !urls.isEmpty else { return }
        let lines = urls.map { url -> String in
            let escaped = url.path
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            return "    open information window of (POSIX file \"\(escaped)\" as alias)"
        }.joined(separator: "\n")
        let source = """
        tell application "Finder"
            activate
        \(lines)
        end tell
        """
        var error: NSDictionary?
        NSAppleScript(source: source)?.executeAndReturnError(&error)
        if let error { NSLog("Get Info via Finder failed: \(error)") }
    }

    // MARK: - Go to Folder / path navigation (issue 15)

    /// Navigate the Active Panel to a typed path. Returns false (and changes
    /// nothing) if the path doesn't resolve to an existing directory.
    @discardableResult
    func navigateActive(toPath raw: String) -> Bool {
        guard let url = PathInput.resolve(raw, relativeTo: activeModel.directory) else { return false }
        activeModel.go(to: url)
        return true
    }

    /// Navigate the Active Panel to a known directory URL (sidebar click,
    /// breadcrumb). Unlike `toPath`, the URL is already trusted.
    func navigateActive(to url: URL) {
        activeModel.go(to: url)
    }

    /// An external "open" (Dock drop, Launch Services when Diptychon is the
    /// default folder viewer): Finder-style, a folder is entered and a file
    /// lands in its parent with the file highlighted — which is exactly what
    /// `navigateIfPath` does for pasted paths, so reuse it. Vanished paths
    /// fail its exists-check and are silently ignored.
    func openExternal(_ url: URL) {
        guard url.isFileURL else { return }
        activeModel.navigateIfPath(url.path)
    }

    // MARK: - Pinned folders (sidebar, issue 16)

    func pin(_ url: URL) { pinnedFolders = PinnedFolders.adding(url, to: pinnedFolders) }
    func unpin(_ url: URL) { pinnedFolders = PinnedFolders.removing(url, from: pinnedFolders) }

    // MARK: - Favorite apps (Open-With menu, issue 28)

    func addFavoriteApp(_ app: URL) { favoriteApps = FavoriteApps.adding(app, to: favoriteApps) }
    func removeFavoriteApp(_ app: URL) { favoriteApps = FavoriteApps.removing(app, from: favoriteApps) }


    // MARK: - QuickLook

    /// Spacebar: toggle the shared QuickLook panel for the Active selection. Open
    /// → close; closed with a non-empty selection → open. Driven directly (no
    /// responder-chain plumbing).
    private func togglePreview() {
        let panel = QLPreviewPanel.shared()!
        if QLPreviewPanel.sharedPreviewPanelExists() && panel.isVisible {
            panel.orderOut(nil)
            return
        }
        let urls = activeModel.selectedItems.map(\.url)
        guard !urls.isEmpty else { return }
        quickLook.urls = urls
        panel.dataSource = quickLook
        panel.makeKeyAndOrderFront(nil)
        panel.reloadData()
    }

    // MARK: - Open (default app / navigate)

    /// Activate one clicked row (double-click, issue 25): a folder navigates the
    /// panel it was clicked in; a file opens in its default app. Acts on the clicked
    /// row only — never the selection — so a lingering multi-selection can't open
    /// unintended files. `Return` (`openSelection`) remains the open-all gesture.
    func activate(_ item: FileItem, in panel: PanelModel) {
        if item.isDirectory {
            panel.navigate(into: item)
        } else {
            NSWorkspace.shared.open(item.url)
        }
    }

    /// Activate the Active Panel's selection (Return): a single folder navigates into
    /// it; files open in their default app (Finder behavior). A mixed selection opens
    /// the files and ignores folders.
    func openSelection() {
        let items = activeModel.selectedItems
        guard !items.isEmpty else { return }
        if items.count == 1, let only = items.first, only.isDirectory {
            activeModel.navigate(into: only)
            return
        }
        for item in items where !item.isDirectory {
            NSWorkspace.shared.open(item.url)
        }
    }

    // MARK: - Finder tags

    private func beginTagging() {
        guard !operationSourceURLs.isEmpty else { return }   // excludes missing staged items
        tagsOnDisk = [:]
        tagsLoaded = false
        tagProblem = nil
        presentedSheet = .tags
    }

    /// The tags of the tag sheet's items as they are on disk. The sheet reads them
    /// when it opens and after every Operation, because the list can be behind: it
    /// never reads the tags of the Desktop, Documents and Downloads rows (issue 77),
    /// and it does not see a tag that another app added.
    private(set) var tagsOnDisk: [URL: [FinderTag]] = [:]

    /// False from the moment the tag sheet opens until its first read of the tags
    /// has come back. For a protected folder that read waits on the macOS consent
    /// question, for as long as the user leaves it open. A tag change started in
    /// that time would wait on the same question, with nothing to show for it, and
    /// would hold up every other Operation behind it. So until then the sheet takes
    /// no tag change, and says what it is waiting for.
    private(set) var tagsLoaded = false

    /// Why the last tag change in the open tag sheet did not happen. The workspace's
    /// toast is behind the sheet and gone after a few seconds, so the sheet shows
    /// this instead, until the next tag change.
    private(set) var tagProblem: String?

    /// What the tag sheet shows for `item`: the tags on disk once they are read, and
    /// the list's tags for the moment before that.
    func sheetTags(for item: FileItem) -> [FinderTag] { tagsOnDisk[item.url] ?? item.tags }

    /// Off the main thread: the first read of a protected folder waits for the
    /// user's answer to the macOS privacy prompt.
    func loadTagsOnDisk() async {
        let urls = operationSourceURLs
        tagsOnDisk = await Task.detached(priority: .userInitiated) {
            Dictionary(urls.map { ($0, FinderTag.read(from: $0)) }, uniquingKeysWith: { first, _ in first })
        }.value
        tagsLoaded = true
        // The list shows no tag dot for a protected folder until this has happened.
        LocalDirectorySource.rememberTagConsent(for: urls)
    }

    /// Custom (non-built-in) tags already in use across either panel, so the
    /// picker can offer them for re-applying ("pick from the list"). Full
    /// integration with Finder's undocumented system tag store is a follow-up;
    /// this surfaces tags actually present on disk, which is robust.
    var customTagsInUse: [FinderTag] {
        let standardNames = Set(FinderTag.standard.map(\.name))
        var seen = Set<String>()
        var result: [FinderTag] = []
        for tag in left.availableTags + right.availableTags
        where !standardNames.contains(tag.name) && seen.insert(tag.name).inserted {
            result.append(tag)
        }
        return result
    }

    /// Toggle a tag across the Active selection: remove it if every selected item
    /// already has it, otherwise add it to all. One undoable `SetTagsOperation`, which
    /// decides between the two from the tags on disk.
    func toggleTag(_ tag: FinderTag) {
        let urls = operationSourceURLs
        guard tagsLoaded, !urls.isEmpty else { return }
        tagProblem = nil
        coordinator.run(SetTagsOperation(urls: urls, toggling: tag))
    }

    // MARK: - Inline rename (issue 11)

    /// Commit an in-place rename of a single item to `newName`. Returns false (so
    /// the list reverts the cell) on an unusable or unchanged name, a collision, or
    /// when another Operation is still running; true when a (one-step, undoable)
    /// `RenameOperation` was started.
    @discardableResult
    func renameInline(_ item: FileItem, to newName: String) -> Bool {
        guard newName.trimmingCharacters(in: .whitespacesAndNewlines) != item.name else { return false }
        guard let name = RenamePlan.diskName(typed: newName, for: item) else {
            NSSound.beep()
            return false
        }
        let onDisk = item.url.lastPathComponent
        guard name != onDisk else { return false }
        let dest = item.url.deletingLastPathComponent().appendingPathComponent(name)
        // Reject a collision (no overwrite). A case-only rename of the same file on
        // a case-insensitive volume is allowed (mirrors issue 07's fix).
        let caseOnlySelfRename = name.lowercased() == onDisk.lowercased()
        if itemExists(at: dest), !caseOnlySelfRename {
            NSSound.beep()
            return false
        }
        return coordinator.run(RenameOperation(renames: [(from: item.url, to: dest)]))
    }

    // MARK: - Batch rename

    private func beginRename() {
        let items = activeModel.selectedItems
        guard !items.isEmpty else { return }
        presentedSheet = .rename(RenameRequest(items: items))
    }

    /// Apply the sheet's computed new names as one undoable `RenameOperation`.
    func commitRename(_ request: RenameRequest, newNames: [String]) {
        let renames = RenamePlan.renames(items: request.items, newNames: newNames)
        presentedSheet = nil
        guard !renames.isEmpty else { return }
        coordinator.run(RenameOperation(renames: renames))
    }

    // MARK: - Drag & drop (routed through the same write Operations)

    /// Handle file URLs dropped on `panel`. `targetFolder` is a folder row the
    /// user dropped onto (drop into it); otherwise the drop targets the panel's
    /// current directory. Defaults to copy (safe + undoable).
    func handleDrop(_ urls: [URL], on panel: PanelModel, targetFolder: FileItem?) {
        let destination = targetFolder?.url ?? panel.directory
        // Ignore a no-op drop into the same directory the items already live in.
        let sources = urls.filter { $0.deletingLastPathComponent() != destination }
        write(.copy, sources: sources, into: destination)
    }

    // MARK: - Clipboard (real macOS pasteboard, file URLs)

    private func clipboardCopy() {
        let urls = operationSourceURLs
        guard !urls.isEmpty else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects(urls as [NSURL])
    }

    private func clipboardURLs() -> [URL] {
        NSPasteboard.general.readObjects(forClasses: [NSURL.self]) as? [URL] ?? []
    }

    // MARK: - Copy / Move (collision-checked)

    /// Run a copy/move into `directory`, detecting collisions first. With no
    /// collisions it runs immediately; otherwise it pauses for the dialog.
    private func write(_ kind: PendingWrite.Kind, sources: [URL], into directory: URL) {
        guard !sources.isEmpty else { return }
        let collisions = detectCollisions(sources: sources, destinationDirectory: directory)
        if collisions.isEmpty {
            runWrite(kind, sources: sources, into: directory, resolution: .rename)
        } else {
            presentedSheet = .collision(PendingWrite(kind: kind, sources: sources,
                                                     destinationDirectory: directory,
                                                     collisionCount: collisions.count))
        }
    }

    func resolvePendingWrite(_ pending: PendingWrite, resolution: CollisionResolution) {
        runWrite(pending.kind, sources: pending.sources,
                 into: pending.destinationDirectory, resolution: resolution)
        presentedSheet = nil
    }

    private func runWrite(_ kind: PendingWrite.Kind, sources: [URL],
                          into directory: URL, resolution: CollisionResolution) {
        let op: Operation
        switch kind {
        case .copy: op = CopyOperation(sources: sources, destinationDirectory: directory, resolution: resolution)
        case .move: op = MoveOperation(sources: sources, destinationDirectory: directory, resolution: resolution)
        }
        coordinator.run(op)
    }

    // MARK: - Duplicate / Trash / Create

    /// Duplicate = a copy beside each source, under a "name 2" name. Beside the
    /// source, not in the panel's folder: under a search or a filter the selected
    /// rows come from several folders.
    private func duplicateSelection() {
        let sources = operationSourceURLs
        guard !sources.isEmpty else { return }
        coordinator.run(CopyOperation(duplicating: sources))
    }

    private func trashSelection() {
        let sources = operationSourceURLs
        guard !sources.isEmpty else { return }
        // Finder parity (issue 53): after the rows vanish, land the selection on
        // the nearest surviving row so ↓/↑ continue from the same spot. File
        // panels only — the Staging pane's ⌫ is unstage, a different model.
        if !stagingFocused { activeModel.armReselectAfterTrash() }
        let op = TrashOperation(sources: sources)
        coordinator.run(op)
    }

    private func create(_ kind: CreateOperation.Kind) {
        let op = CreateOperation(directory: activeModel.directory, kind: kind)
        coordinator.run(op)
    }

    private func refreshBoth() {
        left.refresh()
        right.refresh()
        // A move/trash from Staging changes the set's reality (the URL is now gone /
        // relocated), so re-list the Staging pane too.
        stagingPanel.refresh()
    }
}
