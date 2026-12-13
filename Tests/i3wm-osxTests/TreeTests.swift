import ApplicationServices
import CoreGraphics
import XCTest
@testable import i3wm_osx

final class TreeTests: XCTestCase {
    private let context = LayoutContext(innerGap: 0, outerGap: 0, smartGaps: false, barInset: 0, barAtBottom: false)

    func testTabbedFocusPlacesOnlyActiveSubtreeOnscreen() {
        let workspace = Container(kind: .workspace)
        workspace.layout = .tabbed
        let first = Container(kind: .split)
        let second = Container(kind: .split)
        let nested = Container(kind: .split)
        workspace.add(first)
        workspace.add(second)
        first.add(nested)
        first.bumpFocus(nested)
        let available = CGRect(x: 50, y: 100, width: 400, height: 300)
        let visible = CGRect(x: 50, y: 122, width: 400, height: 278)
        let parked = CGRect(x: -10000, y: -10000, width: 400, height: 278)

        LayoutEngine.compute(workspace: workspace, in: available, ctx: context)
        XCTAssertEqual(first.rect, visible)
        XCTAssertEqual(nested.rect, visible)
        XCTAssertEqual(second.rect, parked)
        XCTAssertTrue(workspace.deepestFocusedLeaf() === nested)

        workspace.bumpFocus(second)
        LayoutEngine.compute(workspace: workspace, in: available, ctx: context)
        XCTAssertEqual(first.rect, parked)
        XCTAssertEqual(nested.rect, parked)
        XCTAssertEqual(second.rect, visible)
        XCTAssertTrue(workspace.deepestFocusedLeaf() === second)
    }

    func testTabbedShortContainerPreservesNegativeHeight() {
        let workspace = Container(kind: .workspace)
        workspace.layout = .tabbed
        let child = Container(kind: .split)
        workspace.add(child)
        LayoutEngine.compute(workspace: workspace, in: CGRect(x: 0, y: 0, width: 100, height: 10), ctx: context)
        XCTAssertEqual(child.rect.size.height, -12)
    }

    func testStackedLayoutOverlapsAllChildrenInFullRect() {
        let workspace = Container(kind: .workspace)
        workspace.layout = .stacking
        let first = Container(kind: .split)
        first.layout = .splitH
        let left = Container(kind: .split)
        let right = Container(kind: .split)
        let second = Container(kind: .split)
        workspace.add(first)
        workspace.add(second)
        first.add(left)
        first.add(right)
        first.bumpFocus(left)
        workspace.bumpFocus(first)

        let available = CGRect(x: 50, y: 100, width: 400, height: 300)
        let leftHalf = CGRect(x: 50, y: 100, width: 200, height: 300)
        let rightHalf = CGRect(x: 250, y: 100, width: 200, height: 300)

        LayoutEngine.compute(workspace: workspace, in: available, ctx: context)
        XCTAssertEqual(first.rect, available)
        XCTAssertEqual(second.rect, available)
        XCTAssertEqual(left.rect, leftHalf)
        XCTAssertEqual(right.rect, rightHalf)
        XCTAssertTrue(workspace.deepestFocusedLeaf() === left)

        workspace.bumpFocus(second)
        LayoutEngine.compute(workspace: workspace, in: available, ctx: context)
        XCTAssertEqual(first.rect, available)
        XCTAssertEqual(second.rect, available)
        XCTAssertEqual(left.rect, leftHalf)
        XCTAssertEqual(right.rect, rightHalf)
        XCTAssertTrue(workspace.deepestFocusedLeaf() === second)
    }

    func testStackedShortContainerPreservesHeight() {
        let workspace = Container(kind: .workspace)
        workspace.layout = .stacking
        let child = Container(kind: .split)
        workspace.add(child)
        LayoutEngine.compute(workspace: workspace, in: CGRect(x: 0, y: 0, width: 100, height: 10), ctx: context)
        XCTAssertEqual(child.rect.size.height, 10)
    }

