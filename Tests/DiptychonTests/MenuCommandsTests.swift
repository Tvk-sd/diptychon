import XCTest
import Observation
@testable import Diptychon

/// The menu bar must not offer what the workspace would refuse: behind an open sheet
/// a row is greyed, not enabled and dead.
@MainActor
final class MenuCommandsTests: XCTestCase {
    private var model: WorkspaceModel!
    private var performed: [AppAction] = []

    override func setUp() async throws {
        model = WorkspaceModel()
        performed = []
        MenuCommands.shared.connect(canRun: { [model] in model!.canPerform($0) },
                                    run: { [weak self] in self?.performed.append($0) })
    }

    override func tearDown() async throws {
        MenuCommands.shared.disconnect()
    }

    func testRowsAreOffBehindASheetAndOnAgainAfter() {
        XCTAssertTrue(MenuCommands.shared.canRun(.trash))

        model.presentedSheet = .goToFolder
        XCTAssertFalse(MenuCommands.shared.canRun(.trash), "a row that acts on the panels is off behind a sheet")
        MenuCommands.shared.run(.trash)
        XCTAssertEqual(performed, [], "and choosing it does nothing")

        model.presentedSheet = nil
        XCTAssertTrue(MenuCommands.shared.canRun(.trash))
        MenuCommands.shared.run(.trash)
        XCTAssertEqual(performed, [.trash])
    }

    func testUndoStaysOnInTheTagSheet() {
        model.presentedSheet = .tags

        XCTAssertTrue(MenuCommands.shared.canRun(.undo))
        XCTAssertFalse(MenuCommands.shared.canRun(.trash))
    }

    func testNothingIsOfferedWithoutAWorkspace() {
        MenuCommands.shared.disconnect()

        XCTAssertFalse(MenuCommands.shared.canRun(.undo))
    }

    /// SwiftUI redraws a menu row when something its `body` read changes. This is
    /// that same mechanism, without the window: reading `canRun` must register the
    /// sheet as a dependency, or the row would keep its old state.
    func testOpeningASheetTellsTheRowToRedraw() {
        var toldToRedraw = false
        withObservationTracking {
            _ = MenuCommands.shared.canRun(.trash)
        } onChange: {
            toldToRedraw = true
        }

        model.presentedSheet = .goToFolder

        XCTAssertTrue(toldToRedraw)
    }
}
