// The app's two windows, made in one place so that the screenshot hook draws
// what a person sees, title bar included.
import AppKit
import NiceDNSKit
import SwiftUI

enum Windows {
    static func main(_ model: AppModel, openSettings: @escaping () -> Void) -> NSWindow {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 700),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable],
                         backing: .buffered, defer: false)
        w.title = "nice-dns"
        w.contentMinSize = NSSize(width: 680, height: 560)
        w.isReleasedWhenClosed = false
        w.contentView = NSHostingView(rootView: WindowView(model: model))
        let gear = NSTitlebarAccessoryViewController()
        gear.layoutAttribute = .trailing
        let host = NSHostingView(rootView: GearButton(model: model, action: openSettings))
        host.frame.size = NSSize(width: 44, height: 28)
        gear.view = host
        w.addTitlebarAccessoryViewController(gear)
        return w
    }

    /// Settings is as tall as what it holds.
    static func settings(_ model: AppModel) -> NSWindow {
        let host = NSHostingController(rootView: SettingsView(model: model))
        host.sizingOptions = [.preferredContentSize]
        let w = NSWindow(contentViewController: host)
        w.styleMask = [.titled, .closable]
        w.title = "nice-dns Settings"
        w.isReleasedWhenClosed = false
        return w
    }
}

/// Opens Settings; there is nothing to set while nothing is installed.
struct GearButton: View {
    @ObservedObject var model: AppModel
    let action: () -> Void

    var body: some View {
        // The place is kept while the gear is away, so that it can come back.
        ZStack {
            if model.installed {
                Button(action: action) { Image(systemName: "gearshape").font(.system(size: 15)) }
                    .buttonStyle(.borderless)
                    .help("Settings (⌘,)")
                    .accessibilityLabel("Settings")
            }
        }
        .frame(width: 44, height: 28)
    }
}
