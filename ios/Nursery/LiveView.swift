import AVFoundation
import SwiftUI

struct LiveView: View {
    @StateObject private var stream = LiveStream()
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("server") private var server = ""
    @AppStorage("lowData") private var lowData = false
    @AppStorage("soundOn") private var soundOn = true
    @State private var talking = false
    @State private var settings: AlertSettings?
    @State private var confirmWake = false
    @State private var camera: CameraInfo?
    @State private var status: ServerStatus?
    @State private var problem: String?
    @AppStorage("autoPrivacy") private var autoPrivacy = false
    @State private var naming = false
    @State private var newPosition = ""

    private var request: LiveStream.Request {
        // In the background only the sound keeps coming, like a classic audio monitor.
        LiveStream.Request(server: API.base, source: lowData ? "cam_sub" : "cam", video: scenePhase != .background, talk: talking, sound: soundOn)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                VideoBox {
                    ZStack {
                        Color.black
                        VideoView(track: stream.videoTrack)
                        if camera?.privacy == true {
                            Color.black
                            Label("Privacy mode", systemImage: "eye.slash.fill").font(.title3).foregroundStyle(.white)
                        } else if stream.status != "Live" {
                            Text(stream.status).foregroundStyle(.white).padding(8).background(.black.opacity(0.6), in: Capsule())
                        }
                    }
                } controls: {}

                if camera?.privacy == true {
                    Label("Privacy mode is on\(status?.atHome == true ? " because you're home" : ""): no picture, sound, recording or alerts.", systemImage: "eye.slash.fill")
                        .foregroundStyle(.orange).font(.callout).padding(.horizontal)
                } else if status?.cameraOnline == false {
                    Label("The camera is offline. The server is not receiving video.", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red).font(.callout).padding(.horizontal)
                }

                if let sleep = status?.sleep {
                    Label { Text(sleep.state == "asleep" ? "Asleep for " : sleep.state == "awake" ? "Awake for " : "Not in the crib for ") + Text(Date(timeIntervalSince1970: sleep.since), style: .relative) } icon: { Image(systemName: sleep.state == "asleep" ? "moon.zzz.fill" : "sun.max") }
                        .font(.callout)
                }

                if camera?.privacy != true, let settings, !settings.recordingOn || !settings.listeningOn {
                    Label(!settings.recordingOn && !settings.listeningOn ? "Not recording. Microphone off: no sound, no cry alerts." : settings.recordingOn ? "Microphone off: no sound, no cry alerts, silent recordings." : "Not recording.", systemImage: "exclamationmark.circle.fill")
                        .foregroundStyle(.orange).font(.callout).padding(.horizontal)
                }

                HStack(spacing: 10) {
                    if let camera, camera.connected {
                        toggle("Privacy", on: camera.privacy, "eye.slash.fill", "eye", tint: .orange) {
                            if camera.privacy, status?.atHome == true { confirmWake = true } else { cameraCommand("privacy/\(!camera.privacy)") }
                        }
                    }
                    if let settings {
                        toggle("Listening", on: settings.listeningOn, "ear.fill", "ear", tint: .green) { change { $0.listeningOn.toggle() } }
                        toggle("Recording", on: settings.recordingOn, "record.circle.fill", "record.circle", tint: .red) { change { $0.recordingOn.toggle() } }
                    }
                    toggle("Sound", on: soundOn && settings?.listeningOn != false, "speaker.wave.2.fill", "speaker.slash.fill", tint: .accentColor) { soundOn.toggle() }
                        .disabled(settings?.listeningOn == false)  // the camera sends no sound
                }
                .padding(.horizontal)
                .confirmationDialog("You're home. Turn the camera back on?", isPresented: $confirmWake, titleVisibility: .visible) {
                    Button("Turn camera on") { cameraCommand("privacy/false") }
                } message: {
                    Text("It will watch, listen and record until you press Privacy again, or leave and come back.")
                }

                Toggle("Private when I'm home", systemImage: "house.fill", isOn: Binding(get: { autoPrivacy }, set: { setAutoPrivacy($0) }))
                    .padding(.horizontal)

                HStack(spacing: 28) {
                    Button { toggleTalk() } label: {
                        Label(talking ? "Stop talking" : "Talk", systemImage: talking ? "mic.fill" : "mic")
                    }
                    .buttonStyle(.borderedProminent).tint(talking ? .red : .accentColor)

                    if let on = camera?.nightVision {
                        Button { cameraCommand("night-vision/\(!on)") } label: {
                            Label("Night vision", systemImage: on ? "moon.fill" : "moon")
                        }
                        .buttonStyle(.bordered)
                    }
                }

                if camera?.connected == true, camera?.privacy == false {
                    VStack(spacing: 4) {
                        move("chevron.up", "Up", "Tilt up")
                        HStack(spacing: 56) {
                            move("chevron.left", "Left", "Pan left")
                            move("chevron.right", "Right", "Pan right")
                        }
                        move("chevron.down", "Down", "Tilt down")
                    }
                }

                if let problem {
                    Text(problem).font(.callout).foregroundStyle(.red).padding(.horizontal)
                }
                Spacer()
            }
            .navigationTitle("Lullaby")
            .toolbar {
                if let camera, camera.connected, !camera.privacy {
                    Menu("Positions") {
                        ForEach(camera.presets, id: \.self) { name in
                            Button(name) { cameraCommand("ptz/preset/\(name)") }
                        }
                        Divider()
                        Button("Save this position…", systemImage: "plus") { newPosition = ""; naming = true }
                        if !camera.presets.isEmpty {
                            Menu("Delete a position", systemImage: "trash") {
                                ForEach(camera.presets, id: \.self) { name in
                                    Button(name, role: .destructive) { cameraCommand("ptz/preset/\(name)", method: "DELETE") }
                                }
                            }
                        }
                    }
                }
            }
            .alert("Save this position", isPresented: $naming) {
                TextField("Name, such as Crib", text: $newPosition)
                Button("Save") { cameraCommand("ptz/preset", method: "PUT", body: try? JSONEncoder().encode(["name": newPosition])) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Saves where the camera looks now. A name you already use is moved to here.")
            }
        }
        .onChange(of: request, initial: true) { stream.connect(request) }
        .task(id: server) {
            while !Task.isCancelled {
                status = try? await API.get("status")
                camera = try? await API.get("camera")
                settings = try? await API.get("settings")
                try? await Task.sleep(for: .seconds(10))
            }
        }
    }

