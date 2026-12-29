import AVFoundation
import SwiftUI

/// Plays back any moment of a day. Drag the timeline to move, pinch it to zoom; a preview picture follows the finger.
struct HistoryView: View {
    @StateObject private var previews = Previews()
    @Environment(\.verticalSizeClass) private var height
    @AppStorage("historyHD") private var fullQuality = false
    @State private var time = Date.now.addingTimeInterval(-15 * 60)
    @State private var day: DayOverview?
    @State private var loaded = ""  // which playlist the player holds
    @State private var player = AVPlayer()
    @State private var span: Double = 3 * 3600  // seconds of timeline on screen
    @State private var dragStart: Date?
    @State private var zoomStart: Double?
    @State private var seeking = false
    @State private var speed: Float = 1
    @State private var paused = false
    @State private var nothingAfter: Date?  // the end of the day's footage, when a later time is chosen
    @State private var problem: String?

    /// Faster than 2x, full quality drops to 2 or 3 pictures a second; the small copies stay smooth.
    private var quality: String { fullQuality && speed <= 2 ? "recordings" : "light" }
    private var dayStart: Date { Calendar.current.startOfDay(for: time) }

    var body: some View {
        NavigationStack {
            VStack(spacing: 8) {
                VideoBox { picture } controls: { fullScreenControls }
                controls
                legend

                Form {
                    DatePicker("Go to", selection: Binding(get: { time }, set: { go(to: $0) }), in: ...Date.now)
                    Section {
                        videoLink("Time-lapse, 7:00 to 19:00", "timelapse", 7, 19)
                        videoLink("Time-lapse, 19:00 to 7:00", "timelapse", 19, 31)
                        videoLink("Highlights of the day", "reel", 7, 19)
                        videoLink("Highlights of the night", "reel", 19, 31)
                    } header: {
                        Text(dayStart, format: .dateTime.weekday(.wide).day().month())
                    }
                }
            }
            .navigationTitle("History")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                Toggle("HD", isOn: $fullQuality).toggleStyle(.button).accessibilityLabel("Full quality")
            }
            .task(id: "\(dayStart.dayName) \(quality)") { await load() }
            .task { await followPlayer() }
            .task(id: dragStart == nil ? -1 : Int(time.timeIntervalSince1970 / 10)) { if dragStart != nil { await previews.sharpen(time, in: day) } }
            .onDisappear { player.pause() }
        }
    }

    private var picture: some View {
        ZStack {
            Color.black
            PlayerView(player: player)
            if dragStart != nil || seeking, let picture = previews.picture {
                Image(uiImage: picture).resizable().aspectRatio(16 / 9, contentMode: .fit)
            }
            if let problem {
                Text(problem).foregroundStyle(.white).padding().background(.black.opacity(0.6))
            } else if let nothingAfter, dragStart == nil {
                Color.black
                Text("Nothing recorded after \(nothingAfter, format: .dateTime.hour().minute())").foregroundStyle(.white)
            }
        }
    }

    private var controls: some View {
        VStack(spacing: 8) {
            HStack {
                Text(dayStart, format: .dateTime.weekday().day().month()).foregroundStyle(.secondary)
                Spacer()
                Button("Zoom out", systemImage: "minus.magnifyingglass") { zoom(to: span * 2) }
                Button("Zoom in", systemImage: "plus.magnifyingglass") { zoom(to: span / 2) }
            }
            .labelStyle(.iconOnly).font(.title3).padding(.horizontal)
            timeline
            playback
        }
    }

    /// Held sideways there is only room for one row under the picture.
    @ViewBuilder private var fullScreenControls: some View {
        if height == .compact {
            HStack(spacing: 12) {
                playButton
                Text(time, format: .dateTime.hour().minute().second()).font(.callout.monospacedDigit())
                timeline
                SpeedMenu(speeds: [1, 2, 5, 10], speed: $speed)
            }
            .labelStyle(.iconOnly).font(.title3)
            .onChange(of: speed) { play() }
        } else { controls }
    }

    private var playButton: some View {
        Button(paused ? "Play" : "Pause", systemImage: paused ? "play.fill" : "pause.fill") {
            paused.toggle()
            if paused { player.pause() } else { play() }
        }
        .frame(width: 44, height: 44)
    }

    private var playback: some View {
        HStack {
            Text(time, format: .dateTime.hour().minute().second()).font(.callout.monospacedDigit())
            Spacer()
            jump("gobackward.30", -30, "Back 30 seconds")
            playButton
            jump("goforward.30", 30, "Forward 30 seconds")
            Spacer()
            SpeedMenu(speeds: [1, 2, 5, 10], speed: $speed)
        }
        .labelStyle(.iconOnly).font(.title3).padding(.horizontal)
        .onChange(of: speed) { play() }
    }

    private var legend: some View {
        HStack(spacing: 10) {
            ForEach([("Recorded", Color.gray), ("Motion", NurseryEvent.color("motion")), ("Person", NurseryEvent.color("person")), ("Loud", NurseryEvent.color("sound")), ("Crying", NurseryEvent.color("cry"))], id: \.0) { name, color in
                HStack(spacing: 4) {
                    RoundedRectangle(cornerRadius: 1.5).fill(color).frame(width: 4, height: 12)
                    Text(name)
                }
            }
        }
        .font(.caption2).foregroundStyle(.secondary).accessibilityHidden(true)
    }

    // MARK: Timeline

    private var timeline: some View {
        GeometryReader { area in
            let width = area.size.width
            Canvas { context, size in
                func x(_ t: Double) -> Double { size.width / 2 + (t - time.timeIntervalSince1970) / span * size.width }
                let bar = CGRect(x: 0, y: 18, width: size.width, height: size.height - 18)
                context.fill(Path(bar), with: .color(.gray.opacity(0.15)))
                for part in day?.recordings ?? [] where x(part[0] + part[1]) > 0 && x(part[0]) < size.width {
                    context.fill(Path(CGRect(x: x(part[0]), y: bar.minY, width: max(1, x(part[0] + part[1]) - x(part[0]) + 0.5), height: bar.height)), with: .color(.gray.opacity(0.45)))
                }
                for event in day?.events ?? [] where (0...size.width).contains(x(event.ts)) {
                    context.fill(Path(roundedRect: CGRect(x: x(event.ts) - 1.5, y: bar.minY + 6, width: 3, height: bar.height - 12), cornerRadius: 1.5), with: .color(NurseryEvent.color(event.kind)))
                }
                let step = [60.0, 300, 900, 1800, 3600, 7200, 14400].first { span / $0 <= 7 } ?? 21600
                var tick = dayStart.timeIntervalSince1970 + (((time.timeIntervalSince1970 - span / 2 - dayStart.timeIntervalSince1970) / step).rounded(.up)) * step
                while x(tick) < size.width {
                    context.draw(Text(Date(timeIntervalSince1970: tick), format: .dateTime.hour().minute()).font(.caption2).foregroundStyle(.secondary), at: CGPoint(x: x(tick), y: 7))
                    context.fill(Path(CGRect(x: x(tick), y: bar.minY, width: 0.5, height: 6)), with: .color(.secondary))
                    tick += step
                }
                context.fill(Path(CGRect(x: size.width / 2 - 1, y: bar.minY - 2, width: 2, height: bar.height + 2)), with: .color(.primary))
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 2)
                    .onChanged { drag in
                        if dragStart == nil { dragStart = time; player.pause() }
                        time = clamp(dragStart!.addingTimeInterval(-drag.translation.width / width * span))
                        previews.show(time, in: day)
                    }
                    .onEnded { _ in dragStart = nil; Task { await seek() } }
            )
            .simultaneousGesture(
                MagnifyGesture()
                    .onChanged { pinch in
                        if zoomStart == nil { zoomStart = span }
                        zoom(to: zoomStart! / pinch.magnification)
                    }
                    .onEnded { _ in zoomStart = nil }
            )
        }
        .frame(height: height == .compact ? 52 : 72)
        .accessibilityElement()
        .accessibilityLabel("Timeline")
        .accessibilityValue(Text(time, format: .dateTime.hour().minute()))
        .accessibilityAdjustableAction { go(to: time.addingTimeInterval($0 == .increment ? 60 : -60)) }
    }

    private func zoom(to seconds: Double) { span = min(86400, max(600, seconds)) }

    /// Dragging stays within the day; the date picker changes days.
    private func clamp(_ date: Date) -> Date { min(max(date, dayStart), min(dayStart.addingTimeInterval(86399), .now)) }

    private func jump(_ icon: String, _ seconds: Double, _ label: String) -> some View {
        Button(label, systemImage: icon) { go(to: time.addingTimeInterval(seconds)) }
    }

    private func videoLink(_ title: String, _ kind: String, _ from: Double, _ to: Double) -> some View {
        let start = Int(dayStart.timeIntervalSince1970 + from * 3600), end = Int(dayStart.timeIntervalSince1970 + to * 3600)
        return NavigationLink(title) { ClipView(title: title, path: "\(kind)/\(start)-\(end).mp4") }
    }

    // MARK: Playback

    private func go(to date: Date) {
        let sameDay = Calendar.current.isDate(date, inSameDayAs: time)
        time = min(date, .now)
        previews.show(time, in: day)
        if sameDay { Task { await seek() } }  // another day loads through .task(id:)
    }

    private func load() async {
        let name = dayStart.dayName
        do {
            let overview: DayOverview = try await API.get("days/\(name)")
            guard !Task.isCancelled else { return }
            day = overview
            let item = AVPlayerItem(url: API.url("\(quality)/\(name).m3u8"))
            player.replaceCurrentItem(with: item)
            while item.status == .unknown { try await Task.sleep(for: .milliseconds(50)) }
            if item.status == .failed { throw item.error ?? APIError(message: "Can't play this recording.") }
            loaded = name
            problem = nil
            await seek(reload: false)
            await previews.load(name, around: time)
        } catch {
            guard !Task.isCancelled else { return }
            player.replaceCurrentItem(with: nil)
            day = nil
            loaded = ""
            problem = error.localizedDescription
        }
    }

    private func play() {
        if !paused, nothingAfter == nil { player.rate = speed }
    }

    private func seek(reload: Bool = true) async {
        guard let day, let item = player.currentItem, loaded == dayStart.dayName else { return }
        // today's playlist ends where it was loaded; fetch it again when asked for something newer
        if reload, let last = day.recordings.last, time.timeIntervalSince1970 > last[0] + last[1] + 90, Date.now.timeIntervalSince1970 - last[0] > 240, Calendar.current.isDateInToday(time) {
            loaded = ""
            return await load()
        }
        if let last = day.recordings.last, time.timeIntervalSince1970 > last[0] + last[1] + 5 {
            player.pause()
            seeking = false
            return nothingAfter = Date(timeIntervalSince1970: last[0] + last[1])
        }
        nothingAfter = nil
        seeking = true
        let done = await item.seek(to: CMTime(seconds: day.position(of: time), preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        guard done else { return }  // a newer jump took over
        play()
        seeking = false
    }

    private func followPlayer() async {
        while !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(500))
            if dragStart == nil, !seeking, player.rate > 0, let now = day?.time(at: player.currentTime().seconds) { time = now }
        }
    }
}

