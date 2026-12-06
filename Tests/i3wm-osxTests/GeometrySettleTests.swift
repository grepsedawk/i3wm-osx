import AppKit
import ApplicationServices
import XCTest
@testable import i3wm_osx

final class TestScheduler {
    var now: TimeInterval = 0
    private var tasks: [(TimeInterval, () -> Void)] = []

    func schedule(after delay: TimeInterval, action: @escaping () -> Void) {
        tasks.append((now + delay, action))
    }

    func advance(to deadline: TimeInterval) {
        while let index = tasks.indices.filter({ tasks[$0].0 <= deadline }).min(by: { tasks[$0].0 < tasks[$1].0 }) {
            let task = tasks.remove(at: index)
            now = task.0
            task.1()
        }
        now = deadline
    }
}

final class GeometrySettleTests: XCTestCase {
    func testSuppressedMoveGetsTrailingReconciliation() {
        let scheduler = TestScheduler()
        var checks = 0
        let settler = GeometrySettler(now: { scheduler.now }, schedule: scheduler.schedule) {
            checks += 1
            return false
        }
        settler.applied(needsSettle: false)
        scheduler.advance(to: 0.1)
        settler.geometryChanged()
        scheduler.advance(to: 0.39)
        XCTAssertEqual(checks, 0)
        scheduler.advance(to: 0.41)
        XCTAssertEqual(checks, 1)
    }

    func testCorrectionGetsTrailingCheckForLaterRestore() {
        let scheduler = TestScheduler()
        var checks = 0
        let settler = GeometrySettler(now: { scheduler.now }, schedule: scheduler.schedule) {
            checks += 1
            return checks == 1
        }
        settler.applied(needsSettle: true)
        scheduler.advance(to: 0.7)
        settler.geometryChanged()
        scheduler.advance(to: 0.91)
        XCTAssertEqual(checks, 2)
        scheduler.advance(to: 10)
        XCTAssertEqual(checks, 2)
    }

    func testAnimationsDebounceUntilQuiet() {
        let scheduler = TestScheduler()
        var checks = 0
        let settler = GeometrySettler(now: { scheduler.now }, schedule: scheduler.schedule) {
            checks += 1
            return false
        }
        settler.applied(needsSettle: true)
        for time in [0.1, 0.25, 0.4, 0.55, 0.7] {
            scheduler.advance(to: time)
            settler.geometryChanged()
            XCTAssertEqual(checks, 0)
        }
        scheduler.advance(to: 0.91)
        XCTAssertEqual(checks, 1)
    }

    func testNoopCheckDoesNotSuppressLaterAppRestore() {
        let scheduler = TestScheduler()
        var checks = 0
        let settler = GeometrySettler(now: { scheduler.now }, schedule: scheduler.schedule) {
            checks += 1
            return checks > 1
        }
        settler.applied(needsSettle: true)
        scheduler.advance(to: 0.51)
        settler.geometryChanged()
        scheduler.advance(to: 0.72)
        XCTAssertEqual(checks, 2)
    }

    func testNewLayoutReplacesOldDeadlineAndCancelInvalidatesWork() {
        let scheduler = TestScheduler()
        var checks = 0
        let settler = GeometrySettler(now: { scheduler.now }, schedule: scheduler.schedule) {
            checks += 1
            return false
        }
        settler.applied(needsSettle: true)
        scheduler.advance(to: 0.3)
        settler.applied(needsSettle: true)
        scheduler.advance(to: 0.6)
        XCTAssertEqual(checks, 0)
        settler.cancel()
        scheduler.advance(to: 1)
        XCTAssertEqual(checks, 0)
    }

    func testEveryLayoutSettlesLatestGeometryWithoutObserverEvents() throws {
        let (manager, window, workspace, output, scheduler) = try fixture()
        var actual = CGRect(x: 20, y: 30, width: 700, height: 500)
        var writes = 0
        window.writeFrame = { _, frame in actual = frame; writes += 1; return true }
        manager.readWindowFrame = { _ in actual }
        manager.applyAllLayouts()
        let target = window.lastKnownFrame
        actual.origin.x += 100
        scheduler.advance(to: 0.51)
        XCTAssertEqual(actual, target)
        XCTAssertEqual(writes, 2)

        scheduler.advance(to: 1)
        window.hiddenByUs = true
        output.activeWorkspace = manager.ledger.ensure(name: "2")
        manager.applyAllLayouts()
        window.hiddenByUs = false
        output.activeWorkspace = workspace
        manager.applyAllLayouts()
        actual.size.width -= 100
        scheduler.advance(to: 1.51)
        XCTAssertEqual(actual, window.lastKnownFrame)
        XCTAssertEqual(writes, 4)
        scheduler.advance(to: 10)
        XCTAssertEqual(writes, 4)
    }