    func testChildrenInFocusOrderPlacesMostRecentlyFocusedLast() {
        let parent = Container(kind: .split)
        parent.layout = .stacking
        let first = Container(kind: .split)
        let second = Container(kind: .split)
        let third = Container(kind: .split)
        parent.add(first)
        parent.add(second)
        parent.add(third)
        XCTAssertEqual(parent.childrenInFocusOrder.map(\.id), [first.id, second.id, third.id])

        parent.bumpFocus(first)
        XCTAssertEqual(parent.childrenInFocusOrder.map(\.id), [second.id, third.id, first.id])

        parent.bumpFocus(second)
        XCTAssertEqual(parent.childrenInFocusOrder.map(\.id), [third.id, first.id, second.id])

        parent.focusOrder = [999_999, third.id, first.id]
        XCTAssertEqual(parent.childrenInFocusOrder.map(\.id), [second.id, third.id, first.id])

        parent.remove(third)
        XCTAssertEqual(parent.childrenInFocusOrder.map(\.id), [second.id, first.id])
    }

    func testFocusFallsBackAfterRememberedChildIsRemoved() {
        let workspace = Container(kind: .workspace)
        let first = Container(kind: .split)
        let second = Container(kind: .split)
        workspace.add(first)
        workspace.add(second)
        workspace.bumpFocus(first)
        XCTAssertTrue(workspace.deepestFocusedLeaf() === first)
        workspace.remove(first)
        XCTAssertTrue(workspace.deepestFocusedLeaf() === second)
        workspace.remove(second)
        XCTAssertTrue(workspace.deepestFocusedLeaf() === workspace)
    }

    func testDirectionalNeighborNavigatesAndWrapsInsideStack() {
        let mgr = WindowManager()
        let stack = Container(kind: .workspace)
        stack.layout = .stacking
        let a = Container(kind: .split)
        let b = Container(kind: .split)
        let c = Container(kind: .split)
        stack.add(a)
        stack.add(b)
        stack.add(c)

        XCTAssertTrue(mgr.neighbor(of: a, direction: .down) === b)
        XCTAssertTrue(mgr.neighbor(of: b, direction: .down) === c)
        XCTAssertTrue(mgr.neighbor(of: c, direction: .down) === a)
        XCTAssertTrue(mgr.neighbor(of: a, direction: .up) === c)
        XCTAssertTrue(mgr.neighbor(of: c, direction: .up) === b)
        XCTAssertTrue(mgr.neighbor(of: b, direction: .up) === a)

        let singleStack = Container(kind: .workspace)
        singleStack.layout = .stacking
        let only = Container(kind: .split)
        singleStack.add(only)
        XCTAssertNil(mgr.neighbor(of: only, direction: .down))
        XCTAssertNil(mgr.neighbor(of: only, direction: .up))
    }

    func testDirectionalNeighborEscapesStackIntoOuterVerticalSplitBeforeWrapping() {
        let mgr = WindowManager()
        let root = Container(kind: .workspace)
        root.layout = .splitV
        let stack1 = Container(kind: .split)
        stack1.layout = .stacking
        let stack2 = Container(kind: .split)
        stack2.layout = .stacking
        let a = Container(kind: .split)
        let b = Container(kind: .split)
        let c = Container(kind: .split)
        let d = Container(kind: .split)
        root.add(stack1)
        root.add(stack2)
        stack1.add(a)
        stack1.add(b)
        stack2.add(c)
        stack2.add(d)

        XCTAssertTrue(mgr.neighbor(of: b, direction: .down) === stack2)
        XCTAssertTrue(mgr.neighbor(of: c, direction: .up) === stack1)
        XCTAssertTrue(mgr.neighbor(of: d, direction: .down) === c)
        XCTAssertTrue(mgr.neighbor(of: a, direction: .up) === b)
    }

    func testDirectionalNeighborNavigatesNestedHorizontalSplitInsideStack() {
        let mgr = WindowManager()
        let stack = Container(kind: .workspace)
        stack.layout = .stacking
        let a = Container(kind: .split)
        let row = Container(kind: .split)
        row.layout = .splitH
        let b = Container(kind: .split)
        let c = Container(kind: .split)
        stack.add(a)
        stack.add(row)
        row.add(b)
        row.add(c)

        XCTAssertTrue(mgr.neighbor(of: b, direction: .up) === a)
        XCTAssertTrue(mgr.neighbor(of: b, direction: .down) === a)
        XCTAssertTrue(mgr.neighbor(of: b, direction: .right) === c)
        XCTAssertTrue(mgr.neighbor(of: c, direction: .left) === b)
    }