struct DayOverview: Decodable {
    struct Mark: Decodable { let ts: Double; let kind: String }
    let recordings: [[Double]]  // [start, seconds], in the order the playlist plays them
    let events: [Mark]

    /// Seconds into the day's playlist where `time` was recorded, or where the next recording starts if nothing was recorded then.
    /// (AVPlayer's own seek(to: Date) and currentDate() ignore gaps between recordings and are minutes off.)
    func position(of time: Date) -> Double {
        var position = 0.0
        for part in recordings {
            if time.timeIntervalSince1970 < part[0] + part[1] { return position + max(0, time.timeIntervalSince1970 - part[0]) }
            position += part[1]
        }
        return position
    }

    /// The other way round: when the picture at this point of the playlist was recorded.
    func time(at position: Double) -> Date? {
        var left = position
        for part in recordings {
            if left < part[1] { return Date(timeIntervalSince1970: part[0] + left) }
            left -= part[1]
        }
        return nil
    }
}

/// The pictures shown while dragging: one per minute for the whole day, loaded ahead, and a sharper one every 10 seconds when the finger rests.
@MainActor final class Previews: ObservableObject {
    @Published var picture: UIImage?
    private var minutes: [Int: Data] = [:]
    private var strips: [Int: UIImage] = [:]

    func load(_ day: String, around time: Date) async {
        let hour = Calendar.current.component(.hour, from: time)
        for h in (0..<24).sorted(by: { abs($0 - hour) < abs($1 - hour) }) {
            guard !Task.isCancelled else { return }
            if let found: [String: Data] = try? await API.get("previews/\(day)\(String(format: "%02d", h))") {
                for (start, data) in found { minutes[Int(start) ?? 0] = data }
            }
        }
    }

