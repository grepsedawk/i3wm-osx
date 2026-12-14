import AppKit
import ApplicationServices
import XCTest
@testable import i3wm_osx

final class AutomaticFloatingTests: XCTestCase {
    func testTransientGeckoDialogReturnsToTilingAfterSubroleSettles() throws {
        let (manager, scheduler) = try fixture()
        var subrole = kAXDialogSubrole
        manager.readWindowSubrole = { _ in subrole }
        let window = adoptDialog(manager)
        defer { stopObserving(manager) }
        XCTAssertTrue(window.isFloating)
        XCTAssertTrue(window.automaticallyFloatedDialog)
        scheduler.advance(to: 0.6)
        XCTAssertTrue(window.isFloating)
        subrole = kAXStandardWindowSubrole
        scheduler.advance(to: 1.1)
        XCTAssertFalse(window.isFloating)
        XCTAssertFalse(manager.floatingWindows.contains(window.id))
        XCTAssertNil(window.savedFloatingFrame)
    }

    func testGenuineDialogRemainsFloatingAndChecksAreBounded() throws {
        let (manager, scheduler) = try fixture()
        var reads = 0
        manager.readWindowSubrole = { _ in reads += 1; return kAXDialogSubrole }
        let window = adoptDialog(manager)
        defer { stopObserving(manager) }
        scheduler.advance(to: 30)
        XCTAssertTrue(window.isFloating)
        XCTAssertEqual(reads, 3)
    }

    func testRevealRechecksRoleAfterAppBecomesShown() throws {
        let (manager, scheduler) = try fixture()
        var subrole = kAXDialogSubrole
        var reads = 0
        manager.readWindowSubrole = { _ in reads += 1; return subrole }
        let window = adoptDialog(manager)
        defer { stopObserving(manager) }
        window.hiddenByUs = true
        scheduler.advance(to: 3)
        XCTAssertEqual(reads, 0)
        manager.setAppHidden = { _, hidden in
            XCTAssertFalse(hidden)
            XCTAssertTrue(window.hiddenByUs)
            subrole = kAXStandardWindowSubrole
        }
        manager.applyAllLayouts()
        XCTAssertFalse(window.hiddenByUs)
        XCTAssertTrue(window.isFloating)
        scheduler.advance(to: 3.51)
        XCTAssertFalse(window.isFloating)
        XCTAssertEqual(reads, 1)
    }

    func testInactiveDialogIsNotQueriedByOtherWorkspaceLayoutsAndFutureRevealRetries() throws {
        let (manager, scheduler) = try fixture()
        var subrole = kAXDialogSubrole
        var reads = 0
        manager.readWindowSubrole = { _ in reads += 1; return subrole }
        let window = adoptDialog(manager)
        defer { stopObserving(manager) }
        let home = manager.currentWorkspace()
        let other = manager.ledger.ensure(name: "2")
        other.output = manager.outputs[0]
        window.hiddenByUs = true
        manager.outputs[0].activeWorkspace = other
        manager.applyAllLayouts()
        manager.config.innerGap += 10
        manager.applyAllLayouts()
        scheduler.advance(to: 3)
        XCTAssertEqual(reads, 0)
        manager.outputs[0].activeWorkspace = home
        manager.applyAllLayouts()
        scheduler.advance(to: 6)
        XCTAssertTrue(window.isFloating)
        XCTAssertEqual(reads, 3)
        window.hiddenByUs = true
        manager.outputs[0].activeWorkspace = other
        manager.applyAllLayouts()
        subrole = kAXStandardWindowSubrole
        manager.outputs[0].activeWorkspace = home
        manager.applyAllLayouts()
        scheduler.advance(to: 6.51)
        XCTAssertFalse(window.isFloating)
        XCTAssertEqual(reads, 4)
    }