    func testDirectionalNeighborSkipsFloatingWindowsInStack() {
        let mgr = WindowManager()
        let stack = Container(kind: .workspace)
        stack.layout = .stacking
        let a = makeWindowContainer(id: 1001)
        let floating = makeWindowContainer(id: 1002, floating: true)
        let b = makeWindowContainer(id: 1003)
        stack.add(a)
        stack.add(floating)
        stack.add(b)

        XCTAssertTrue(mgr.neighbor(of: a, direction: .down) === b)
        XCTAssertTrue(mgr.neighbor(of: a, direction: .up) === b)
        XCTAssertTrue(mgr.neighbor(of: b, direction: .up) === a)
        XCTAssertTrue(mgr.neighbor(of: b, direction: .down) === a)
    }

    func testDirectionalNeighborDoesNotWrapInSplitLayouts() {
        let mgr = WindowManager()
        let splitV = Container(kind: .workspace)
        splitV.layout = .splitV
        let top = Container(kind: .split)
        let bottom = Container(kind: .split)
        splitV.add(top)
        splitV.add(bottom)

        XCTAssertNil(mgr.neighbor(of: top, direction: .up))
        XCTAssertNil(mgr.neighbor(of: bottom, direction: .down))

        let splitH = Container(kind: .workspace)
        splitH.layout = .splitH
        let left = Container(kind: .split)
        let right = Container(kind: .split)
        splitH.add(left)
        splitH.add(right)

        XCTAssertNil(mgr.neighbor(of: left, direction: .left))
        XCTAssertNil(mgr.neighbor(of: right, direction: .right))
    }

    func testActiveVisibleWindowsFiltersInactiveTabAndStackBranches() {
        let root = Container(kind: .workspace)
        root.layout = .splitH

        let stack = Container(kind: .split)
        stack.layout = .stacking
        let inactiveStack = makeWindowContainer(id: 3001)
        let activeStack = makeWindowContainer(id: 3002)
        stack.add(inactiveStack)
        stack.add(activeStack)
        stack.bumpFocus(activeStack)

        let tabbed = Container(kind: .split)
        tabbed.layout = .tabbed
        let inactiveTab = makeWindowContainer(id: 3003)
        let nestedSplit = Container(kind: .split)
        nestedSplit.layout = .splitV
        let topPane = makeWindowContainer(id: 3004)
        let bottomPane = makeWindowContainer(id: 3005)
        tabbed.add(inactiveTab)
        tabbed.add(nestedSplit)
        nestedSplit.add(topPane)
        nestedSplit.add(bottomPane)
        tabbed.bumpFocus(nestedSplit)

        root.add(stack)
        root.add(tabbed)

        XCTAssertEqual(root.activeVisibleWindows().map(\.id), [3002, 3004, 3005])
    }

    func testDirectionalMoveReordersWithinStackSkippingFloating() {
        let mgr = WindowManager()
        let ws = mgr.ledger.ensure(name: "1")
        mgr.ledger.setCurrent(ws)
        ws.tree.layout = .stacking

        let a = makeWindowContainer(id: 3101)
        let floating = makeWindowContainer(id: 3102, floating: true)
        let b = makeWindowContainer(id: 3103)
        ws.tree.add(a)
        ws.tree.add(floating)
        ws.tree.add(b)
        mgr.focused = a

        mgr.directionalMove(.down)
        XCTAssertTrue(ws.tree.children[0] === b)
        XCTAssertTrue(ws.tree.children[1] === floating)
        XCTAssertTrue(ws.tree.children[2] === a)

        mgr.directionalMove(.up)
        XCTAssertTrue(ws.tree.children[0] === a)
        XCTAssertTrue(ws.tree.children[1] === floating)
        XCTAssertTrue(ws.tree.children[2] === b)
    }

