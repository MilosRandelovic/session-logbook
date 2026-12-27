import AppKit
import XCTest

/// Checks that the test process stayed in the background: no keyboard focus taken, no window on a screen.
///
/// A command-line test process starts with the `.prohibited` activation policy, which the system never activates, and no
/// fixture changes it: switching to `.accessory` and back takes focus from the frontmost app. `OffscreenPanel` runs this check
/// when a panel is created and again when it closes.
@MainActor enum BackgroundHosting {
  /// Fails when the process could have taken focus or shown a window: it is not `.prohibited`, it is active, or a visible window
  /// is key or touches a screen.
  static func assertBackground(file: StaticString = #filePath, line: UInt = #line) {
    let application = NSApplication.shared
    let screens = NSScreen.screens.map(\.frame)
    var failures: [String] = []
    if application.activationPolicy() != .prohibited { failures.append("activation policy is not prohibited") }
    if application.isActive { failures.append("application is active") }
    for window in application.windows where window.isVisible {
      let name = String(describing: type(of: window))
      if window.isKeyWindow { failures.append("\(name) is key") }
      if screens.contains(where: { $0.intersects(window.frame) }) { failures.append("\(name) touches a screen at \(window.frame)") }
    }
    XCTAssertEqual(failures, [], file: file, line: line)
  }
}

/// Hosts rendered controls where they can neither be seen nor take the keyboard.
///
/// AppKit moves a window onto a screen when it presents a sheet, so placing the panel off-screen once is not enough: every frame
/// change keeps its size and is pinned back to the same origin, without animation. A non-activating panel receives key presses
/// while another application is in front, and its sheets inherit that, so the style is removed and the panel refuses key and main
/// status. Fixtures drive controls through accessibility actions and direct events, never through real keyboard focus.
@MainActor class OffscreenPanel: NSPanel {
  static let origin = NSPoint(x: -100_000, y: -100_000)

  override init(contentRect: NSRect, styleMask style: NSWindow.StyleMask, backing: NSWindow.BackingStoreType, defer flag: Bool) {
    super.init(contentRect: contentRect, styleMask: style.subtracting(.nonactivatingPanel), backing: backing, defer: flag)
    super.setFrameOrigin(Self.origin)
    BackgroundHosting.assertBackground()
  }

  private func pinned(_ frame: NSRect) -> NSRect { NSRect(origin: Self.origin, size: frame.size) }

  override var canBecomeKey: Bool { false }
  override var canBecomeMain: Bool { false }
  override func constrainFrameRect(_ frameRect: NSRect, to _: NSScreen?) -> NSRect { pinned(frameRect) }
  override func setFrame(_ frameRect: NSRect, display flag: Bool) { super.setFrame(pinned(frameRect), display: flag) }
  override func setFrame(_ frameRect: NSRect, display displayFlag: Bool, animate _: Bool) {
    super.setFrame(pinned(frameRect), display: displayFlag, animate: false)
  }
  override func setFrameOrigin(_: NSPoint) { super.setFrameOrigin(Self.origin) }

  /// Every panel checks again, while its sheets and popovers are still up, that the process stayed in the background.
  override func close() {
    BackgroundHosting.assertBackground()
    super.close()
  }
}