    func testTiledStandardWindowDoesNotFloatWhenHiddenSubroleChanges() throws {
        let (manager, _) = try fixture()
        let window = manager.adopt(entry(id: 990002, subrole: kAXStandardWindowSubrole), into: manager.currentWorkspace())!
        defer { stopObserving(manager) }
        window.hiddenByUs = true
        manager.readWindowSubrole = { _ in kAXDialogSubrole }
        manager.applyAllLayouts()
        XCTAssertFalse(window.isFloating)
        XCTAssertFalse(window.automaticallyFloatedDialog)
    }

    func testExplicitFloatingRuleAndNoopEnablePreserveUserIntent() throws {
        for explicitRule in [false, true] {
            let (manager, scheduler) = try fixture()
            if explicitRule { manager.config.forWindow = [ForWindowRule(criteria: [:], command: "floating enable")] }
            let window = adoptDialog(manager)
            defer { stopObserving(manager) }
            if !explicitRule { manager.setFloating(true) }
            manager.readWindowSubrole = { _ in kAXStandardWindowSubrole }
            scheduler.advance(to: 3)
            manager.applyAllLayouts()
            XCTAssertTrue(window.isFloating)
            XCTAssertFalse(window.automaticallyFloatedDialog)
        }
    }

    func testSetFloatingSynchronizesOnceAndChangesResolvedSystemWindow() throws {
        let (manager, _) = try fixture()
        let stale = adoptDialog(manager)
        let actual = manager.adopt(entry(id: 990002, subrole: kAXStandardWindowSubrole), into: manager.currentWorkspace())!
        defer { stopObserving(manager) }
        manager.focused = manager.containerByWindowID[stale.id]
        var reads = 0
        manager.systemFocusProvider = {
            reads += 1
            return SystemFocusSnapshot(pid: actual.pid, windowID: reads == 1 ? actual.id : stale.id)
        }
        manager.setFloating(true)
        XCTAssertEqual(reads, 1)
        XCTAssertTrue(actual.isFloating)
        XCTAssertTrue(stale.automaticallyFloatedDialog)
        XCTAssertTrue(manager.focused === manager.containerByWindowID[actual.id])
        manager.focused = manager.containerByWindowID[actual.id]
        manager.systemFocusProvider = { SystemFocusSnapshot(pid: stale.pid, windowID: stale.id) }
        manager.setFloating(true)
        XCTAssertFalse(stale.automaticallyFloatedDialog)
        XCTAssertTrue(stale.isFloating)
    }

    func testFloatingCommandSelectingStackActsOnVisibleAutomaticFloatingState() throws {
        for command in ["floating toggle", "floating enable", "floating disable"] {
            let (manager, scheduler) = try fixture()
            manager.readWindowSubrole = { _ in kAXDialogSubrole }
            let tiled = manager.adopt(entry(id: 990002, subrole: kAXStandardWindowSubrole), into: manager.currentWorkspace())!
            let dialog = adoptDialog(manager)
            defer { stopObserving(manager) }
            let tiledContainer = manager.containerByWindowID[tiled.id]!
            let dialogContainer = manager.containerByWindowID[dialog.id]!
            let stack = try XCTUnwrap(tiledContainer.parent)
            XCTAssertTrue(dialogContainer.parent === stack)
            stack.layout = .stacking
            stack.bumpFocus(tiledContainer)
            manager.focused = tiledContainer
            manager.applyAllLayouts()
            XCTAssertTrue(dialog.isFloating, command)
            XCTAssertTrue(dialog.automaticallyFloatedDialog, command)
            manager.readWindowSubrole = { _ in kAXStandardWindowSubrole }
            manager.systemFocusProvider = { SystemFocusSnapshot(pid: dialog.pid, windowID: dialog.id) }
            switch command {
            case "floating toggle": manager.toggleFloating()
            case "floating enable": manager.setFloating(true)
            default: manager.setFloating(false)
            }
            let floats = command == "floating enable"
            XCTAssertTrue(manager.focused === dialogContainer, command)
            XCTAssertEqual(dialog.isFloating, floats, command)
            XCTAssertEqual(manager.floatingWindows.contains(dialog.id), floats, command)
            XCTAssertFalse(dialog.automaticallyFloatedDialog, command)
            scheduler.advance(to: 3)
            manager.applyAllLayouts()
            XCTAssertEqual(dialog.isFloating, floats, command)
            if !floats {
                XCTAssertGreaterThan(dialog.lastKnownFrame.minX, -10000, command)
                XCTAssertEqual(dialog.lastKnownFrame, tiled.lastKnownFrame, command)
                XCTAssertTrue(stack.lastFocusedChild === dialogContainer, command)
            }
            if command == "floating toggle" {
                manager.toggleFloating()
                XCTAssertTrue(dialog.isFloating)
                XCTAssertTrue(manager.floatingWindows.contains(dialog.id))
            }
        }
    }