    func testDirectionalMovePushesWindowIntoAdjacentStackFromAllSides() {
        do {
            let mgr = WindowManager()
            let ws = mgr.ledger.ensure(name: "1")
            mgr.ledger.setCurrent(ws)
            ws.tree.layout = .splitH
            let browser = makeWindowContainer(id: 3201)
            let stack = Container(kind: .split)
            stack.layout = .stacking
            let video = makeWindowContainer(id: 3202)
            let terminal = makeWindowContainer(id: 3203)
            ws.tree.add(browser)
            ws.tree.add(stack)
            stack.add(video)
            stack.add(terminal)
            stack.bumpFocus(video)
            mgr.focused = browser

            mgr.directionalMove(.right)
            XCTAssertTrue(browser.parent === stack)
            XCTAssertEqual(stack.children.map { $0.window?.id }, [3202, 3201, 3203])
            XCTAssertTrue(stack.lastFocusedChild === browser)
        }

        do {
            let mgr = WindowManager()
            let ws = mgr.ledger.ensure(name: "1")
            mgr.ledger.setCurrent(ws)
            ws.tree.layout = .splitH
            let stack = Container(kind: .split)
            stack.layout = .stacking
            let video = makeWindowContainer(id: 3211)
            let terminal = makeWindowContainer(id: 3212)
            let browser = makeWindowContainer(id: 3213)
            ws.tree.add(stack)
            ws.tree.add(browser)
            stack.add(video)
            stack.add(terminal)
            stack.bumpFocus(video)
            mgr.focused = browser

            mgr.directionalMove(.left)
            XCTAssertTrue(browser.parent === stack)
            XCTAssertEqual(stack.children.map { $0.window?.id }, [3211, 3213, 3212])
            XCTAssertTrue(stack.lastFocusedChild === browser)
        }

        do {
            let mgr = WindowManager()
            let ws = mgr.ledger.ensure(name: "1")
            mgr.ledger.setCurrent(ws)
            ws.tree.layout = .splitV
            let header = makeWindowContainer(id: 3221)
            let stack = Container(kind: .split)
            stack.layout = .stacking
            let video = makeWindowContainer(id: 3222)
            let terminal = makeWindowContainer(id: 3223)
            ws.tree.add(header)
            ws.tree.add(stack)
            stack.add(video)
            stack.add(terminal)
            mgr.focused = header

            mgr.directionalMove(.down)
            XCTAssertTrue(header.parent === stack)
            XCTAssertEqual(stack.children.map { $0.window?.id }, [3221, 3222, 3223])
            XCTAssertTrue(stack.lastFocusedChild === header)
        }

        do {
            let mgr = WindowManager()
            let ws = mgr.ledger.ensure(name: "1")
            mgr.ledger.setCurrent(ws)
            ws.tree.layout = .splitV
            let stack = Container(kind: .split)
            stack.layout = .stacking
            let video = makeWindowContainer(id: 3231)
            let terminal = makeWindowContainer(id: 3232)
            let footer = makeWindowContainer(id: 3233)
            ws.tree.add(stack)
            ws.tree.add(footer)
            stack.add(video)
            stack.add(terminal)
            mgr.focused = footer

            mgr.directionalMove(.up)
            XCTAssertTrue(footer.parent === stack)
            XCTAssertEqual(stack.children.map { $0.window?.id }, [3231, 3232, 3233])
            XCTAssertTrue(stack.lastFocusedChild === footer)
        }
    }

    func testDirectionalMovePullsWindowOutOfStackAndPreservesMRUOrder() {
        let mgr = WindowManager()
        let ws = mgr.ledger.ensure(name: "1")
        mgr.ledger.setCurrent(ws)
        ws.tree.layout = .stacking

        let a = makeWindowContainer(id: 3301)
        let b = makeWindowContainer(id: 3302)
        let c = makeWindowContainer(id: 3303)
        ws.tree.add(a)
        ws.tree.add(b)
        ws.tree.add(c)
        ws.tree.bumpFocus(b)
        ws.tree.bumpFocus(a)
        ws.tree.bumpFocus(c)
        mgr.focused = c

        mgr.directionalMove(.right)
        XCTAssertEqual(ws.tree.layout, .splitH)
        XCTAssertEqual(ws.tree.children.count, 2)
        XCTAssertTrue(ws.tree.children[1] === c)
        let remainingStack = ws.tree.children[0]
        XCTAssertEqual(remainingStack.layout, .stacking)
        XCTAssertEqual(remainingStack.childrenInFocusOrder.map(\.id), [b.id, a.id])
        XCTAssertTrue(remainingStack.lastFocusedChild === a)

        let singleMgr = WindowManager()
        let singleWS = singleMgr.ledger.ensure(name: "1")
        singleMgr.ledger.setCurrent(singleWS)
        singleWS.tree.layout = .stacking
        let only = makeWindowContainer(id: 3304)
        singleWS.tree.add(only)
        singleMgr.focused = only
        singleMgr.directionalMove(.right)
        XCTAssertEqual(singleWS.tree.layout, .stacking)
        XCTAssertEqual(singleWS.tree.children.map(\.id), [only.id])
    }

