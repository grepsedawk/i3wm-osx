import AppKit
import ApplicationServices
import XCTest
@testable import i3wm_osx

final class StickyPictureInPictureTests: XCTestCase {
    func testPictureInPictureAutoFloatsAndSticksWithoutAutoTilingOnZen() throws {
        for title in ["Picture-in-Picture", "Picture in Picture"] {
            let (manager, scheduler) = try fixture()
            manager.readWindowSubrole = { _ in kAXDialogSubrole }
            let pip = manager.adopt(
                entry(id: 991001, pid: 4201, title: title, subrole: kAXDialogSubrole),
                into: manager.currentWorkspace()
            )!
            defer { stopObserving(manager) }

            XCTAssertTrue(pip.isFloating, title)
            XCTAssertTrue(pip.isSticky, title)
            XCTAssertFalse(pip.automaticallyFloatedDialog, title)
            XCTAssertTrue(manager.floatingWindows.contains(pip.id), title)

            manager.readWindowSubrole = { _ in kAXStandardWindowSubrole }
            XCTAssertFalse(manager.reconcileAutomaticFloating(pip), title)
            scheduler.advance(to: 3)
            XCTAssertTrue(pip.isFloating, title)
            XCTAssertTrue(pip.isSticky, title)
        }

        let (manager, _) = try fixture()
        let tutorial = manager.adopt(
            entry(id: 991002, pid: 4202, title: "YouTube — Picture-in-Picture tutorial", subrole: kAXStandardWindowSubrole),
            into: manager.currentWorkspace()
        )!
        defer { stopObserving(manager) }

        XCTAssertFalse(tutorial.isFloating)
        XCTAssertFalse(tutorial.isSticky)
    }

    func testLateTitleChangeToPictureInPicturePromotesWindowToFloatingAndSticky() throws {
        let (manager, _) = try fixture()
        var currentTitle = ""
        var currentFrame = CGRect(x: 900, y: 500, width: 420, height: 240)
        manager.readWindowTitle = { _ in currentTitle }
        manager.readWindowFrame = { _ in currentFrame }

        let window = manager.adopt(
            entry(id: 991010, pid: 4210, title: "", subrole: kAXStandardWindowSubrole),
            into: manager.currentWorkspace()
        )!
        defer { stopObserving(manager) }

        XCTAssertFalse(window.isFloating)
        XCTAssertFalse(window.isSticky)

        currentTitle = "Picture-in-Picture"
        currentFrame = CGRect(x: 1100, y: 600, width: 420, height: 240)
        manager.handleTitleChanged(id: window.id)

        XCTAssertTrue(window.isFloating)
        XCTAssertTrue(window.isSticky)
        XCTAssertFalse(window.automaticallyFloatedDialog)
        XCTAssertTrue(manager.floatingWindows.contains(window.id))
        XCTAssertEqual(window.savedFloatingFrame, currentFrame)
    }

