// One-time setup. Use an existing Accessibility grant if available. The Ruby
// caller independently confirms exactly one new desktop before persisting it.
import AppKit
import ApplicationServices

guard AXIsProcessTrusted() else { exit(2) }

func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
  var value: CFTypeRef?
  guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
  return value
}

func addButton(in root: AXUIElement) -> AXUIElement? {
  var pending = [root]
  var visited = 0
  while let element = pending.popLast(), visited < 1024 {
    visited += 1
    if attribute(element, kAXIdentifierAttribute) as? String == "mc.spaces.add",
       attribute(element, kAXRoleAttribute) as? String == kAXButtonRole {
      return element
    }
    if let children = attribute(element, kAXChildrenAttribute) as? [AXUIElement] {
      pending.append(contentsOf: children)
    }
  }
  return nil
}

// WindowManager owns Mission Control on macOS 27. Earlier releases used Dock.
let roots = ["com.apple.WindowManager", "com.apple.dock"].flatMap {
  NSRunningApplication.runningApplications(withBundleIdentifier: $0)
}.map { AXUIElementCreateApplication($0.processIdentifier) }
let deadline = ProcessInfo.processInfo.systemUptime + 3
repeat {
  for root in roots {
    AXUIElementSetMessagingTimeout(root, 0.15)
    if let button = addButton(in: root) {
      exit(AXUIElementPerformAction(button, kAXPressAction as CFString) == .success ? 0 : 2)
    }
  }
  Thread.sleep(forTimeInterval: 0.1)
} while ProcessInfo.processInfo.systemUptime < deadline
exit(2)