    func testDirectionalMoveTransfersWindowBetweenSideBySideStacksInTwoMoves() {
        let mgr = WindowManager()
        let ws = mgr.ledger.ensure(name: "1")
        mgr.ledger.setCurrent(ws)
        ws.tree.layout = .splitH

        let stack1 = Container(kind: .split)
        stack1.layout = .stacking
        let stack2 = Container(kind: .split)
        stack2.layout = .stacking
        let a = makeWindowContainer(id: 3401)
        let b = makeWindowContainer(id: 3402)
        let c = makeWindowContainer(id: 3403)
        let d = makeWindowContainer(id: 3404)
        ws.tree.add(stack1)
        ws.tree.add(stack2)
        stack1.add(a)
        stack1.add(b)
        stack2.add(c)
        stack2.add(d)
        stack2.bumpFocus(c)
        mgr.focused = a

        mgr.directionalMove(.right)
        XCTAssertTrue(a.parent === ws.tree)
        XCTAssertEqual(ws.tree.children.map(\.id), [b.id, a.id, stack2.id])

        mgr.directionalMove(.right)
        XCTAssertTrue(a.parent === stack2)
        XCTAssertEqual(stack2.children.map { $0.window?.id }, [3403, 3401, 3404])
        XCTAssertTrue(stack2.lastFocusedChild === a)
        XCTAssertEqual(ws.tree.children.map(\.id), [b.id, stack2.id])
    }

    func testResizeFocusedInsideStackResizesStackAgainstSiblingSplit() {
        do {
            let mgr = WindowManager()
            let ws = mgr.ledger.ensure(name: "1")
            mgr.ledger.setCurrent(ws)
            ws.tree.layout = .splitV

            let stack = Container(kind: .split)
            stack.layout = .stacking
            let video = makeWindowContainer(id: 3501)
            let terminal = makeWindowContainer(id: 3502)
            let logs = makeWindowContainer(id: 3503)
            ws.tree.add(stack)
            ws.tree.add(logs)
            stack.add(video)
            stack.add(terminal)
            mgr.focused = video
            LayoutEngine.compute(workspace: ws.tree, in: CGRect(x: 0, y: 0, width: 1000, height: 1000), ctx: context)

            let initialVideoFraction = video.fraction
            let initialTerminalFraction = terminal.fraction
            mgr.resizeFocused(direction: .down, pixels: 100, ppt: 0)
            XCTAssertGreaterThan(stack.fraction, 0.5)
            XCTAssertLessThan(logs.fraction, 0.5)
            XCTAssertEqual(video.fraction, initialVideoFraction)
            XCTAssertEqual(terminal.fraction, initialTerminalFraction)
        }

        do {
            let mgr = WindowManager()
            let ws = mgr.ledger.ensure(name: "1")
            mgr.ledger.setCurrent(ws)
            ws.tree.layout = .splitH

            let stack = Container(kind: .split)
            stack.layout = .stacking
            let video = makeWindowContainer(id: 3511)
            let terminal = makeWindowContainer(id: 3512)
            let browser = makeWindowContainer(id: 3513)
            ws.tree.add(stack)
            ws.tree.add(browser)
            stack.add(video)
            stack.add(terminal)
            mgr.focused = video
            LayoutEngine.compute(workspace: ws.tree, in: CGRect(x: 0, y: 0, width: 1000, height: 1000), ctx: context)

            mgr.resizeFocused(direction: .right, pixels: 100, ppt: 0)
            XCTAssertGreaterThan(stack.fraction, 0.5)
            XCTAssertLessThan(browser.fraction, 0.5)
        }
    }

