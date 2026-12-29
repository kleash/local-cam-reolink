// Lullaby's status in the Mac's menu bar. It only reads nursery.py's status; it controls nothing.
// Build: swiftc -O menubar.swift -o ../bin/lullaby-menubar
// Started at login by ~/Library/LaunchAgents/com.nursery-cam.menubar.plist
import AppKit

struct Status: Decodable { let cameraOnline, cameraControl, atHome: Bool }
struct Camera: Decodable { let privacy: Bool }
struct Switches: Decodable { let listeningOn, recordingOn, cryAlert: Bool }
struct Event: Decodable { let ts: Double; let title: String }

func get<T: Decodable>(_ path: String) async throws -> T {
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    let request = URLRequest(url: URL(string: "http://127.0.0.1:8787/\(path)")!, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
    return try decoder.decode(T.self, from: try await URLSession.shared.data(for: request).0)
}

@MainActor final class Bar: NSObject, NSApplicationDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)

    func applicationDidFinishLaunching(_ notification: Notification) {
        item.autosaveName = "lullaby"  // keeps the place it was dragged to
        show("ellipsis", "Checking…", [])
        Task {
            while true {
                await refresh()
                try? await Task.sleep(for: .seconds(10))
            }
        }
    }

    func refresh() async {
        do {
            let status: Status = try await get("status"), camera: Camera = try await get("camera")
            let switches: Switches = try await get("settings"), events: [Event] = try await get("events?limit=1")
            var lines = [
                "Microphone: \(camera.privacy || !switches.listeningOn ? "off" : "on")",
                "Recording: \(camera.privacy || !switches.recordingOn ? "off" : "on")",
                "Crying alert: \(switches.cryAlert ? "on" : "off")",
            ]
            if let last = events.first {
                lines.append("Last event: \(last.title), \(Date(timeIntervalSince1970: last.ts).formatted(.dateTime.weekday().hour().minute()))")
            }
            if camera.privacy {
                show("eye.slash.fill", status.atHome ? "Privacy mode, because you're home" : "Privacy mode", lines)
            } else if !status.cameraOnline {
                show("exclamationmark.triangle.fill", "Camera offline", lines)
            } else if !status.cameraControl {
                show("exclamationmark.triangle.fill", "Video works, camera controls are connecting", lines)
            } else {
                show("moon.zzz.fill", "Camera online", lines)
            }
        } catch {
            show("exclamationmark.triangle.fill", "The camera server isn't answering", ["macOS starts it again by itself.", "If this stays for minutes, see ~/Library/Logs/nursery-cam.log"])
        }
    }

    func show(_ icon: String, _ headline: String, _ lines: [String]) {
        item.button?.image = NSImage(systemSymbolName: icon, accessibilityDescription: "Lullaby: \(headline)")
        item.button?.toolTip = "Lullaby: \(headline)"
        let menu = NSMenu()
        menu.addItem(.sectionHeader(title: "Lullaby"))
        for line in [headline] + lines { menu.addItem(withTitle: line, action: nil, keyEquivalent: "") }
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
        item.menu = menu
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared, bar = Bar()
    app.delegate = bar
    app.setActivationPolicy(.accessory)
    app.run()
}