    func testWorkspaceSwitchKeepsStickyPiPVisibleAndParksSharedPIDSiblingInsteadOfHidingApp() throws {
        let (manager, _) = try fixture()
        let ws1 = manager.currentWorkspace()
        let ws2 = manager.ledger.ensure(name: "2")
        ws2.output = manager.outputs[0]
        let ws3 = manager.ledger.ensure(name: "3")
        ws3.output = manager.outputs[0]

        let zenMainElem = AXUIElementCreateApplication(10001)
        let zenPiPElem = AXUIElementCreateApplication(10002)
        let editorElem = AXUIElementCreateApplication(10003)

        var frames: [CGWindowID: CGRect] = [
            991021: CGRect(x: 0, y: 0, width: 1200, height: 800),
            991022: CGRect(x: 1100, y: 600, width: 400, height: 225),
            991023: CGRect(x: 0, y: 0, width: 1200, height: 800),
        ]
        var hiddenCalls: [(pid_t, Bool)] = []
        var parkedPositions: [CGPoint] = []

        manager.setAppHidden = { pid, hidden in hiddenCalls.append((pid, hidden)) }
        manager.readWindowFrame = { elem in
            if CFEqual(elem, zenPiPElem) { return frames[991022] }
            if CFEqual(elem, zenMainElem) { return frames[991021] }
            return frames[991023]
        }
        manager.writeWindowPosition = { elem, pos in
            if CFEqual(elem, zenMainElem) { parkedPositions.append(pos) }
            return true
        }

        let zenPID = getpid()
        let editorPID: pid_t = 1

        let zenMain = manager.adopt(
            DiscoveredWindow(pid: zenPID, element: zenMainElem, id: 991021, title: "Zen", subrole: kAXStandardWindowSubrole, frame: frames[991021]),
            into: ws1
        )!
        let zenPiP = manager.adopt(
            DiscoveredWindow(pid: zenPID, element: zenPiPElem, id: 991022, title: "Picture-in-Picture", subrole: kAXDialogSubrole, frame: frames[991022]),
            into: ws1
        )!
        let editor = manager.adopt(
            DiscoveredWindow(pid: editorPID, element: editorElem, id: 991023, title: "Editor", subrole: kAXStandardWindowSubrole, frame: frames[991023]),
            into: ws2
        )!
        defer { stopObserving(manager) }

        manager.switchWorkspace(name: "2")

        XCTAssertTrue(manager.workspaceContaining(manager.containerByWindowID[zenPiP.id]!) === ws2)
        XCTAssertFalse(zenPiP.hiddenByUs)
        XCTAssertTrue(zenMain.hiddenByUs)
        XCTAssertFalse(hiddenCalls.contains { $0.0 == zenPID && $0.1 == true })
        XCTAssertTrue(parkedPositions.contains(CGPoint(x: -30000, y: -30000)))
        XCTAssertTrue(manager.focused === manager.containerByWindowID[editor.id])

        let draggedFrame = CGRect(x: 100, y: 120, width: 480, height: 270)
        frames[991022] = draggedFrame
        manager.updateFloatingFrameIfNeeded(id: zenPiP.id)

        manager.switchWorkspace(name: "3")

        XCTAssertTrue(manager.workspaceContaining(manager.containerByWindowID[zenPiP.id]!) === ws3)
        XCTAssertFalse(zenPiP.hiddenByUs)
        XCTAssertEqual(zenPiP.savedFloatingFrame, draggedFrame)
        XCTAssertEqual(zenPiP.lastKnownFrame, draggedFrame)
        XCTAssertTrue(manager.focused === ws3.tree)
    }

    func testStickyCommandsForWindowRulesAndUnfloatClearsSticky() throws {
        let parsed = CommandParser.parse("sticky enable; sticky disable; sticky toggle")
        XCTAssertEqual(parsed.count, 3)
        guard case .stickyEnable = parsed[0],
              case .stickyDisable = parsed[1],
              case .stickyToggle = parsed[2] else {
            return XCTFail("Expected sticky commands to parse")
        }

        let (manager, _) = try fixture()
        let tiled = manager.adopt(
            entry(id: 991031, pid: 4251, title: "Notes", subrole: kAXStandardWindowSubrole),
            into: manager.currentWorkspace()
        )!
        defer { stopObserving(manager) }

        manager.setSticky(true)
        XCTAssertTrue(tiled.isFloating)
        XCTAssertTrue(tiled.isSticky)
        XCTAssertTrue(manager.floatingWindows.contains(tiled.id))

        manager.setSticky(false)
        XCTAssertTrue(tiled.isFloating)
        XCTAssertFalse(tiled.isSticky)

        manager.toggleSticky()
        XCTAssertTrue(tiled.isFloating)
        XCTAssertTrue(tiled.isSticky)

        manager.setFloating(false)
        XCTAssertFalse(tiled.isFloating)
        XCTAssertFalse(tiled.isSticky)
        XCTAssertFalse(manager.floatingWindows.contains(tiled.id))

        manager.config.forWindow = [
            ForWindowRule(criteria: ["title": "^Picture-in-Picture$"], command: "floating disable"),
        ]
        let noFloatPiP = manager.adopt(
            entry(id: 991032, pid: 4252, title: "Picture-in-Picture", subrole: kAXDialogSubrole),
            into: manager.currentWorkspace()
        )!
        XCTAssertFalse(noFloatPiP.isFloating)
        XCTAssertFalse(noFloatPiP.isSticky)

        manager.config.forWindow = [
            ForWindowRule(criteria: ["title": "^Picture-in-Picture$"], command: "sticky disable"),
        ]
        let noStickPiP = manager.adopt(
            entry(id: 991033, pid: 4253, title: "Picture-in-Picture", subrole: kAXDialogSubrole),
            into: manager.currentWorkspace()
        )!
        XCTAssertTrue(noStickPiP.isFloating)
        XCTAssertFalse(noStickPiP.isSticky)
    }