    func testPendingSplitAndSetLayoutWrapIntoStackAndToggleVariants() {
        let mgr = WindowManager()
        let ws = mgr.ledger.ensure(name: "1")
        mgr.ledger.setCurrent(ws)
        ws.tree.layout = .splitH

        let a = makeWindowContainer(id: 3601)
        let b = makeWindowContainer(id: 3602)
        ws.tree.add(a)
        ws.tree.add(b)
        a.fraction = 0.7
        b.fraction = 0.3
        mgr.focused = a

        mgr.split(.vertical)
        mgr.setLayout("stacking")

        XCTAssertEqual(ws.tree.layout, .splitH)
        XCTAssertEqual(ws.tree.children.count, 2)
        let stack = ws.tree.children[0]
        XCTAssertEqual(stack.layout, .stacking)
        XCTAssertEqual(stack.fraction, 0.7, accuracy: 0.0001)
        XCTAssertEqual(stack.children.map(\.id), [a.id])
        XCTAssertEqual(mgr.pendingSplit, .none)

        let c = makeWindowContainer(id: 3603)
        mgr.split(.vertical)
        mgr.attach(c, into: ws.tree)
        XCTAssertEqual(stack.children.count, 1)
        let nested = stack.children[0]
        XCTAssertEqual(nested.layout, .splitV)
        XCTAssertEqual(nested.children.map(\.id), [a.id, c.id])

        let toggleWS = mgr.ledger.ensure(name: "2")
        mgr.ledger.setCurrent(toggleWS)
        toggleWS.tree.layout = .stacking
        let t = makeWindowContainer(id: 3604)
        toggleWS.tree.add(t)
        mgr.focused = t

        mgr.setLayout("toggle all")
        XCTAssertEqual(toggleWS.tree.layout, .tabbed)
        mgr.setLayout("toggle all")
        XCTAssertEqual(toggleWS.tree.layout, .splitH)
        mgr.setLayout("toggle all")
        XCTAssertEqual(toggleWS.tree.layout, .splitV)
        mgr.setLayout("toggle all")
        XCTAssertEqual(toggleWS.tree.layout, .stacking)

        mgr.setLayout("toggle stacking split")
        XCTAssertEqual(toggleWS.tree.layout, .splitH)
        mgr.setLayout("toggle stacking split")
        XCTAssertEqual(toggleWS.tree.layout, .splitV)
        mgr.setLayout("toggle stacking split")
        XCTAssertEqual(toggleWS.tree.layout, .stacking)
    }

    func testFocusContainerByIDFindsAndBumpsStackSlot() {
        let mgr = WindowManager()
        let ws = mgr.ledger.ensure(name: "1")
        mgr.ledger.setCurrent(ws)
        ws.tree.layout = .stacking

        let a = makeWindowContainer(id: 3701)
        let b = makeWindowContainer(id: 3702)
        ws.tree.add(a)
        ws.tree.add(b)
        ws.tree.bumpFocus(a)
        mgr.focused = a

        mgr.focusContainer(id: b.id)
        XCTAssertTrue(mgr.focused === b)
        XCTAssertTrue(ws.tree.lastFocusedChild === b)
    }

    func testTwoByTwoGridByOpeningWindowsWithSplit() {
        let mgr = WindowManager()
        let ws = mgr.ledger.ensure(name: "1")
        mgr.ledger.setCurrent(ws)
        ws.tree.layout = .splitH

        let a = makeWindowContainer(id: 3801)
        let b = makeWindowContainer(id: 3802)
        let c = makeWindowContainer(id: 3803)
        let d = makeWindowContainer(id: 3804)
        ws.tree.add(a)
        ws.tree.add(b)

        mgr.focused = a
        mgr.split(.vertical)
        mgr.attach(c, into: ws.tree)

        mgr.focused = b
        mgr.split(.vertical)
        mgr.attach(d, into: ws.tree)

        LayoutEngine.compute(workspace: ws.tree, in: CGRect(x: 0, y: 0, width: 400, height: 200), ctx: context)
        XCTAssertEqual(a.rect, CGRect(x: 0, y: 0, width: 200, height: 100))
        XCTAssertEqual(c.rect, CGRect(x: 0, y: 100, width: 200, height: 100))
        XCTAssertEqual(b.rect, CGRect(x: 200, y: 0, width: 200, height: 100))
        XCTAssertEqual(d.rect, CGRect(x: 200, y: 100, width: 200, height: 100))
    }

    func testTwoByTwoGridFromFourExistingWindowsViaSplitAndMove() {
        let mgr = WindowManager()
        let ws = mgr.ledger.ensure(name: "1")
        mgr.ledger.setCurrent(ws)
        ws.tree.layout = .splitH

        let a = makeWindowContainer(id: 3811)
        let b = makeWindowContainer(id: 3812)
        let c = makeWindowContainer(id: 3813)
        let d = makeWindowContainer(id: 3814)
        ws.tree.add(a)
        ws.tree.add(b)
        ws.tree.add(c)
        ws.tree.add(d)

        mgr.focused = a
        mgr.split(.vertical)
        mgr.focused = b
        mgr.directionalMove(.left)

        mgr.focused = c
        mgr.split(.vertical)
        mgr.focused = d
        mgr.directionalMove(.left)

        LayoutEngine.compute(workspace: ws.tree, in: CGRect(x: 0, y: 0, width: 400, height: 200), ctx: context)
        XCTAssertEqual(a.rect, CGRect(x: 0, y: 0, width: 200, height: 100))
        XCTAssertEqual(b.rect, CGRect(x: 0, y: 100, width: 200, height: 100))
        XCTAssertEqual(c.rect, CGRect(x: 200, y: 0, width: 200, height: 100))
        XCTAssertEqual(d.rect, CGRect(x: 200, y: 100, width: 200, height: 100))
    }