    func testRestoreKeepsManualAndLegacyFloatingStateUnderMatchingRules() throws {
        for command in ["floating disable", "floating enable", "floating toggle"] {
            for provenance in [false, nil] as [Bool?] {
                let (manager, scheduler) = try fixture()
                let window = adoptDialog(manager)
                defer { stopObserving(manager) }
                var snapshot = RestartState.capture(manager)
                let saved = command == "floating disable"
                snapshot.windowState[0].isFloating = saved
                snapshot.windowState[0].automaticallyFloatedDialog = provenance
                manager.config.forWindow = [ForWindowRule(criteria: [:], command: command)]
                manager.readWindowSubrole = { _ in kAXStandardWindowSubrole }
                manager.applyRestoreSnapshot(snapshot)
                scheduler.advance(to: 3)
                manager.applyAllLayouts()
                let label = "\(command) \(String(describing: provenance))"
                XCTAssertEqual(window.isFloating, saved, label)
                XCTAssertEqual(manager.floatingWindows.contains(window.id), saved, label)
                XCTAssertFalse(window.automaticallyFloatedDialog, label)
            }
        }
    }

    func testMatchingRulesReclassifyOnlyRestoredAutomaticDialogs() throws {
        for command in ["floating disable", "floating enable", "floating toggle"] {
            let (manager, _) = try fixture()
            let window = adoptDialog(manager)
            defer { stopObserving(manager) }
            let snapshot = RestartState.capture(manager)
            manager.config.forWindow = [ForWindowRule(criteria: [:], command: command)]
            manager.applyRestoreSnapshot(snapshot)
            let enabled = command != "floating disable"
            XCTAssertEqual(window.isFloating, enabled, command)
            XCTAssertEqual(manager.floatingWindows.contains(window.id), enabled, command)
            XCTAssertFalse(window.automaticallyFloatedDialog, command)
        }
    }

    func testVisibleRestoredAutomaticDialogTilesWhenRoleSettlesWithoutReveal() throws {
        let (manager, scheduler) = try fixture()
        let window = manager.adopt(entry(id: 990001, subrole: nil), into: manager.currentWorkspace())!
        defer { stopObserving(manager) }
        XCTAssertFalse(window.isFloating)
        var snapshot = RestartState.capture(manager)
        snapshot.windowState[0].isFloating = true
        snapshot.windowState[0].automaticallyFloatedDialog = true
        var subrole: String?
        manager.readWindowSubrole = { _ in subrole }
        manager.setAppHidden = { _, _ in XCTFail("Visible restore must not need a reveal") }
        manager.applyRestoreSnapshot(snapshot)
        XCTAssertTrue(window.isFloating)
        XCTAssertTrue(window.automaticallyFloatedDialog)
        scheduler.advance(to: 0.1)
        subrole = kAXStandardWindowSubrole
        scheduler.advance(to: 0.6)
        XCTAssertFalse(window.isFloating)
        XCTAssertFalse(manager.floatingWindows.contains(window.id))
        XCTAssertFalse(window.automaticallyFloatedDialog)
    }