    func testPendingSettleDoesNotMoveHiddenFloatingOrReleasedWindow() throws {
        for state in ["hidden", "floating", "released", "inactive"] {
            let (manager, window, _, output, scheduler) = try fixture()
            var actual = CGRect.zero
            var writes = 0
            window.writeFrame = { _, frame in actual = frame; writes += 1; return true }
            manager.readWindowFrame = { _ in actual }
            manager.applyAllLayouts()
            actual.origin.x += 100
            if state == "hidden" { window.hiddenByUs = true }
            if state == "floating" { window.isFloating = true }
            if state == "released" { manager.release(id: window.id) }
            if state == "inactive" { output.activeWorkspace = manager.ledger.ensure(name: "2") }
            scheduler.advance(to: 1)
            XCTAssertEqual(writes, 1, state)
        }
    }

    func testDistinctFinalRestoreDuringCorrectionGetsReconciled() throws {
        for sendsEvent in [true, false] {
            let (manager, window, _, _, scheduler) = try fixture()
            var actual = CGRect.zero
            var writes = 0
            window.writeFrame = { _, frame in actual = frame; writes += 1; return true }
            manager.readWindowFrame = { _ in actual }
            manager.applyAllLayouts()
            let target = window.lastKnownFrame
            actual.origin.x += 100
            scheduler.advance(to: 0.5)
            XCTAssertEqual(actual, target)
            scheduler.advance(to: 0.7)
            actual.size.width -= 200
            if sendsEvent { manager.snapBackIfDrifted(id: window.id) }
            scheduler.advance(to: 0.91)
            XCTAssertEqual(actual, target)
            XCTAssertEqual(writes, 3)
            scheduler.advance(to: 30)
            XCTAssertEqual(writes, 3)
        }
    }

    func testIdenticalDriftIsCorrectedAgainAfterQuiet() throws {
        let (manager, window, _, _, scheduler) = try fixture()
        var actual = CGRect.zero
        var writes = 0
        window.writeFrame = { _, frame in actual = frame; writes += 1; return true }
        manager.readWindowFrame = { _ in actual }
        manager.applyAllLayouts()
        let target = window.lastKnownFrame
        let drifted = target.offsetBy(dx: 100, dy: 0)
        for (index, time) in [2.0, 5.0].enumerated() {
            scheduler.advance(to: time)
            actual = drifted
            manager.snapBackIfDrifted(id: window.id)
            scheduler.advance(to: time + 1)
            XCTAssertEqual(actual, target)
            XCTAssertEqual(writes, 2 + index)
        }
    }

    func testIdenticalDriftIsCorrectedAgainAfterNewLayout() throws {
        let (manager, window, _, _, scheduler) = try fixture()
        var actual = CGRect.zero
        var writes = 0
        window.writeFrame = { _, frame in actual = frame; writes += 1; return true }
        manager.readWindowFrame = { _ in actual }
        manager.applyAllLayouts()
        let target = window.lastKnownFrame
        let drifted = target.offsetBy(dx: 100, dy: 0)
        scheduler.advance(to: 0.1)
        actual = drifted
        manager.snapBackIfDrifted(id: window.id)
        scheduler.advance(to: 0.95)
        XCTAssertEqual(actual, target)
        XCTAssertEqual(writes, 2)
        manager.applyAllLayouts()
        XCTAssertEqual(writes, 3)
        scheduler.advance(to: 1.05)
        actual = drifted
        manager.snapBackIfDrifted(id: window.id)
        scheduler.advance(to: 2)
        XCTAssertEqual(actual, target)
        XCTAssertEqual(writes, 4)
    }