    func testRestartSnapshotPersistsStickyAndUpgradesLegacyPiP() throws {
        let (manager, _) = try fixture()
        let ws1 = manager.currentWorkspace()
        let ws2 = manager.ledger.ensure(name: "2")
        ws2.output = manager.outputs[0]

        let main = manager.adopt(
            entry(id: 991041, pid: 4261, title: "Zen", subrole: kAXStandardWindowSubrole),
            into: ws1
        )!
        let pip = manager.adopt(
            entry(id: 991042, pid: 4261, title: "Picture-in-Picture", subrole: kAXDialogSubrole),
            into: ws1
        )!
        defer { stopObserving(manager) }

        let snapshot = RestartState.capture(manager)
        let encoded = try JSONEncoder().encode(snapshot)
        var decoded = try JSONDecoder().decode(RestartSnapshot.self, from: encoded)
        XCTAssertEqual(decoded.windowState.first(where: { $0.id == UInt32(pip.id) })?.isSticky, true)
        XCTAssertEqual(decoded.windowState.first(where: { $0.id == UInt32(main.id) })?.isSticky, false)

        pip.isSticky = false
        pip.isFloating = false
        decoded.outputs = [SavedOutputAssignment(outputID: 1, activeWorkspace: "2")]
        decoded.current = "2"
        manager.applyRestoreSnapshot(decoded)
        XCTAssertTrue(pip.isSticky)
        XCTAssertTrue(pip.isFloating)
        XCTAssertTrue(manager.workspaceContaining(manager.containerByWindowID[pip.id]!) === ws2)

        let legacyJSON = Data("""
        {"id":991042,"isFloating":false,"fullscreen":false}
        """.utf8)
        let legacyState = try JSONDecoder().decode(SavedWindowState.self, from: legacyJSON)
        XCTAssertNil(legacyState.isSticky)

        let pipLeaf = manager.containerByWindowID[pip.id]!
        pipLeaf.parent?.remove(pipLeaf)
        ws1.tree.add(pipLeaf)
        var legacySnap = RestartState.capture(manager)
        legacySnap.outputs = [SavedOutputAssignment(outputID: 1, activeWorkspace: "2")]
        legacySnap.current = "2"
        if let idx = legacySnap.windowState.firstIndex(where: { $0.id == UInt32(pip.id) }) {
            legacySnap.windowState[idx] = legacyState
        }
        pip.isSticky = false
        pip.isFloating = false
        manager.applyRestoreSnapshot(legacySnap)
        XCTAssertTrue(pip.isSticky)
        XCTAssertTrue(pip.isFloating)
        XCTAssertTrue(manager.workspaceContaining(manager.containerByWindowID[pip.id]!) === ws2)
    }

    func testSmartGapsIgnoresFloatingPiPWindow() throws {
        let (manager, _) = try fixture()
        let ws = manager.currentWorkspace()
        let tiled = manager.adopt(
            entry(id: 991051, pid: 4271, title: "Ghostty", subrole: kAXStandardWindowSubrole),
            into: ws
        )!
        let pip = manager.adopt(
            entry(id: 991052, pid: 4272, title: "Picture-in-Picture", subrole: kAXDialogSubrole),
            into: ws
        )!
        defer { stopObserving(manager) }

        XCTAssertTrue(pip.isFloating)
        let context = LayoutContext(innerGap: 8, outerGap: 12, smartGaps: true, barInset: 0, barAtBottom: false)
        let area = CGRect(x: 0, y: 0, width: 1200, height: 800)
        LayoutEngine.compute(workspace: ws.tree, in: area, ctx: context)
        XCTAssertEqual(manager.containerByWindowID[tiled.id]!.rect, area)

        let secondTiled = manager.adopt(
            entry(id: 991053, pid: 4273, title: "Zen", subrole: kAXStandardWindowSubrole),
            into: ws
        )!
        LayoutEngine.compute(workspace: ws.tree, in: area, ctx: context)
        XCTAssertEqual(manager.containerByWindowID[tiled.id]!.rect.minX, 12, accuracy: 0.001)
        XCTAssertEqual(manager.containerByWindowID[secondTiled.id]!.rect.maxX, 1188, accuracy: 0.001)
    }

    func testFloatingLayerOverlayAutoFloatsAndSticksRegardlessOfTitle() throws {
        let (manager, _) = try fixture()
        manager.readWindowLayer = { id in id == 991061 ? 3 : 0 }
        let overlay = manager.adopt(
            entry(id: 991061, pid: 4281, title: "ChatGPT", subrole: kAXDialogSubrole),
            into: manager.currentWorkspace()
        )!
        let normal = manager.adopt(
            entry(id: 991062, pid: 4282, title: "ChatGPT", subrole: kAXStandardWindowSubrole),
            into: manager.currentWorkspace()
        )!
        defer { stopObserving(manager) }

        XCTAssertTrue(overlay.isFloating)
        XCTAssertTrue(overlay.isSticky)
        XCTAssertFalse(overlay.automaticallyFloatedDialog)
        XCTAssertFalse(normal.isFloating)
        XCTAssertFalse(normal.isSticky)
    }