    func testStandardWindowKeepsLaterEnableAfterBroadDisableWhileDialogTiles() throws {
        let (manager, _) = try fixture()
        manager.config.forWindow = [
            ForWindowRule(criteria: [:], command: "floating disable"),
            ForWindowRule(criteria: ["title": "^$"], command: "floating enable"),
        ]
        let standard = manager.adopt(entry(id: 990002, subrole: kAXStandardWindowSubrole), into: manager.currentWorkspace())!
        let dialog = adoptDialog(manager)
        defer { stopObserving(manager) }
        XCTAssertTrue(standard.isFloating)
        XCTAssertFalse(standard.automaticallyFloatedDialog)
        XCTAssertFalse(dialog.isFloating)
        XCTAssertFalse(dialog.automaticallyFloatedDialog)
    }

    func testNewDisableRuleAfterAdoptionTilesAutomaticDialog() throws {
        let (manager, _) = try fixture()
        let window = adoptDialog(manager)
        defer { stopObserving(manager) }
        manager.config.forWindow = [ForWindowRule(criteria: [:], command: "floating disable")]
        manager.applyAllLayouts()
        XCTAssertFalse(window.isFloating)
        XCTAssertFalse(window.automaticallyFloatedDialog)
        XCTAssertFalse(manager.floatingWindows.contains(window.id))
    }

    func testAutomaticPromotionComputesEqualTilesAfterTemporaryFloatingLayout() throws {
        let (manager, _) = try fixture()
        let first = manager.adopt(entry(id: 990002, subrole: kAXStandardWindowSubrole), into: manager.currentWorkspace())!
        let dialog = adoptDialog(manager)
        defer { stopObserving(manager) }
        let workspace = manager.currentWorkspace()
        let context = LayoutContext(innerGap: 0, outerGap: 0, smartGaps: false, barInset: 0, barAtBottom: false)
        let area = CGRect(x: 0, y: 0, width: 1200, height: 800)
        LayoutEngine.compute(workspace: workspace.tree, in: area, ctx: context)
        XCTAssertEqual(manager.containerByWindowID[first.id]!.rect.width, 1200)
        manager.readWindowSubrole = { _ in kAXStandardWindowSubrole }
        XCTAssertTrue(manager.reconcileAutomaticFloating(dialog))
        LayoutEngine.compute(workspace: workspace.tree, in: area, ctx: context)
        XCTAssertEqual(manager.containerByWindowID[first.id]!.rect, CGRect(x: 0, y: 0, width: 600, height: 800))
        XCTAssertEqual(manager.containerByWindowID[dialog.id]!.rect, CGRect(x: 600, y: 0, width: 600, height: 800))
    }

    func testAutomaticPromotionIgnoresFloatingSiblingFractions() throws {
        let (manager, _) = try fixture()
        let tiled = manager.adopt(entry(id: 990002, subrole: kAXStandardWindowSubrole), into: manager.currentWorkspace())!
        let floating = manager.adopt(entry(id: 990003, subrole: kAXStandardWindowSubrole), into: manager.currentWorkspace())!
        floating.isFloating = true
        manager.floatingWindows.insert(floating.id)
        let dialog = adoptDialog(manager)
        defer { stopObserving(manager) }
        let workspace = manager.currentWorkspace()
        let context = LayoutContext(innerGap: 0, outerGap: 0, smartGaps: false, barInset: 0, barAtBottom: false)
        let area = CGRect(x: 0, y: 0, width: 1200, height: 800)
        LayoutEngine.compute(workspace: workspace.tree, in: area, ctx: context)
        XCTAssertEqual(manager.containerByWindowID[tiled.id]!.rect.width, 1200)
        manager.readWindowSubrole = { _ in kAXStandardWindowSubrole }
        XCTAssertTrue(manager.reconcileAutomaticFloating(dialog))
        LayoutEngine.compute(workspace: workspace.tree, in: area, ctx: context)
        XCTAssertEqual(manager.containerByWindowID[tiled.id]!.rect.width, 600, accuracy: 0.001)
        XCTAssertEqual(manager.containerByWindowID[dialog.id]!.rect.width, 600, accuracy: 0.001)
        XCTAssertTrue(floating.isFloating)
    }