    func testTwoByTwoGridFromFourExistingWindowsViaMoveDownAndSplitH() {
        let mgr = WindowManager()
        let ws = mgr.ledger.ensure(name: "1")
        mgr.ledger.setCurrent(ws)
        ws.tree.layout = .splitH

        let a = makeWindowContainer(id: 3821)
        let b = makeWindowContainer(id: 3822)
        let c = makeWindowContainer(id: 3823)
        let d = makeWindowContainer(id: 3824)
        ws.tree.add(a)
        ws.tree.add(b)
        ws.tree.add(c)
        ws.tree.add(d)

        mgr.focused = c
        mgr.directionalMove(.down)
        mgr.focused = d
        mgr.directionalMove(.down)
        mgr.focused = c
        mgr.split(.horizontal)
        mgr.focused = d
        mgr.directionalMove(.down)

        LayoutEngine.compute(workspace: ws.tree, in: CGRect(x: 0, y: 0, width: 400, height: 200), ctx: context)
        XCTAssertEqual(a.rect, CGRect(x: 0, y: 0, width: 200, height: 100))
        XCTAssertEqual(b.rect, CGRect(x: 200, y: 0, width: 200, height: 100))
        XCTAssertEqual(c.rect, CGRect(x: 0, y: 100, width: 200, height: 100))
        XCTAssertEqual(d.rect, CGRect(x: 200, y: 100, width: 200, height: 100))
    }

    func testDirectionalMoveEntersAndExitsPerpendicularSplit() {
        let mgr = WindowManager()
        let ws = mgr.ledger.ensure(name: "1")
        mgr.ledger.setCurrent(ws)
        ws.tree.layout = .splitH

        let a = makeWindowContainer(id: 3831)
        let splitV = Container(kind: .split)
        splitV.layout = .splitV
        let b = makeWindowContainer(id: 3832)
        let c = makeWindowContainer(id: 3833)
        ws.tree.add(a)
        ws.tree.add(splitV)
        splitV.add(b)
        splitV.add(c)
        mgr.focused = a

        mgr.directionalMove(.right)
        XCTAssertTrue(a.parent === splitV)

        mgr.directionalMove(.right)
        XCTAssertEqual(ws.tree.children.map(\.id), [splitV.id, a.id])
    }

    func testRepeatedSplitOnSingleChildContainerUpdatesLayoutWithoutDoubleWrapping() {
        let mgr = WindowManager()
        let ws = mgr.ledger.ensure(name: "1")
        mgr.ledger.setCurrent(ws)
        ws.tree.layout = .splitH

        let a = makeWindowContainer(id: 3841)
        let b = makeWindowContainer(id: 3842)
        ws.tree.add(a)
        ws.tree.add(b)
        mgr.focused = a

        mgr.split(.vertical)
        let wrapper = a.parent
        XCTAssertEqual(wrapper?.layout, .splitV)
        XCTAssertTrue(wrapper?.parent === ws.tree)

        mgr.split(.vertical)
        XCTAssertTrue(a.parent === wrapper)
        XCTAssertEqual(wrapper?.layout, .splitV)
        XCTAssertEqual(wrapper?.children.map(\.id), [a.id])

        mgr.split(.horizontal)
        XCTAssertTrue(a.parent === wrapper)
        XCTAssertEqual(wrapper?.layout, .splitH)
    }

    private func makeWindowContainer(id: CGWindowID, floating: Bool = false) -> Container {
        let window = ManagedWindow(
            element: AXUIElementCreateApplication(getpid()),
            pid: getpid(),
            id: id,
            appName: "Test",
            title: "Window \(id)",
            bundleID: nil
        )
        window.isFloating = floating
        return Container(kind: .window(window))
    }
}
