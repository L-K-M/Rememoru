import XCTest
@testable import RememoruCore

final class RestorePlannerTests: XCTestCase {
    private let screen = Rect(x: 0, y: 0, w: 1920, h: 1080)

    private func snapshot(spaces: [(String, SpaceKind)], active: String? = nil,
                          windows: [WindowRecord]) -> Snapshot {
        Snapshot(
            created: "",
            displays: [DisplayRecord(uuid: "D", frame: screen, isMain: true,
                                     spaceUUIDs: spaces.map(\.0), activeSpaceUUID: active)],
            spaces: spaces.enumerated().map { index, space in
                SpaceRecord(uuid: space.0, id: UInt64(index + 100), kind: space.1,
                            displayUUID: "D", index: index, isActive: space.0 == active)
            },
            windows: windows
        )
    }

    private func saved(_ id: UInt32, on space: String, side: SplitSide? = nil,
                       frame: Rect = Rect(x: 10, y: 30, w: 800, h: 600)) -> WindowRecord {
        WindowRecord(windowID: id, pid: Int32(id), appName: "App\(id)", bundleID: nil, title: "w\(id)",
                     frame: frame, spaceUUID: space, displayUUID: "D", splitSide: side)
    }

    private func live(desktops: Int, extra: [LiveSpace] = [], windows: [LiveWindow],
                      display: Rect? = nil) -> LiveState {
        var spaces = (0..<desktops).map {
            LiveSpace(id: UInt64($0 + 1), key: "L\($0)", kind: .desktop, displayUUID: "D",
                      index: $0, isActive: $0 == 0)
        }
        spaces += extra
        return LiveState(
            displays: [LiveDisplay(id: 1, uuid: "D", frame: display ?? screen, isMain: true)],
            spaces: spaces, windows: windows
        )
    }

    private func window(_ id: UInt32, space: UInt64?, frame: Rect = Rect(x: 10, y: 30, w: 800, h: 600),
                        minimized: Bool = false) -> LiveWindow {
        LiveWindow(id: id, pid: Int32(id), appName: "App\(id)", title: "w\(id)", frame: frame,
                   isOnscreen: true, spaceID: space, isMinimized: minimized)
    }

    private func plan(_ snap: Snapshot, _ state: LiveState,
                      options: RestoreOptions = RestoreOptions()) -> RestorePlan {
        RestorePlanner.plan(snapshot: snap, live: state,
                            matches: WindowMatcher.match(snap.windows, to: state.windows), options: options)
    }

    func testAlreadyRestoredLayoutNeedsNoSteps() {
        let snap = snapshot(spaces: [("a", .desktop), ("b", .desktop)], windows: [saved(1, on: "b")])
        let result = plan(snap, live(desktops: 2, windows: [window(1, space: 2)]),
                          options: { var o = RestoreOptions(); o.focus = false; return o }())
        XCTAssertEqual(result.steps, [])
        XCTAssertEqual(result.unmatched, [])
    }

    func testCreatesMissingDesktopsThenMovesAndFrames() {
        let target = Rect(x: 100, y: 100, w: 700, h: 500)
        let snap = snapshot(spaces: [("a", .desktop), ("b", .desktop), ("c", .desktop)],
                            windows: [saved(1, on: "c", frame: target)])
        let state = live(desktops: 1, windows: [window(1, space: 1)])
        let steps = plan(snap, state).steps
        let ref = WindowTarget(state.windows[0])
        XCTAssertEqual(Array(steps.prefix(3)), [
            .createDesktops(display: "D", count: 2),
            .moveToDesktop(ref, display: "D", ordinal: 2),
            .setFrame(ref, target),
        ])
    }