    func testAutomaticPromotionPreservesExistingSiblingRatio() throws {
        let (manager, _) = try fixture()
        let first = manager.adopt(entry(id: 990002, subrole: kAXStandardWindowSubrole), into: manager.currentWorkspace())!
        let second = manager.adopt(entry(id: 990003, subrole: kAXStandardWindowSubrole), into: manager.currentWorkspace())!
        let dialog = adoptDialog(manager)
        defer { stopObserving(manager) }
        let a = manager.containerByWindowID[first.id]!
        let b = manager.containerByWindowID[second.id]!
        a.fraction = 0.75
        b.fraction = 0.25
        manager.readWindowSubrole = { _ in kAXStandardWindowSubrole }
        XCTAssertTrue(manager.reconcileAutomaticFloating(dialog))
        let context = LayoutContext(innerGap: 0, outerGap: 0, smartGaps: false, barInset: 0, barAtBottom: false)
        LayoutEngine.compute(workspace: manager.currentWorkspace().tree, in: CGRect(x: 0, y: 0, width: 1200, height: 800), ctx: context)
        XCTAssertEqual(a.rect.width, 600, accuracy: 0.001)
        XCTAssertEqual(b.rect.width, 200, accuracy: 0.001)
        XCTAssertEqual(manager.containerByWindowID[dialog.id]!.rect.width, 400, accuracy: 0.001)
    }

    func testRestartSnapshotEncodesProvenanceAndLegacyStateDefaultsToUnknown() throws {
        let (manager, _) = try fixture()
        let window = adoptDialog(manager)
        defer { stopObserving(manager) }
        let snapshot = RestartState.capture(manager)
        let encoded = try JSONEncoder().encode(snapshot)
        let decoded = try JSONDecoder().decode(RestartSnapshot.self, from: encoded)
        XCTAssertEqual(decoded.windowState.first?.automaticallyFloatedDialog, true)
        window.automaticallyFloatedDialog = false
        manager.applyRestoreSnapshot(decoded)
        XCTAssertTrue(window.automaticallyFloatedDialog)

        var legacy = decoded
        legacy.windowState[0].automaticallyFloatedDialog = nil
        manager.applyRestoreSnapshot(legacy)
        manager.readWindowSubrole = { _ in kAXStandardWindowSubrole }
        manager.applyAllLayouts()
        XCTAssertTrue(window.isFloating)
        XCTAssertFalse(window.automaticallyFloatedDialog)
        let legacyJSON = Data("{\"id\":1,\"isFloating\":true,\"fullscreen\":false}".utf8)
        XCTAssertNil(try JSONDecoder().decode(SavedWindowState.self, from: legacyJSON).automaticallyFloatedDialog)
    }

    private func fixture() throws -> (WindowManager, TestScheduler) {
        guard let screen = NSScreen.screens.first else { throw XCTSkip("Requires a display") }
        let manager = WindowManager()
        let scheduler = TestScheduler()
        manager.scheduleAfter = scheduler.schedule
        manager.geometryNow = { scheduler.now }
        manager.bundleIDForPID = { _ in "app.zen-browser.zen" }
        manager.systemFocusProvider = { nil }
        manager.setAppHidden = { _, _ in }
        let workspace = manager.ledger.ensure(name: "1")
        let output = Output(screen: screen, id: 1)
        workspace.output = output
        output.activeWorkspace = workspace
        manager.outputs = [output]
        manager.ledger.setCurrent(workspace)
        return (manager, scheduler)
    }

    private func adoptDialog(_ manager: WindowManager) -> ManagedWindow {
        manager.adopt(entry(id: 990001, subrole: kAXDialogSubrole), into: manager.currentWorkspace())!
    }

    private func entry(id: CGWindowID, subrole: String?) -> DiscoveredWindow {
        DiscoveredWindow(pid: getpid(), element: AXUIElementCreateApplication(getpid()), id: id,
                         title: "", subrole: subrole, frame: CGRect(x: 30, y: 40, width: 800, height: 600))
    }

    private func stopObserving(_ manager: WindowManager) {
        for observer in manager.observers.values {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
        }
        manager.observers.removeAll()
    }
}
