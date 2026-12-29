import SwiftUI

struct SettingsView: View {
    @AppStorage("server") private var server = ""
    @AppStorage("lowData") private var lowData = false
    @AppStorage("autoPrivacy") private var autoPrivacy = false
    @State private var settings: AlertSettings?
    @State private var status: ServerStatus?
    @State private var message: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("Privacy mode when I'm home", isOn: $autoPrivacy)
                } footer: {
                    Text("While this phone is on the home Wi-Fi, the camera turns away and stops watching, listening, recording and alerting. It starts again up to 15 minutes after you leave. Turn this off once the camera watches over the baby: it would be blind whenever you are home, nights included.")
                }
                .onChange(of: autoPrivacy) {
                    Task { do { try await registerPhone(); message = nil } catch { message = error.localizedDescription } }
                }
                if let settings = Binding($settings) {
                    Section("Alert me about") {
                        Toggle("Crying (experimental)", isOn: settings.cryAlert)
                        Toggle("Loud sound", isOn: settings.soundAlert)
                        Toggle("Someone in the room", isOn: settings.personAlert)
                        Toggle("Any motion", isOn: settings.motionAlert)
                        Toggle("Falling asleep and waking up", isOn: settings.wakeAlert)
                        Toggle("Camera offline", isOn: settings.offlineAlert)
                    }
                    Section {
                        Toggle("Quiet hours", isOn: settings.quietOn)
                        if settings.quietOn.wrappedValue {
                            DatePicker("From", selection: clock(settings.quietFrom), displayedComponents: .hourAndMinute)
                            DatePicker("To", selection: clock(settings.quietTo), displayedComponents: .hourAndMinute)
                        }
                    } footer: {
                        Text("Mutes loud sound, motion and people. Crying and camera problems always come through.")
                    }
                    Section {
                        Toggle("Sleep tracking", isOn: settings.sleepOn)
                        if settings.sleepOn.wrappedValue {
                            NavigationLink("Crib area") { CribAreaView(settings: settings) }
                            DatePicker("Morning summary", selection: clock(settings.summaryAt), displayedComponents: .hourAndMinute)
                        }
                    } footer: {
                        Text("Uses about 6 GB of the Mac's memory while on. Turn it on once the camera looks at the crib.")
                    }
                    Section {
                        Toggle("Recognise faces", isOn: settings.facesOn)
                        NavigationLink("People") { PeopleView() }
                    } footer: {
                        Text("Faces are kept only on the Mac. Ask people before you name them. Alerts still arrive for everyone.")
                    }
                    Section {
                        // The server stores a confidence threshold; a lower threshold is a more sensitive detector.
                        LabeledContent("Sensitivity") {
                            Slider(value: Binding(get: { 1 - settings.cryThreshold.wrappedValue }, set: { settings.cryThreshold.wrappedValue = 1 - $0 }), in: 0.2...0.8)
                        }
                        Stepper("After about \(Int(settings.crySeconds.wrappedValue)) seconds", value: settings.crySeconds, in: 5...30, step: 5)
                    } header: {
                        Text("Crying")
                    } footer: {
                        Text("Higher sensitivity catches quiet fussing but can mistake other sounds for crying.")
                    }
                    Section("Loud sound") {
                        LabeledContent("Louder than") {
                            Slider(value: settings.soundDb, in: -40 ... -5)
                        }
                    }
                }

                Section("Video") {
                    Toggle("Low data mode", isOn: $lowData)
                }

                Section {
                    TextField(API.defaultServer, text: $server)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                    if let status {
                        LabeledContent("Camera", value: status.cameraOnline ? "Online" : "Offline")
                        LabeledContent("Pan, tilt and night vision", value: status.cameraControl ? "Connected" : "Not connected")
                        LabeledContent("Alert if the Mac goes down", value: status.outageAlert ? "Set up" : "Not set up")
                        LabeledContent("Push alerts", value: status.pushConfigured ? "Set up" : "Not set up on the server")
                    }
                    Button("Send a test alert") {
                        Task {
                            do {
                                try await API.send("POST", "test-alert")
                                message = "Sent. It should arrive within a few seconds."
                            } catch {
                                message = error.localizedDescription
                            }
                        }
                    }
                } header: {
                    Text("Server")
                } footer: {
                    Text(message ?? "Leave the address empty to use the one built into the app. Tailscale must be connected.")
                }
            }
            .navigationTitle("Settings")
            .task(id: server) {
                do {
                    status = try await API.get("status")
                    settings = try await API.get("settings")
                    message = nil
                } catch {
                    message = error.localizedDescription
                }
            }
            // Saves 0.4 s after the last change: a new change cancels the pending save.
            .task(id: settings) {
                guard let settings, (try? await Task.sleep(for: .milliseconds(400))) != nil else { return }
                do {
                    try await settings.save()
                } catch {
                    message = error.localizedDescription
                }
            }
        }
    }

    private func clock(_ minutes: Binding<Double>) -> Binding<Date> {
        let midnight = Calendar.current.startOfDay(for: .now)
        return Binding(
            get: { midnight.addingTimeInterval(minutes.wrappedValue * 60) },
            set: { let time = Calendar.current.dateComponents([.hour, .minute], from: $0); minutes.wrappedValue = Double(time.hour! * 60 + time.minute!) }
        )
    }
}
