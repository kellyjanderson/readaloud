import AppKit
import Darwin

// macOS has no public API for launching into a particular Mission Control Space.
// Resolve these WindowServer entry points only for an explicitly routed QA launch.
enum QADesktop {
  private(set) static var spaceID: UInt64?
  private typealias Connection = @convention(c) () -> Int32
  private typealias Displays = @convention(c) (Int32) -> Unmanaged<CFArray>?
  private typealias Assign = @convention(c) (Int32, pid_t, UInt64) -> Int32
  private typealias WindowSpaces = @convention(c) (Int32, Int32, CFArray) -> Unmanaged<CFArray>?
  private static let framework = dlopen(
    "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY | RTLD_LOCAL)

  private static func symbol<T>(_ name: String, _ type: T.Type) -> T {
    guard let framework, let pointer = dlsym(framework, name) else {
      fail("This macOS version does not expose \(name).")
    }
    return unsafeBitCast(pointer, to: type)
  }

  static func assignBeforeLaunch() {
    let environment = ProcessInfo.processInfo.environment
    guard let uuid = environment["READALOUD_QA_DESKTOP_UUID"] else {
      if environment["READALOUD_QA_OUTPUT_DEVICE_UID"] != nil ||
         environment["READALOUD_QA_BACKGROUND_ONLY"] == "1" ||
         Bundle.main.object(forInfoDictionaryKey: "LSBackgroundOnly") as? Bool == true {
        fail("This QA launch requires the dedicated desktop. Use the QA launcher.")
      }
      return
    }
    let connection = symbol("SLSMainConnectionID", Connection.self)()
    let copy = symbol("SLSCopyManagedDisplaySpaces", Displays.self)
    guard let displays = copy(connection)?.takeRetainedValue() as? [[String: Any]] else {
      fail("Could not read live desktop membership.")
    }
    for display in displays {
      guard let spaces = display["Spaces"] as? [[String: Any]],
            let target = spaces.first(where: { ($0["uuid"] as? String) == uuid }),
            (target["type"] as? NSNumber)?.intValue == 0,
            let id = (target["id64"] as? NSNumber)?.uint64Value, id > 0,
            let current = display["Current Space"] as? [String: Any],
            let visible = (current["id64"] as? NSNumber)?.uint64Value else { continue }
      guard visible != id else { fail("Leave the QA desktop before starting an unattended run.") }
      let assign = symbol("SLSProcessAssignToSpace", Assign.self)
      guard assign(connection, getpid(), id) == 0 else { fail("Could not assign the QA process to its desktop.") }
      spaceID = id
      return
    }
    fail("The configured QA desktop is unavailable. Run desktop setup again.")
  }

  static func isPlaced(_ window: NSWindow) -> Bool {
    guard let spaceID else { return false }
    let connection = symbol("SLSMainConnectionID", Connection.self)()
    let copy = symbol("SLSCopySpacesForWindows", WindowSpaces.self)
    let windows = [NSNumber(value: window.windowNumber)] as CFArray
    let ids = copy(connection, 7, windows)?.takeRetainedValue() as? [NSNumber]
    guard let ids, !ids.isEmpty else { return false }
    guard ids == [NSNumber(value: spaceID)] else {
      fail("QA window assigned to unexpected Spaces \(ids), expected \(spaceID).")
    }
    return true
  }

  static func fail(_ message: String) -> Never {
    NSLog("Read Aloud QA desktop: %@", message)
    exit(EX_UNAVAILABLE)
  }
}