    func testCrossDisplayMovePrecedesFinalFrame() {
        let target = Rect(x: 4872, y: -46, w: 751, h: 1050)
        var snap = snapshot(spaces: [("external", .desktop)], windows: [saved(1, on: "external", frame: target)])
        snap.displays[0].frame = Rect(x: 4872, y: -76, w: 1920, h: 1080)
        var state = live(desktops: 1, windows: [window(1, space: 2, frame: Rect(x: 216, y: 91, w: 751, h: 891))])
        state.displays[0].frame = Rect(x: 4872, y: -76, w: 1920, h: 1080)
        state.displays.append(LiveDisplay(id: 2, uuid: "MAIN", frame: Rect(x: 0, y: 0, w: 1512, h: 982), isMain: true))
        state.spaces.append(LiveSpace(id: 2, key: "main", kind: .desktop, displayUUID: "MAIN", index: 0, isActive: true))

        let steps = plan(snap, state).steps
        let ref = WindowTarget(state.windows[0])

        XCTAssertEqual(steps, [
            .moveToDesktop(ref, display: "D", ordinal: 0),
            .setFrame(ref, target),
        ], "move first so the destination display determines the window's size constraints")
    }

    func testMoveReappliesFrameEvenWhenInitialFrameMatches() {
        let target = Rect(x: 100, y: 100, w: 700, h: 500)
        let snap = snapshot(spaces: [("a", .desktop), ("b", .desktop)], windows: [saved(1, on: "b", frame: target)])
        let state = live(desktops: 2, windows: [window(1, space: 1, frame: target)])
        let ref = WindowTarget(state.windows[0])

        XCTAssertEqual(plan(snap, state).steps, [
            .moveToDesktop(ref, display: "D", ordinal: 1),
            .setFrame(ref, target),
        ], "moving can change the frame even when the window initially has the saved geometry")
    }

    func testWindowInFullscreenLeavesItBeforeMoving() {
        let snap = snapshot(spaces: [("a", .desktop)], windows: [saved(1, on: "a")])
        let fs = LiveSpace(id: 50, key: "fs", kind: .fullscreen, displayUUID: "D", index: 1, isActive: false)
        let state = live(desktops: 1, extra: [fs], windows: [window(1, space: 50, frame: screen)])
        let steps = plan(snap, state).steps
        XCTAssertEqual(steps.first, .exitFullscreen(WindowTarget(state.windows[0])))
        XCTAssertTrue(steps.contains(.moveToDesktop(WindowTarget(state.windows[0]), display: "D", ordinal: 0)))
    }

    func testFullscreenSpacesAnchoredToTheSameDesktopAreCreatedLastFirst() {
        // Mission Control order: D1, F1, D2, S1, F2
        let snap = snapshot(
            spaces: [("d1", .desktop), ("f1", .fullscreen), ("d2", .desktop), ("s1", .splitView), ("f2", .fullscreen)],
            windows: [saved(1, on: "f1"), saved(2, on: "s1", side: .left), saved(3, on: "s1", side: .right),
                      saved(4, on: "f2")]
        )
        let state = live(desktops: 2, windows: [1, 2, 3, 4].map { window($0, space: 1) })
        let steps = plan(snap, state).steps.filter {
            if case .enterFullscreen = $0 { return true }
            if case .splitView = $0 { return true }
            if case .arrangeSpaces = $0 { return true }
            return false
        }
        let refs = state.windows.map(WindowTarget.init)
        XCTAssertEqual(steps, [
            .enterFullscreen(refs[0], display: "D", anchorOrdinal: 0),
            .enterFullscreen(refs[3], display: "D", anchorOrdinal: 1),
            .splitView(left: refs[1], right: refs[2], display: "D", anchorOrdinal: 1),
            .arrangeSpaces(snapshotDisplay: "D", display: "D"),
        ])
    }

