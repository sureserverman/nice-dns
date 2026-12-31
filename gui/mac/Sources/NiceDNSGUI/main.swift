// nice-dns's macOS menu-bar app. With no argument it runs the menu-bar item
// and its window. The hooks exist for tests and proofs, as in the Linux GUI:
//   --check                 read the status once, print one line, exit 0/1/2
//   --screenshot <png> [--view main|settings]
//                           draw the window, or Settings, with the current status into a PNG
//   --screenshot-panel <png> draw the menu-bar panel with the current status into a PNG
//   --run-action <id> --exit  run one action with no dialog, print the pane, exit with its status
import AppKit
import NiceDNSKit
import SwiftUI

let usage = "usage: NiceDNSGUI [--check | --version | --screenshot <png> [--view main|settings] | --screenshot-panel <png> | --screenshot-status-items <png> | --run-action <id> --exit]"

func version() -> String {
    (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "dev"
}

/// What `--screenshot` draws.
enum Picture: String {
    case main, settings, panel, statusItems
}

/// `--run-action <id> --exit`: run action `id` through the same ActionRun the
/// window uses, print the pane's text and exit with the action's status. It
/// needs no window, so it runs over ssh as well.
func runAction(_ id: String) -> Never {
    guard Actions.lookup(id)?.program != nil else {
        FileHandle.standardError.write("nice-dns-gui: '\(id)' is not an action that runs a command\n".data(using: .utf8)!)
        exit(2)
    }
    let run = ActionRun(id: id)
    run.start(environment: ProcessInfo.processInfo.environment, queue: .main) { r in
        guard r.end != nil else { return }
        print(r.paneText, terminator: "")
        exit(r.exitStatus.clamped)
    }
    dispatchMain()
}

/// `--screenshot <png> [--view main|settings]` and `--screenshot-panel <png>`:
/// the window, or the menu-bar panel, as it shows the status now, drawn by
/// AppKit into a bitmap (`bitmapImageRepForCachingDisplay`) from an off-screen
/// window: no Screen Recording permission, no window on screen. For evidence
/// shots only, these environment variables steer them:
///   NICE_DNS_GUI_APPEARANCE=light|dark   force the appearance
///   NICE_DNS_GUI_NOW=<epoch>             pin the time every "ago" counts from
///   NICE_DNS_GUI_SIZE=<w>x<h>            the window's content size (default 760x700; Settings and the panel have their own)
///   NICE_DNS_GUI_SHOT_RUN=<id>           run one action first, and wait NICE_DNS_GUI_SHOT_WAIT
///                                        seconds (default 2): refused unless the command is a fake
///                                        (its path holds /fakebin/), so a proof never touches a stack
///   NICE_DNS_GUI_SHOT_OUTPUT=1           open the output drawer
///   NICE_DNS_GUI_SHOT_STEP=<step>        open that step of the path (computer, pihole, unbound, tor, resolver)
/// `--screenshot-status-items <png>` draws the menu-bar symbol of every level.
func screenshot(_ path: String, _ picture: Picture = .main) -> Int32 {
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    let env = ProcessInfo.processInfo.environment
    let model = AppModel()
    model.show(AppModel.read(environment: model.environment))
    if let s = env["NICE_DNS_GUI_SHOT_STEP"] { model.step = PathNodeID(rawValue: s) }
    if let id = env["NICE_DNS_GUI_SHOT_RUN"] {
        guard let argv = try? ActionRun.argv(id, choices: nil, environment: env), let program = argv.first, program.contains("/fakebin/") else {
            FileHandle.standardError.write("nice-dns-gui: screenshot: NICE_DNS_GUI_SHOT_RUN runs only fake commands (a path with /fakebin/)\n".data(using: .utf8)!)
            return 2
        }
        model.run(id)
        RunLoop.main.run(until: Date().addingTimeInterval(Double(env["NICE_DNS_GUI_SHOT_WAIT"] ?? "") ?? 2))
    }
    if env["NICE_DNS_GUI_SHOT_OUTPUT"] == "1" { model.outputOpen = true }
    if picture == .settings && !model.installed {
        FileHandle.standardError.write("nice-dns-gui: screenshot: there are no settings while nothing is installed\n".data(using: .utf8)!)
        return 1
    }
    let w: NSWindow
    switch picture {
    case .main:
        w = Windows.main(model, openSettings: {})
        let p = (env["NICE_DNS_GUI_SIZE"] ?? "").split(separator: "x").compactMap { Double($0) }
        if p.count == 2 { w.setContentSize(NSSize(width: p[0], height: p[1])) }
    case .settings:
        w = Windows.settings(model)
    case .panel, .statusItems:
        // The popover draws its own material; the hook stands in for it with the window colour.
        let h: NSView = picture == .panel
            ? NSHostingView(rootView: MenuPanel(model: model, close: {}, openWindow: {}, openSettings: {}).background(Color(nsColor: .windowBackgroundColor)))
            : NSHostingView(rootView: StatusItemSheet().background(Palette.window))
        w = NSWindow(contentRect: NSRect(origin: .zero, size: h.fittingSize), styleMask: [.titled], backing: .buffered, defer: false)
        w.contentView = h
    }
    w.setFrameOrigin(NSPoint(x: -10000, y: -10000))
    switch env["NICE_DNS_GUI_APPEARANCE"] {
    case "dark"?: w.appearance = NSAppearance(named: .darkAqua)
    case "light"?: w.appearance = NSAppearance(named: .aqua)
    default: break
    }
    // Key, so the controls are drawn active.
    app.setActivationPolicy(.accessory)
    app.activate(ignoringOtherApps: true)
    w.makeKeyAndOrderFront(nil)
    w.orderFrontRegardless()
    guard let content = w.contentView else { return 1 }
    // The two windows are drawn with their title bar, the others without.
    let host = [.main, .settings].contains(picture) ? content.superview ?? content : content
    host.layoutSubtreeIfNeeded()
    host.display()
    RunLoop.main.run(until: Date().addingTimeInterval(1.5))
    guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
        FileHandle.standardError.write("nice-dns-gui: screenshot: no bitmap\n".data(using: .utf8)!)
        return 1
    }
    host.cacheDisplay(in: host.bounds, to: rep)
    guard let png = rep.representation(using: .png, properties: [:]) else { return 1 }
    do {
        try png.write(to: URL(fileURLWithPath: path))
    } catch {
        FileHandle.standardError.write("nice-dns-gui: screenshot: \(error)\n".data(using: .utf8)!)
        return 1
    }
    w.orderOut(nil)
    return 0
}

extension Int32 {
    var clamped: Int32 { Swift.min(Swift.max(self, 0), 255) }
}

let args = Array(CommandLine.arguments.dropFirst())
switch args.count {
case 0:
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
case 1 where args[0] == "--version":
    print("nice-dns-gui \(version())")
case 1 where args[0] == "--check":
    let (code, line) = statusCheck(environment: ProcessInfo.processInfo.environment)
    print(line)
    exit(code)
case 2 where args[0] == "--screenshot":
    exit(MainActor.assumeIsolated { screenshot(args[1]) })
case 2 where args[0] == "--screenshot-status-items":
    exit(MainActor.assumeIsolated { screenshot(args[1], .statusItems) })
case 2 where args[0] == "--screenshot-panel":
    exit(MainActor.assumeIsolated { screenshot(args[1], .panel) })
case 4 where args[0] == "--screenshot" && args[2] == "--view" && ["main", "settings"].contains(args[3]):
    exit(MainActor.assumeIsolated { screenshot(args[1], args[3] == "settings" ? .settings : .main) })
case 3 where args[0] == "--run-action" && args[2] == "--exit":
    runAction(args[1])
default:
    FileHandle.standardError.write((usage + "\n").data(using: .utf8)!)
    exit(2)
}