    func testUnmanagedFloatingOverlayPreventsAppHideOnWorkspaceSwitch() throws {
        let (manager, _) = try fixture()
        let ws1 = manager.currentWorkspace()
        let ws2 = manager.ledger.ensure(name: "2")
        ws2.output = manager.outputs[0]

        let pid = getpid()
        let chatElem = AXUIElementCreateApplication(10011)
        var hiddenCalls: [(pid_t, Bool)] = []
        var parkedPositions: [CGPoint] = []
        manager.setAppHidden = { p, hidden in hiddenCalls.append((p, hidden)) }
        manager.writeWindowPosition = { elem, pos in
            if CFEqual(elem, chatElem) { parkedPositions.append(pos) }
            return true
        }
        func cgEntry(id: CGWindowID, layer: Int, alpha: Double, frame: CGRect) -> [String: Any] {
            [
                kCGWindowOwnerPID as String: pid,
                kCGWindowNumber as String: id,
                kCGWindowLayer as String: layer,
                kCGWindowAlpha as String: alpha,
                kCGWindowBounds as String: frame.dictionaryRepresentation,
            ]
        }
        manager.onscreenWindowList = {
            [cgEntry(id: 999999, layer: 3, alpha: 1, frame: CGRect(x: 100, y: 100, width: 180, height: 180))]
        }

        let main = manager.adopt(
            DiscoveredWindow(
                pid: pid,
                element: chatElem,
                id: 991071,
                title: "ChatGPT",
                subrole: kAXStandardWindowSubrole,
                frame: CGRect(x: 0, y: 0, width: 1200, height: 800)
            ),
            into: ws1
        )!
        defer { stopObserving(manager) }

        manager.switchWorkspace(name: "2")

        XCTAssertTrue(main.hiddenByUs)
        XCTAssertFalse(hiddenCalls.contains { $0.0 == pid && $0.1 == true })
        XCTAssertTrue(parkedPositions.contains(CGPoint(x: -30000, y: -30000)))

        XCTAssertFalse(WindowManager.hasUnmanagedFloatingOverlay(
            pid: pid,
            excluding: [],
            in: [cgEntry(id: 1, layer: 25, alpha: 1, frame: CGRect(x: 0, y: 0, width: 24, height: 37))]
        ))
        XCTAssertFalse(WindowManager.hasUnmanagedFloatingOverlay(
            pid: pid,
            excluding: [],
            in: [cgEntry(id: 2, layer: 3, alpha: 0, frame: CGRect(x: 0, y: 0, width: 180, height: 180))]
        ))
        XCTAssertFalse(WindowManager.hasUnmanagedFloatingOverlay(
            pid: pid,
            excluding: [],
            in: [cgEntry(id: 3, layer: 0, alpha: 1, frame: CGRect(x: 0, y: 0, width: 180, height: 180))]
        ))
        XCTAssertTrue(WindowManager.hasUnmanagedFloatingOverlay(
            pid: pid,
            excluding: [],
            in: [cgEntry(id: 4, layer: 3, alpha: 1, frame: CGRect(x: 0, y: 0, width: 180, height: 180))]
        ))
        XCTAssertTrue(WindowManager.hasUnmanagedFloatingOverlay(
            pid: pid,
            excluding: [],
            in: [cgEntry(id: 5, layer: 25, alpha: 1, frame: CGRect(x: 0, y: 0, width: 180, height: 180))]
        ))
    }

    private func fixture() throws -> (WindowManager, TestScheduler) {
        guard let screen = NSScreen.screens.first else { throw XCTSkip("Requires a display") }
        let manager = WindowManager()
        let scheduler = TestScheduler()
        manager.scheduleAfter = scheduler.schedule
        manager.geometryNow = { scheduler.now }
        manager.bundleIDForPID = { _ in "app.zen-browser.zen" }
        manager.readWindowLayer = { _ in 0 }
        manager.onscreenWindowList = { [] }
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

    private func entry(id: CGWindowID, pid: pid_t, title: String, subrole: String?) -> DiscoveredWindow {
        DiscoveredWindow(
            pid: pid,
            element: AXUIElementCreateApplication(pid_t(id)),
            id: id,
            title: title,
            subrole: subrole,
            frame: CGRect(x: 30, y: 40, width: 400, height: 225)
        )
    }

    private func stopObserving(_ manager: WindowManager) {
        for observer in manager.observers.values {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
        }
        manager.observers.removeAll()
    }
}