    func testExistingFullscreenAndSplitSpacesAreKept() {
        let snap = snapshot(spaces: [("d1", .desktop), ("f1", .fullscreen), ("s1", .splitView)],
                            windows: [saved(1, on: "f1"), saved(2, on: "s1", side: .left),
                                      saved(3, on: "s1", side: .right)])
        let state = live(
            desktops: 1,
            extra: [LiveSpace(id: 60, key: "x", kind: .fullscreen, displayUUID: "D", index: 1, isActive: false),
                    LiveSpace(id: 61, key: "y", kind: .splitView, displayUUID: "D", index: 2, isActive: false)],
            windows: [window(1, space: 60), window(2, space: 61), window(3, space: 61)]
        )
        let steps = plan(snap, state, options: { var o = RestoreOptions(); o.focus = false; return o }()).steps
        XCTAssertEqual(steps, [.arrangeSpaces(snapshotDisplay: "D", display: "D")],
                       "existing spaces are kept; only their order is checked")
    }

    func testDesktopOnlyLayoutsNeedNoArranging() {
        let snap = snapshot(spaces: [("a", .desktop), ("b", .desktop)], windows: [])
        XCTAssertFalse(plan(snap, live(desktops: 1, windows: [])).steps.contains {
            if case .arrangeSpaces = $0 { return true }
            return false
        })
    }

    func testChangedTitleKeepsFullscreenWindowInsteadOfRestoringHelper() {
        var savedWindow = saved(10, on: "f", frame: screen)
        savedWindow.title = "Old channel - Slack"
        let snap = snapshot(spaces: [("d", .desktop), ("f", .fullscreen)], active: "f",
                            windows: [savedWindow])
        let fullscreen = LiveSpace(id: 60, key: "current-fullscreen", kind: .fullscreen,
                                   displayUUID: "D", index: 1, isActive: false)
        let helper = LiveWindow(id: 20, pid: 2, appName: savedWindow.appName, title: "",
                                frame: Rect(x: 0, y: 500, w: 500, h: 500), isOnscreen: false)
        let realWindow = LiveWindow(id: 21, pid: 2, appName: savedWindow.appName,
                                    title: "New channel - Slack", frame: screen,
                                    isOnscreen: false, spaceID: fullscreen.id)
        let state = live(desktops: 1, extra: [fullscreen], windows: [helper, realWindow])

        let result = plan(snap, state)

        XCTAssertEqual(result.unmatched, [])
        XCTAssertEqual(result.steps, [
            .arrangeSpaces(snapshotDisplay: "D", display: "D"),
            .focus(display: "D", .spaceOf(window: realWindow.id)),
        ], "a changed title must not cause the helper to be moved and fullscreened")
    }

    func testSplitViewPairWithMissingWindowIsReported() {
        let snap = snapshot(spaces: [("d1", .desktop), ("s1", .splitView)],
                            windows: [saved(1, on: "s1", side: .left), saved(2, on: "s1", side: .right)])
        let result = plan(snap, live(desktops: 1, windows: [window(1, space: 1)]))
        XCTAssertFalse(result.steps.contains { if case .splitView = $0 { return true }; return false })
        XCTAssertEqual(result.unmatched.map(\.windowID), [2])
        XCTAssertTrue(result.notes.contains { $0.contains("split view") })
    }

    func testFocusTargetsDesktopOrdinalOrFullscreenWindow() {
        let desk = snapshot(spaces: [("a", .desktop), ("b", .desktop)], active: "b", windows: [])
        XCTAssertEqual(plan(desk, live(desktops: 2, windows: [])).steps,
                       [.focus(display: "D", .desktop(ordinal: 1))])

        let full = snapshot(spaces: [("a", .desktop), ("f", .fullscreen)], active: "f",
                            windows: [saved(1, on: "f")])
        let steps = plan(full, live(desktops: 1, windows: [window(1, space: 1)])).steps
        XCTAssertEqual(steps.last, .focus(display: "D", .spaceOf(window: 1)))
    }

