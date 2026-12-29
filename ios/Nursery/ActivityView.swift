import AVFoundation
import SwiftUI

struct ActivityView: View {
    @State private var events: [NurseryEvent] = []
    @State private var problem: String?

    var body: some View {
        NavigationStack {
            List(events) { event in
                NavigationLink(value: event) {
                    HStack(spacing: 12) {
                        AsyncImage(url: API.url("events/\(event.id)/snapshot.jpg")) { image in
                            image.resizable().aspectRatio(contentMode: .fill)
                        } placeholder: {
                            Color.gray.opacity(0.2)
                        }
                        .frame(width: 96, height: 54).clipShape(RoundedRectangle(cornerRadius: 6))
                        VStack(alignment: .leading) {
                            Text(event.title).font(.headline)
                            Text(event.date, format: .dateTime.weekday().hour().minute()).font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .overlay {
                if let problem {
                    ContentUnavailableView("Can't load activity", systemImage: "wifi.exclamationmark", description: Text(problem))
                } else if events.isEmpty {
                    ContentUnavailableView("Nothing yet", systemImage: "moon.zzz", description: Text("Cries, sounds and visits will show up here."))
                }
            }
            .navigationTitle("Activity")
            .navigationDestination(for: NurseryEvent.self) { ClipView(title: $0.title, path: "events/\($0.id)/clip.mp4") }
            .refreshable { await load() }
            .task { await load() }
        }
    }

    private func load() async {
        do {
            events = try await API.get("events")
            problem = nil
        } catch {
            problem = error.localizedDescription
        }
    }
}

/// Downloads the clip once, then plays and shares that same file (the share sheet offers Save Video).
struct ClipView: View {
    let title: String
    let path: String
    @State private var file: URL?
    @State private var player = AVPlayer()
    @State private var speed: Float = 1
    @State private var problem: String?

    var body: some View {
        VStack {
            if file != nil {
                VideoBox { PlayerView(player: player) } controls: { PlayerControls(player: player, speed: $speed) }
                PlayerControls(player: player, speed: $speed)
            } else if let problem {
                ContentUnavailableView("No clip", systemImage: "video.slash", description: Text(problem))
            } else {
                ProgressView("Loading. A long time-lapse can take a minute.").padding()
            }
            Spacer()
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let file { ShareLink(item: file) }
        }
        .onDisappear { player.pause() }
        .task {
            guard file == nil else { return }
            do {
                let data = try await API.send("GET", path, timeout: 180)
                let target = FileManager.default.temporaryDirectory.appending(path: "nursery-" + path.replacing("/", with: "-"))
                try data.write(to: target)
                file = target
                player.replaceCurrentItem(with: AVPlayerItem(url: target))
                player.play()
            } catch {
                problem = error.localizedDescription
            }
        }
    }
}