    func testDelayedMinimumSizeRefusalIsBoundedAndDistinctDragStillSnaps() throws {
        let (manager, window, _, _, scheduler) = try fixture()
        var actual = CGRect.zero
        var writes = 0
        var refuses = true
        window.writeFrame = { _, frame in
            actual = frame
            writes += 1
            if refuses {
                scheduler.schedule(after: 0.41) {
                    actual.size.width = frame.width + 100
                    manager.snapBackIfDrifted(id: window.id)
                }
            }
            return true
        }
        manager.readWindowFrame = { _ in actual }
        manager.applyAllLayouts()
        scheduler.advance(to: 30)
        XCTAssertEqual(writes, 2)
        refuses = false
        actual.origin.x += 200
        manager.snapBackIfDrifted(id: window.id)
        scheduler.advance(to: 31)
        XCTAssertEqual(actual, window.lastKnownFrame)
        XCTAssertEqual(writes, 3)
        actual.origin.x += 200
        manager.snapBackIfDrifted(id: window.id)
        scheduler.advance(to: 32)
        XCTAssertEqual(actual, window.lastKnownFrame)
        XCTAssertEqual(writes, 4)
    }

    func testAlternatingRefusalIsBoundedAndLaterMoveRegainsBudget() throws {
        for sendsEvents in [false, true] {
            let (manager, window, _, _, scheduler) = try fixture()
            var actual = CGRect.zero
            var writes = 0
            var refuses = true
            window.writeFrame = { _, frame in
                writes += 1
                actual = frame
                guard refuses else { return true }
                actual.size.width += writes % 2 == 0 ? 110 : 100
                if sendsEvents {
                    scheduler.schedule(after: 0.3) { manager.snapBackIfDrifted(id: window.id) }
                }
                return true
            }
            manager.readWindowFrame = { _ in actual }
            manager.applyAllLayouts()
            scheduler.advance(to: 30)
            XCTAssertEqual(writes, 1 + GeometrySettler.correctionBudget, "events: \(sendsEvents)")
            refuses = false
            actual.origin.x += 200
            manager.snapBackIfDrifted(id: window.id)
            scheduler.advance(to: 31)
            XCTAssertEqual(actual, window.lastKnownFrame, "events: \(sendsEvents)")
            XCTAssertEqual(writes, 2 + GeometrySettler.correctionBudget, "events: \(sendsEvents)")
        }
    }

    func testExternalTabFocusReplacesStaleSettleTargetWithoutGeometryEvent() throws {
        for layout in [Layout.tabbed, .stacking] {
            let (manager, first, workspace, _, scheduler) = try fixture()
            let second = ManagedWindow(element: AXUIElementCreateApplication(getpid()), pid: getpid(), id: 990002,
                                       appName: "Zen", title: "", bundleID: "app.zen-browser.zen")
            let secondContainer = Container(kind: .window(second))
            workspace.tree.add(secondContainer)
            manager.windowsByID[second.id] = second
            manager.containerByWindowID[second.id] = secondContainer
            workspace.tree.layout = layout
            workspace.tree.bumpFocus(manager.containerByWindowID[first.id]!)
            var frames: [CGWindowID: CGRect] = [:]
            first.writeFrame = { _, frame in frames[first.id] = frame; return true }
            second.writeFrame = { _, frame in frames[second.id] = frame; return true }
            manager.readWindowFrame = { element in
                element === second.element ? frames[second.id] : frames[first.id]
            }
            manager.systemFocusProvider = { SystemFocusSnapshot(pid: second.pid, windowID: second.id) }
            manager.applyAllLayouts()
            XCTAssertEqual(second.lastKnownFrame.minX, -10000)
            scheduler.advance(to: 0.1)
            frames[second.id] = first.lastKnownFrame
            manager.handleExternalFocus(windowID: second.id)
            scheduler.advance(to: 1)
            XCTAssertGreaterThan(second.lastKnownFrame.minX, -10000)
            XCTAssertEqual(frames[second.id], second.lastKnownFrame)
            XCTAssertEqual(first.lastKnownFrame.minX, -10000)
        }
    }