    func testMinimizedWindowOutsideAllDisplaysCanStillBeMinimized() {
        let outside = Rect(x: -3000, y: 30, w: 800, h: 600)
        let captured = live(desktops: 1, windows: [
            window(1, space: nil, frame: outside, minimized: true)
        ])
        var snap = SnapshotBuilder.build(from: captured, created: "")
        snap.displays[0].activeSpaceUUID = nil
        XCTAssertNil(snap.windows.first?.displayUUID)
        let visible = live(desktops: 1, windows: [window(1, space: 1)])
        let result = plan(snap, visible)
        XCTAssertTrue(result.unmatched.isEmpty)
        XCTAssertEqual(result.steps, [.setMinimized(WindowTarget(visible.windows[0]), true)])
        XCTAssertTrue(plan(snap, captured).steps.isEmpty)
    }

    func testMinimizedStateIsRestored() {
        var minimized = saved(1, on: "a")
        minimized.isMinimized = true
        let snap = snapshot(spaces: [("a", .desktop)], windows: [minimized, saved(2, on: "a")])
        let state = live(desktops: 1, windows: [window(1, space: 1), window(2, space: nil, minimized: true)])
        let steps = plan(snap, state, options: { var o = RestoreOptions(); o.focus = false; return o }()).steps
        XCTAssertEqual(steps.first, .setMinimized(WindowTarget(state.windows[0]), true))
        XCTAssertTrue(steps.contains(.setMinimized(WindowTarget(state.windows[1]), false)))
    }

    func testDisconnectedDisplayIsSkippedUnlessFallbackRequested() {
        var snap = snapshot(spaces: [("a", .desktop)], windows: [saved(1, on: "a")])
        snap.displays[0].uuid = "GONE"
        snap.spaces[0].displayUUID = "GONE"
        snap.windows[0].displayUUID = "GONE"
        let state = live(desktops: 1, windows: [window(1, space: 1, frame: Rect(x: 500, y: 500, w: 800, h: 600))])

        let skipped = plan(snap, state)
        XCTAssertEqual(skipped.steps, [])
        XCTAssertTrue(skipped.notes.contains { $0.contains("not connected") })

        var options = RestoreOptions()
        options.displayFallback = .mainDisplay
        XCTAssertTrue(plan(snap, state, options: options).steps.contains {
            if case .setFrame = $0 { return true }
            return false
        })
    }

    func testAppsToLaunchAreThoseNotRunningAtAll() {
        var mail = saved(1, on: "a")
        mail.bundleID = "com.apple.mail"
        var notes = saved(2, on: "a")
        notes.bundleID = "com.apple.Notes"
        var notes2 = saved(3, on: "a")
        notes2.bundleID = "com.apple.Notes"
        var preview = saved(5, on: "a")
        preview.bundleID = "com.apple.Preview"
        let snap = snapshot(spaces: [("a", .desktop)], windows: [mail, notes, notes2, preview, saved(4, on: "a")])
        // Preview runs without windows: opening it again would only send a
        // reopen event (an Open panel or a stray new window)
        XCTAssertEqual(RestorePlanner.appsToLaunch(snapshot: snap, running: ["com.apple.mail", "com.apple.Preview"]),
                       ["com.apple.Notes": 2])
    }

    func testFullscreenOnAnotherDisplayIsLeftFirst() {
        let snap = snapshot(spaces: [("d", .desktop), ("f", .fullscreen)], windows: [saved(1, on: "f")])
        var state = live(desktops: 1, windows: [window(1, space: 70, frame: Rect(x: 1920, y: 0, w: 1280, h: 800))])
        state.displays.append(LiveDisplay(id: 2, uuid: "E", frame: Rect(x: 1920, y: 0, w: 1280, h: 800), isMain: false))
        state.spaces.append(LiveSpace(id: 70, key: "fsE", kind: .fullscreen, displayUUID: "E", index: 1, isActive: true))
        let ref = WindowTarget(state.windows[0])
        let steps = plan(snap, state).steps
        XCTAssertEqual(Array(steps.prefix(2)), [
            .exitFullscreen(ref),
            .enterFullscreen(ref, display: "D", anchorOrdinal: 0),
        ])
    }

