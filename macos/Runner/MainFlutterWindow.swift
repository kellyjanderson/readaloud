import Cocoa
import FlutterMacOS

private func traceStartup(_ stage: String) {
  guard ProcessInfo.processInfo.environment["READALOUD_TRACE_STARTUP"] == "1" else { return }
  NSLog("[read_aloud.startup] %@ unixMicros=%lld uptime=%.6f", stage,
    Int64(Date().timeIntervalSince1970 * 1_000_000), ProcessInfo.processInfo.systemUptime)
}

// Forward the maintained generated registration unchanged. The interval between
// registrar calls brackets the preceding plugin's synchronous registration.
private final class StartupTracingRegistry: NSObject, FlutterPluginRegistry {
  let registry: FlutterPluginRegistry
  init(_ registry: FlutterPluginRegistry) { self.registry = registry }
  func registrar(forPlugin key: String) -> FlutterPluginRegistrar {
    traceStartup("registrar \(key)")
    return registry.registrar(forPlugin: key)
  }
  func valuePublished(byPlugin key: String) -> NSObject? {
    return registry.valuePublished(byPlugin: key)
  }
}

class MainFlutterWindow: NSWindow {
  private var placementTimer: Timer?
  private var savedOpacity: CGFloat?

  override func order(_ place: NSWindow.OrderingMode, relativeTo otherWin: Int) {
    guard QADesktop.spaceID != nil else {
      super.order(place, relativeTo: otherWin)
      return
    }
    if place == .out {
      super.order(place, relativeTo: otherWin)
      finishPlacementCheck()
      return
    }
    if savedOpacity == nil { savedOpacity = alphaValue }
    alphaValue = 0
    super.order(place, relativeTo: otherWin)
    guard placementTimer == nil else { return }
    // AppKit commits ordering after this run-loop pass. Keep the window
    // transparent until WindowServer publishes its membership.
    let deadline = ProcessInfo.processInfo.systemUptime + 2
    let timer = Timer(timeInterval: 0.025, repeats: true) { [weak self] timer in
      guard let self, self.placementTimer === timer else { timer.invalidate(); return }
      if QADesktop.isPlaced(self) {
        self.finishPlacementCheck()
      } else if ProcessInfo.processInfo.systemUptime >= deadline {
        QADesktop.fail("WindowServer did not confirm the QA window's desktop within two seconds.")
      }
    }
    placementTimer = timer
    RunLoop.main.add(timer, forMode: .common)
  }

  private func finishPlacementCheck() {
    placementTimer?.invalidate()
    placementTimer = nil
    if let savedOpacity { alphaValue = savedOpacity }
    savedOpacity = nil
  }

  override func awakeFromNib() {
    if QADesktop.spaceID != nil {
      level = .normal
      collectionBehavior = [.managed, .fullScreenNone, .fullScreenDisallowsTiling]
      if #available(macOS 13.0, *) { collectionBehavior.insert(.primary) }
    }
    traceStartup("awake enter")
    let flutterViewController = FlutterViewController()
    traceStartup("FlutterViewController created")
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)
    traceStartup("view attached")

    if ProcessInfo.processInfo.environment["READALOUD_TRACE_STARTUP"] == "1" {
      RegisterGeneratedPlugins(registry: StartupTracingRegistry(flutterViewController))
    } else {
      RegisterGeneratedPlugins(registry: flutterViewController)
    }
    traceStartup("plugins registered")
    (NSApp.delegate as? AppDelegate)?.configureDocumentAccessChannel(
      using: flutterViewController
    )
    traceStartup("document channel configured")

    super.awakeFromNib()
    traceStartup("awake complete")
  }
}