    func testCommandFocusSyncSelectsParkedTabBeforeFocusCallback() throws {
        let (manager, first, workspace, _, scheduler) = try fixture()
        let second = ManagedWindow(element: AXUIElementCreateApplication(getpid()), pid: getpid(), id: 990002,
                                   appName: "Zen", title: "", bundleID: "app.zen-browser.zen")
        let secondContainer = Container(kind: .window(second))
        workspace.tree.add(secondContainer)
        manager.windowsByID[second.id] = second
        manager.containerByWindowID[second.id] = secondContainer
        workspace.tree.layout = .tabbed
        workspace.tree.bumpFocus(manager.containerByWindowID[first.id]!)
        manager.focused = manager.containerByWindowID[first.id]
        var frames: [CGWindowID: CGRect] = [:]
        var writes = 0
        first.writeFrame = { _, frame in frames[first.id] = frame; writes += 1; return true }
        second.writeFrame = { _, frame in frames[second.id] = frame; writes += 1; return true }
        manager.readWindowFrame = { element in
            element === second.element ? frames[second.id] : frames[first.id]
        }
        manager.systemFocusProvider = { SystemFocusSnapshot(pid: second.pid, windowID: second.id) }
        manager.applyAllLayouts()
        XCTAssertEqual(second.lastKnownFrame.minX, -10000)
        scheduler.advance(to: 0.1)
        frames[second.id] = first.lastKnownFrame
        manager.setFloating(false)
        XCTAssertTrue(manager.focused === secondContainer)
        XCTAssertGreaterThan(second.lastKnownFrame.minX, -10000)
        let writesAfterSync = writes
        manager.handleExternalFocus(windowID: second.id)
        manager.setFloating(false)
        XCTAssertEqual(writes, writesAfterSync)
        scheduler.advance(to: 1)
        XCTAssertGreaterThan(second.lastKnownFrame.minX, -10000)
        XCTAssertEqual(frames[second.id], second.lastKnownFrame)
        XCTAssertEqual(first.lastKnownFrame.minX, -10000)
    }

    func testModeToggleSelectsParkedTileWithoutGeometryEvent() throws {
        for layout in [Layout.tabbed, .stacking] {
            let (manager, tiled, workspace, _, scheduler) = try fixture()
            let floating = ManagedWindow(element: AXUIElementCreateApplication(getpid()), pid: getpid(), id: 990002,
                                         appName: "Zen", title: "", bundleID: "app.zen-browser.zen")
            let floatingContainer = Container(kind: .window(floating))
            workspace.tree.add(floatingContainer)
            manager.windowsByID[floating.id] = floating
            manager.containerByWindowID[floating.id] = floatingContainer
            floating.isFloating = true
            floating.savedFloatingFrame = CGRect(x: 100, y: 100, width: 600, height: 400)
            manager.floatingWindows.insert(floating.id)
            workspace.tree.layout = layout
            workspace.tree.bumpFocus(floatingContainer)
            manager.focused = floatingContainer
            var frames: [CGWindowID: CGRect] = [:]
            tiled.writeFrame = { _, frame in frames[tiled.id] = frame; return true }
            floating.writeFrame = { _, frame in frames[floating.id] = frame; return true }
            manager.readWindowFrame = { element in
                element === floating.element ? frames[floating.id] : frames[tiled.id]
            }
            manager.systemFocusProvider = { SystemFocusSnapshot(pid: tiled.pid, windowID: tiled.id) }
            manager.applyAllLayouts()
            XCTAssertEqual(tiled.lastKnownFrame.minX, -10000, "\(layout)")
            scheduler.advance(to: 0.1)
            manager.focusModeToggle()
            XCTAssertTrue(manager.focused === manager.containerByWindowID[tiled.id], "\(layout)")
            frames[tiled.id] = CGRect(x: 40, y: 60, width: 900, height: 700)
            manager.handleExternalFocus(windowID: tiled.id)
            scheduler.advance(to: 1)
            XCTAssertGreaterThan(tiled.lastKnownFrame.minX, -10000, "\(layout)")
            XCTAssertEqual(frames[tiled.id], tiled.lastKnownFrame, "\(layout)")
            XCTAssertEqual(frames[floating.id], floating.savedFloatingFrame, "\(layout)")
        }
    }

    private func fixture() throws -> (WindowManager, ManagedWindow, Workspace, Output, TestScheduler) {
        guard let screen = NSScreen.screens.first else { throw XCTSkip("Requires a display") }
        let scheduler = TestScheduler()
        let manager = WindowManager()
        manager.scheduleAfter = scheduler.schedule
        manager.geometryNow = { scheduler.now }
        let workspace = manager.ledger.ensure(name: "1")
        let output = Output(screen: screen, id: 1)
        workspace.output = output
        output.activeWorkspace = workspace
        manager.outputs = [output]
        manager.ledger.setCurrent(workspace)
        let window = ManagedWindow(element: AXUIElementCreateApplication(getpid()), pid: getpid(), id: 990001,
                                   appName: "Zen", title: "", bundleID: "app.zen-browser.zen")
        let container = Container(kind: .window(window))
        workspace.tree.add(container)
        manager.windowsByID[window.id] = window
        manager.containerByWindowID[window.id] = container
        return (manager, window, workspace, output, scheduler)
    }
}
