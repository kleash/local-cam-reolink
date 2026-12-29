import AVFoundation
import SwiftUI
import UserNotifications
import WebRTC

/// One WebRTC connection to go2rtc, signalled through nursery.py's /rtc WebSocket.
/// Messages follow go2rtc's own web player: webrtc/offer, webrtc/answer, webrtc/candidate.
final class LiveStream: NSObject, ObservableObject, RTCPeerConnectionDelegate {
    struct Request: Equatable {
        var server: URL
        var source: String  // "cam" (full quality) or "cam_sub" (low data)
        var video: Bool  // false = picture off, used while the app is in the background
        var talk: Bool
        var sound: Bool
    }

    @Published var status = "Connecting…"
    @Published var videoTrack: RTCVideoTrack?

    private static let factory: RTCPeerConnectionFactory = {
        RTCInitializeSSL()
        return RTCPeerConnectionFactory(encoderFactory: RTCDefaultVideoEncoderFactory(), decoderFactory: RTCDefaultVideoDecoderFactory())
    }()

    private var soundTrack: RTCMediaStreamTrack?
    private var wanted: Request?
    private var peer: RTCPeerConnection?
    private var socket: URLSessionWebSocketTask?
    private var lost = false  // a warning about a lost connection is waiting or was given
    private var attempt = 0  // callbacks from an older attempt are ignored

    // shortcut: changing source/talk rebuilds the connection (about a second of black), switch to go2rtc's renegotiation if that annoys
    func connect(_ request: Request) {
        guard request != wanted else { return }
        var previous = wanted
        previous?.video = request.video
        previous?.sound = request.sound
        wanted = request
        // Locking the phone must not rebuild the connection: iOS suspends the app during the silent gap. Only the picture is switched off.
        // shortcut: video data still arrives while locked, switch to an audio-only stream if mobile data use matters
        if previous == request, peer != nil {
            videoTrack?.isEnabled = request.video
            soundTrack?.isEnabled = request.sound
        } else { start() }
    }

    func disconnect() {
        wanted = nil
        close()
    }

    private func close() {
        attempt += 1
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        peer?.close()
        peer = nil
        videoTrack = nil
        soundTrack = nil
    }

    private func start() {
        close()
        guard let request = wanted else { return }
        let attempt = self.attempt
        status = "Connecting…"

        // Always play-and-record: WebRTC's audio output never starts under the playback-only category (measured on an iPhone 16 Pro Max).
        let audio = RTCAudioSessionConfiguration.webRTC()
        audio.category = AVAudioSession.Category.playAndRecord.rawValue
        audio.mode = (request.talk ? AVAudioSession.Mode.videoChat : .default).rawValue
        audio.categoryOptions = [.defaultToSpeaker, .allowBluetooth]
        RTCAudioSessionConfiguration.setWebRTC(audio)

        let config = RTCConfiguration()
        config.sdpSemantics = .unifiedPlan  // no STUN/TURN: Tailscale already gives both ends a direct address
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        guard let peer = Self.factory.peerConnection(with: config, constraints: constraints, delegate: self) else {
            status = "Could not start video"
            return
        }
        self.peer = peer

        let receive = RTCRtpTransceiverInit()
        receive.direction = .recvOnly
        videoTrack = peer.addTransceiver(of: .video, init: receive)?.receiver.track as? RTCVideoTrack
        videoTrack?.isEnabled = request.video
        // Ask for Opus only: offered G.722, go2rtc sends the camera's AAC mislabelled as G.722 and nothing plays.
        let opus = Self.factory.rtpReceiverCapabilities(forKind: kRTCMediaStreamTrackKindAudio).codecs.filter { $0.name.lowercased() == "opus" }
        let sound = peer.addTransceiver(of: .audio, init: receive)
        try? sound?.setCodecPreferences(opus, error: ())
        soundTrack = sound?.receiver.track
        soundTrack?.isEnabled = request.sound
        if request.talk {
            let send = RTCRtpTransceiverInit()
            send.direction = .sendOnly
            let microphone = Self.factory.audioTrack(with: Self.factory.audioSource(with: constraints), trackId: "microphone")
            peer.addTransceiver(with: microphone, init: send)
        }

        var components = URLComponents(url: request.server.appending(path: "rtc"), resolvingAgainstBaseURL: false)!
        components.scheme = request.server.scheme == "http" ? "ws" : "wss"
        components.queryItems = [URLQueryItem(name: "src", value: request.source)]
        let socket = URLSession.shared.webSocketTask(with: components.url!)
        self.socket = socket
        socket.resume()
        listen(socket, attempt)

        peer.offer(for: constraints) { [weak self] offer, _ in
            guard let offer else { return }
            peer.setLocalDescription(offer) { _ in
                self?.send("webrtc/offer", offer.sdp, attempt)
            }
        }
    }

