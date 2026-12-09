import AppKit
import XCTest

@MainActor final class OffscreenPanelTests: XCTestCase {
  func testPanelIsPinnedOffScreenAndRefusesKeyAndMainWithoutAScreen() {
    let panel = OffscreenPanel(
      contentRect: NSRect(x: 100, y: 100, width: 320, height: 200), styleMask: [.titled, .resizable, .nonactivatingPanel],
      backing: .buffered, defer: false)
    defer { panel.close() }
    XCTAssertEqual(panel.frame.origin, OffscreenPanel.origin)
    XCTAssertFalse(panel.styleMask.contains(.nonactivatingPanel))
    XCTAssertFalse(panel.canBecomeKey)
    XCTAssertFalse(panel.canBecomeMain)
    let requested = NSRect(x: 200, y: 150, width: 400, height: 300)
    XCTAssertEqual(panel.constrainFrameRect(requested, to: nil), NSRect(origin: OffscreenPanel.origin, size: requested.size))
  }

  func testPanelStaysOffEveryScreenAndRefusesTheKeyboard() throws {
    guard !NSScreen.screens.isEmpty else { return XCTFail("The machine has no screen for the panel to stay off") }
    let panel = OffscreenPanel(
      contentRect: NSRect(x: 100, y: 100, width: 320, height: 200), styleMask: [.titled, .resizable, .nonactivatingPanel],
      backing: .buffered, defer: false)
    defer { panel.close() }
    panel.orderFrontRegardless()
    panel.makeKey()
    XCTAssertFalse(panel.isKeyWindow)
    let screen = try XCTUnwrap(NSScreen.screens.first).frame
    let onScreen = NSRect(x: screen.midX, y: screen.midY, width: 400, height: 300)
    for move in [
      { panel.setFrame(onScreen, display: false) }, { panel.setFrame(onScreen, display: false, animate: true) },
      { panel.setFrameOrigin(onScreen.origin) }, { panel.center() },
    ] {
      move()
      XCTAssertEqual(panel.frame.origin, OffscreenPanel.origin)
      XCTAssertTrue(NSScreen.screens.allSatisfy { !$0.frame.intersects(panel.frame) })
    }
    XCTAssertEqual(panel.frame.size, onScreen.size)
  }

  func testBackgroundObservationNamesEachWayOfLeavingTheBackground() {
    let screen = NSRect(x: 0, y: 0, width: 1000, height: 800)
    let offscreen = NSRect(origin: OffscreenPanel.origin, size: NSSize(width: 300, height: 200))
    let quiet = BackgroundHosting.Observation(
      policy: .prohibited, isActive: false,
      visibleWindows: [BackgroundHosting.Observation.Window(name: "Panel", isKey: false, frame: offscreen)], screens: [screen])
    XCTAssertEqual(quiet.failures, [])
    var accessory = quiet
    accessory.policy = .accessory
    XCTAssertEqual(accessory.failures, ["activation policy is not prohibited"])
    var active = quiet
    active.isActive = true
    XCTAssertEqual(active.failures, ["application is active"])
    var key = quiet
    key.visibleWindows[0].isKey = true
    XCTAssertEqual(key.failures, ["Panel is key"])
    var shown = quiet
    let onScreen = NSRect(x: 990, y: 790, width: 300, height: 200)
    shown.visibleWindows.append(BackgroundHosting.Observation.Window(name: "Sheet", isKey: false, frame: onScreen))
    XCTAssertEqual(shown.failures, ["Sheet touches a screen at \(onScreen)"])
    var everything = shown
    everything.policy = .regular
    everything.isActive = true
    everything.visibleWindows[1].isKey = true
    XCTAssertEqual(
      everything.failures,
      ["activation policy is not prohibited", "application is active", "Sheet is key", "Sheet touches a screen at \(onScreen)"])
    var noScreens = shown
    noScreens.screens = []
    XCTAssertEqual(noScreens.failures, [])
  }
}
