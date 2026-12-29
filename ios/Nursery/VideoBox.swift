import AVFoundation
import SwiftUI

/// Any video: pinch to zoom, drag to look around, double-tap to zoom in or out, and a button for the whole screen.
struct VideoBox<Video: View, Controls: View>: View {
    @ViewBuilder let video: Video
    @ViewBuilder let controls: Controls  // shown under the picture on the full screen, where the page's own controls are hidden
    @State private var full = false

    var body: some View {
        Zoomable { video }
            .aspectRatio(16 / 9, contentMode: .fit)
            .overlay(alignment: .bottomTrailing) { sizeButton("Full screen", "arrow.up.left.and.arrow.down.right") { full = true } }
            .fullScreenCover(isPresented: $full) {
                VStack(spacing: 0) {
                    Zoomable { video.aspectRatio(16 / 9, contentMode: .fit) }
                        .overlay(alignment: .topTrailing) { sizeButton("Close full screen", "xmark") { full = false } }
                    controls.padding(.vertical, 8)
                }
                .background(.black)
                .environment(\.colorScheme, .dark)
            }
    }

    private func sizeButton(_ label: String, _ icon: String, action: @escaping () -> Void) -> some View {
        Button(label, systemImage: icon, action: action)
            .labelStyle(.iconOnly).foregroundStyle(.white)
            .frame(width: 44, height: 44).background(.black.opacity(0.45), in: Circle()).padding(6)
    }
}

/// iOS's own zooming, as in Photos: it grows where the fingers are, and the picture can be moved while pinching.
private struct Zoomable<Content: View>: UIViewRepresentable {
    @ViewBuilder let content: Content

    final class Scroller: UIScrollView, UIScrollViewDelegate {
        let host: UIHostingController<Content>

        init(_ content: Content) {
            host = UIHostingController(rootView: content)
            super.init(frame: .zero)
            host.safeAreaRegions = []
            host.view.backgroundColor = .clear
            addSubview(host.view)
            delegate = self
            maximumZoomScale = 6
            showsHorizontalScrollIndicator = false
            showsVerticalScrollIndicator = false
            contentInsetAdjustmentBehavior = .never
            let twice = UITapGestureRecognizer(target: self, action: #selector(tappedTwice))
            twice.numberOfTapsRequired = 2
            addGestureRecognizer(twice)
        }

        required init?(coder: NSCoder) { fatalError("not used") }

        override func layoutSubviews() {
            super.layoutSubviews()
            // bounds.origin moves while scrolling; only a new size (rotating the phone) starts over at normal zoom
            guard host.view.bounds.size != bounds.size else { return }
            zoomScale = 1
            host.view.frame = CGRect(origin: .zero, size: bounds.size)
            contentSize = bounds.size
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { host.view }

        @objc private func tappedTwice(_ tap: UITapGestureRecognizer) {
            guard zoomScale == 1 else { return setZoomScale(1, animated: true) }
            let spot = tap.location(in: host.view), size = CGSize(width: bounds.width / 2.5, height: bounds.height / 2.5)
            zoom(to: CGRect(x: spot.x - size.width / 2, y: spot.y - size.height / 2, width: size.width, height: size.height), animated: true)
        }
    }

    func makeUIView(context: Context) -> Scroller { Scroller(content) }
    func updateUIView(_ view: Scroller, context: Context) { view.host.rootView = content }
}

/// The bare picture of a player, without Apple's controls on top of it.
struct PlayerView: UIViewRepresentable {
    let player: AVPlayer

    final class Screen: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
    }

    func makeUIView(context: Context) -> Screen {
        let view = Screen()
        (view.layer as! AVPlayerLayer).player = player
        #if targetEnvironment(simulator)
        player.isMuted = true  // the simulator would play the recording through the Mac's speakers
        #endif
        return view
    }

    func updateUIView(_ view: Screen, context: Context) {}
}

struct SpeedMenu: View {
    let speeds: [Float]
    @Binding var speed: Float

    var body: some View {
        Menu {
            Picker("Speed", selection: $speed) { ForEach(speeds, id: \.self) { Text(Self.name($0)).tag($0) } }
        } label: {
            Text(Self.name(speed)).font(.callout.bold().monospacedDigit()).frame(minWidth: 52, minHeight: 44)
        }
        .accessibilityLabel("Speed").accessibilityValue(Self.name(speed))
    }

    private static func name(_ speed: Float) -> String { speed.formatted() + "×" }
}

/// Play, position and speed for a clip or time-lapse, placed under the picture.
struct PlayerControls: View {
    let player: AVPlayer
    @Binding var speed: Float
    @State private var playing = true
    @State private var position = 0.0
    @State private var length = 1.0
    @State private var dragging = false

    var body: some View {
        HStack(spacing: 12) {
            Button(playing ? "Pause" : "Play", systemImage: playing ? "pause.fill" : "play.fill") {
                if playing { player.pause() } else {
                    if position >= length - 0.1 { player.seek(to: .zero) }
                    player.rate = speed
                }
                playing.toggle()
            }
            .labelStyle(.iconOnly).font(.title2).frame(width: 44, height: 44)
            Slider(value: $position, in: 0...length) { dragging = $0 }
                .accessibilityLabel("Position")
            Text(Duration.seconds(position), format: .time(pattern: .minuteSecond)).font(.caption.monospacedDigit())
            SpeedMenu(speeds: [0.25, 0.5, 1, 2, 5, 10], speed: $speed)
        }
        .padding(.horizontal)
        .onChange(of: speed) { if playing { player.rate = speed } }
        .onChange(of: position) { if dragging { player.seek(to: CMTime(seconds: position, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) } }
        .task {
            while !Task.isCancelled {
                if let seconds = player.currentItem?.duration.seconds, seconds.isFinite, seconds > 0 { length = seconds }
                if !dragging {
                    position = min(length, max(0, player.currentTime().seconds))
                    playing = player.rate > 0
                }
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
    }
}
