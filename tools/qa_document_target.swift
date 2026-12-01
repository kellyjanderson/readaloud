import AppKit
import Darwin

// Environment options on 'open' apply only to a new process. Check every
// existing candidate before asking LaunchServices to deliver a document.
func refuse(_ message: String) -> Never {
  FileHandle.standardError.write(Data((message + "\n").utf8))
  exit(EX_UNAVAILABLE)
}

let arguments = Array(CommandLine.arguments.dropFirst())
guard arguments.count == 3 else { exit(EX_USAGE) }
let target = URL(fileURLWithPath: arguments[0]).resolvingSymlinksInPath()
guard let identifier = Bundle(url: target)?.bundleIdentifier else {
  refuse("Could not identify the QA application.")
}
let running = NSRunningApplication.runningApplications(withBundleIdentifier: identifier)
if running.isEmpty { exit(0) }
guard running.count == 1, let app = running.first,
      app.bundleURL?.resolvingSymlinksInPath().path == target.path else {
  refuse("The bundle identifier is shared by multiple or different running readers. Use a separate QA bundle identifier.")
}

let ps = Process()
let output = Pipe()
ps.executableURL = URL(fileURLWithPath: "/bin/ps")
ps.arguments = ["eww", "-p", String(app.processIdentifier), "-o", "command="]
ps.standardOutput = output
do {
  try ps.run()
} catch {
  refuse("Could not inspect the running QA reader.")
}
let data = output.fileHandleForReading.readDataToEndOfFile()
ps.waitUntilExit()
let fields = Set(String(decoding: data, as: UTF8.self).split(whereSeparator: { $0.isWhitespace }).map(String.init))
guard ps.terminationStatus == 0, fields.contains(arguments[1]), fields.contains(arguments[2]) else {
  refuse("The running reader was launched without this QA desktop and audio route. Use a separate QA bundle.")
}