    private func send(_ type: String, _ value: String, _ attempt: Int) {
        DispatchQueue.main.async {
            guard attempt == self.attempt, let data = try? JSONEncoder().encode(["type": type, "value": value]) else { return }
            self.socket?.send(.string(String(decoding: data, as: UTF8.self))) { _ in }
        }
    }

    private func listen(_ socket: URLSessionWebSocketTask, _ attempt: Int) {
        socket.receive { [weak self] result in
            DispatchQueue.main.async {
                guard let self, attempt == self.attempt else { return }
                guard case .success(.string(let text)) = result,
                      let message = try? JSONDecoder().decode([String: String].self, from: Data(text.utf8))
                else {
                    if case .failure = result { self.retry(attempt, "Can't reach the nursery server") }
                    return
                }
                let value = message["value"] ?? ""
                switch message["type"] {
                case "webrtc/answer":
                    self.peer?.setRemoteDescription(RTCSessionDescription(type: .answer, sdp: value)) { _ in }
                case "webrtc/candidate":
                    self.peer?.add(RTCIceCandidate(sdp: value, sdpMLineIndex: 0, sdpMid: "0")) { _ in }
                case "error":
                    self.retry(attempt, value)
                default: break
                }
                self.listen(socket, attempt)
            }
        }
    }

    private func retry(_ attempt: Int, _ reason: String) {
        guard attempt == self.attempt else { return }
        close()
        status = reason
        if wanted?.video == false { warnIfStillLost() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            if let self, self.peer == nil, self.wanted != nil { self.start() }
        }
    }

    /// Listening with the phone locked and the connection drops: warn after 30 seconds unless it comes back. iOS delivers this even if it suspends the app.
    private func warnIfStillLost() {
        guard !lost else { return }
        lost = true
        let content = UNMutableNotificationContent()
        content.title = "Lost the monitor"
        content.body = "You were listening, but the sound has stopped. Check the Mac, the camera and your connection."
        content.sound = .default
        content.interruptionLevel = .timeSensitive
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "lost", content: content, trigger: UNTimeIntervalNotificationTrigger(timeInterval: 30, repeats: false)))
        // time to reconnect before iOS suspends the app
        var task = UIBackgroundTaskIdentifier.invalid
        task = UIApplication.shared.beginBackgroundTask { UIApplication.shared.endBackgroundTask(task) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 25) { UIApplication.shared.endBackgroundTask(task) }
    }

    // MARK: RTCPeerConnectionDelegate (called on WebRTC's own thread)

    func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
        DispatchQueue.main.async {
            if peerConnection === self.peer { self.send("webrtc/candidate", candidate.sdp, self.attempt) }
        }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {
        DispatchQueue.main.async {
            guard peerConnection === self.peer else { return }
            switch newState {
            case .connected, .completed:
                self.status = "Live"
                self.lost = false
                UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ["lost"])
            case .failed, .disconnected: self.retry(self.attempt, "Reconnecting…")
            default: break
            }
        }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}
}

struct VideoView: UIViewRepresentable {
    let track: RTCVideoTrack?

    final class Coordinator { var track: RTCVideoTrack? }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> RTCMTLVideoView {
        let view = RTCMTLVideoView()
        view.videoContentMode = .scaleAspectFit
        return view
    }

    func updateUIView(_ view: RTCMTLVideoView, context: Context) {
        guard context.coordinator.track !== track else { return }
        context.coordinator.track?.remove(view)
        track?.add(view)
        context.coordinator.track = track
    }
}