    func testFullscreenSpaceUsesItsLargestWindow() {
        // CGWindowList order puts an inspector panel floating over the
        // fullscreen window first
        let panel = saved(2, on: "f", frame: Rect(x: 1500, y: 100, w: 300, h: 500))
        let main = saved(1, on: "f", frame: Rect(x: 0, y: 0, w: 1920, h: 1080))
        let snap = snapshot(spaces: [("d", .desktop), ("f", .fullscreen)], active: "f", windows: [panel, main])
        let state = live(desktops: 1, windows: [window(2, space: 1), window(1, space: 1)])
        let steps = plan(snap, state).steps
        XCTAssertTrue(steps.contains(.enterFullscreen(WindowTarget(state.windows[1]), display: "D", anchorOrdinal: 0)))
        XCTAssertFalse(steps.contains { if case .enterFullscreen(let w, _, _) = $0 { return w.id == 2 }; return false })
        XCTAssertEqual(steps.last, .focus(display: "D", .spaceOf(window: 1)))
    }

    func testDisplaysFallingBackToOneDisplayShareItsDesktopsAndOrder() {
        // A (connected, 2 desktops saved) and GONE (3 desktops saved) both
        // land on A, which has 1 desktop now
        let a = DisplayRecord(uuid: "A", frame: screen, isMain: true,
                              spaceUUIDs: ["a1", "a2", "af"], activeSpaceUUID: "a1")
        let gone = DisplayRecord(uuid: "GONE", frame: screen, isMain: false,
                                 spaceUUIDs: ["g1", "g2", "g3", "gf"], activeSpaceUUID: "g2")
        let spaces = [("a1", "A", SpaceKind.desktop), ("a2", "A", .desktop), ("af", "A", .fullscreen),
                      ("g1", "GONE", .desktop), ("g2", "GONE", .desktop), ("g3", "GONE", .desktop),
                      ("gf", "GONE", .fullscreen)]
        let snap = Snapshot(
            created: "", displays: [a, gone],
            spaces: spaces.enumerated().map {
                SpaceRecord(uuid: $1.0, id: UInt64($0), kind: $1.2, displayUUID: $1.1, index: $0, isActive: false)
            },
            windows: []
        )
        let state = LiveState(
            displays: [LiveDisplay(id: 1, uuid: "A", frame: screen, isMain: true)],
            spaces: [LiveSpace(id: 1, key: "L0", kind: .desktop, displayUUID: "A", index: 0, isActive: true)],
            windows: []
        )
        var options = RestoreOptions()
        options.displayFallback = .mainDisplay
        let steps = plan(snap, state, options: options).steps
        XCTAssertEqual(steps.filter { if case .createDesktops = $0 { return true }; return false },
                       [.createDesktops(display: "A", count: 2)], "enough for the larger layout, once")
        XCTAssertEqual(steps.filter { if case .arrangeSpaces = $0 { return true }; return false },
                       [.arrangeSpaces(snapshotDisplay: "A", display: "A")], "the display's own layout wins")
        XCTAssertEqual(steps.filter { if case .focus = $0 { return true }; return false },
                       [.focus(display: "A", .desktop(ordinal: 0))])
    }

    func testTranslateKeepsRelativePositionAndClampsToSmallerDisplays() {
        let old = Rect(x: 0, y: 0, w: 2560, h: 1440)
        XCTAssertEqual(RestorePlanner.translate(Rect(x: 100, y: 50, w: 800, h: 600),
                                                from: old, to: Rect(x: -2560, y: 0, w: 2560, h: 1440)),
                       Rect(x: -2460, y: 50, w: 800, h: 600))
        XCTAssertEqual(RestorePlanner.translate(Rect(x: 2000, y: 1000, w: 2000, h: 600),
                                                from: old, to: Rect(x: 0, y: 0, w: 1440, h: 900)),
                       Rect(x: 0, y: 300, w: 1440, h: 600))
        XCTAssertEqual(RestorePlanner.translate(Rect(x: 2400, y: 0, w: 800, h: 600), from: old, to: old),
                       Rect(x: 2400, y: 0, w: 800, h: 600), "same display: no clamping")
    }
}