    private func toggle(_ label: String, on: Bool, _ onIcon: String, _ offIcon: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: on ? onIcon : offIcon).font(.title3).frame(height: 24)
                Text(label).font(.caption2)
                Text(on ? "On" : "Off").font(.caption2.bold())
            }
            .frame(maxWidth: .infinity).padding(.vertical, 8)
            .foregroundStyle(on ? tint : .secondary)
            .background(on ? AnyShapeStyle(tint.opacity(0.15)) : AnyShapeStyle(.quaternary), in: RoundedRectangle(cornerRadius: 12))
        }
        .accessibilityLabel(label).accessibilityValue(on ? "On" : "Off")
    }

    /// Changes the Mac's settings, starting from what they are now.
    private func change(_ edit: @escaping (inout AlertSettings) -> Void) {
        Task {
            do {
                var latest: AlertSettings = try await API.get("settings")
                edit(&latest)
                try await latest.save()
                settings = latest
                problem = nil
            } catch { problem = error.localizedDescription }
        }
    }

    /// The camera moves for as long as the button is held.
    private func move(_ icon: String, _ command: String, _ label: String) -> some View {
        Image(systemName: icon)
            .font(.title2).frame(width: 56, height: 44)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
            .onLongPressGesture(minimumDuration: .infinity, perform: {}) { pressing in
                cameraCommand("ptz/\(pressing ? command : "Stop")")
            }
            .accessibilityLabel(label)
            .accessibilityAddTraits(.isButton)
    }

    /// Switching it on while at home makes the camera private within about 20 seconds.
    private func setAutoPrivacy(_ on: Bool) {
        autoPrivacy = on
        Task {
            do { try await registerPhone(); problem = nil } catch {
                autoPrivacy = !on  // the Mac did not get it, so don't show it as set
                problem = error.localizedDescription
            }
        }
    }

    private func cameraCommand(_ path: String, method: String = "POST", body: Data? = nil) {
        Task {
            do {
                try await API.send(method, path, body: body)
                problem = nil
                camera = try? await API.get("camera")
            } catch {
                problem = error.localizedDescription
            }
        }
    }

    private func toggleTalk() {
        if talking {
            talking = false
            return
        }
        AVAudioApplication.requestRecordPermission { granted in
            DispatchQueue.main.async {
                talking = granted
                problem = granted ? nil : "Microphone access is off. Turn it on in Settings > Lullaby to talk."
            }
        }
    }
}