    func show(_ time: Date, in day: DayOverview?) {
        guard let start = Self.recording(at: time, in: day) else { return }
        if let strip = strips[start] { picture = Self.cell(of: strip, second: time.timeIntervalSince1970 - Double(start)) }
        else { picture = minutes[start].flatMap { UIImage(data: $0) } }  // no picture yet beats an old one from another time
    }

    func sharpen(_ time: Date, in day: DayOverview?) async {
        guard let start = Self.recording(at: time, in: day), strips[start] == nil, (try? await Task.sleep(for: .milliseconds(120))) != nil else { return }
        let name = Date(timeIntervalSince1970: Double(start)).recordingName
        guard let data = try? await API.send("GET", "light/\(name).strip.jpg"), let strip = UIImage(data: data) else { return }
        strips[start] = strip
        if !Task.isCancelled { show(time, in: day) }
    }

    private static func recording(at time: Date, in day: DayOverview?) -> Int? {
        (day?.recordings.last { $0[0] <= time.timeIntervalSince1970 } ?? day?.recordings.first).map { Int($0[0]) }
    }

    private static func cell(of strip: UIImage, second: Double) -> UIImage? {
        guard let image = strip.cgImage else { return nil }
        let width = image.width / 6, index = min(5, max(0, Int(second / 10)))
        return image.cropping(to: CGRect(x: index * width, y: 0, width: width, height: image.height)).map { UIImage(cgImage: $0) }
    }
}

extension Date {
    private func named(_ format: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = format
        return formatter.string(from: self)
    }
    var dayName: String { named("yyyyMMdd") }
    var recordingName: String { named("yyyyMMdd-HHmmss") }
}
