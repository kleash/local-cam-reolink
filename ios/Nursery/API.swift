import SwiftUI

/// Talks to nursery.py on the Mac over Tailscale.
enum API {
    /// Set as SERVER_HOST in ios/Local.xcconfig; Settings can override it.
    static let defaultServer = "https://" + (Bundle.main.infoDictionary?["ServerHost"] as? String ?? "")

    static var base: URL {
        let saved = UserDefaults.standard.string(forKey: "server") ?? ""
        return URL(string: saved.isEmpty ? defaultServer : saved) ?? URL(string: defaultServer)!
    }

    static func url(_ path: String) -> URL { base.appending(path: path) }

    static func get<T: Decodable>(_ path: String) async throws -> T {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(T.self, from: try await send("GET", path))
    }

    @discardableResult
    static func send(_ method: String, _ path: String, body: Data? = nil, timeout: TimeInterval = 15) async throws -> Data {
        var request = URLRequest(url: url(path), timeoutInterval: timeout)
        request.httpMethod = method
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let detail = (try? JSONDecoder().decode([String: String].self, from: data))?["detail"]
            throw APIError(message: detail ?? "The nursery server answered with an error.")
        }
        return data
    }
}

/// Tells the server where to send alerts, and whether this phone being home should switch on privacy mode.
func registerPhone() async throws {
    guard let token = UserDefaults.standard.string(forKey: "pushToken") else { throw APIError(message: "Allow notifications for Lullaby first.") }
    // shortcut: sandbox follows the build type (Xcode debug = sandbox, TestFlight = production); read the provisioning profile if that ever mismatches
    #if DEBUG
    let sandbox = true
    #else
    let sandbox = false
    #endif
    let phone: [String: Any] = ["token": token, "sandbox": sandbox, "auto_privacy": UserDefaults.standard.bool(forKey: "autoPrivacy")]
    try await API.send("POST", "devices", body: JSONSerialization.data(withJSONObject: phone))
}

struct APIError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

struct ServerStatus: Decodable {
    let cameraOnline: Bool
    let cameraControl: Bool
    let pushConfigured: Bool
    let sleep: SleepNow?
    let atHome: Bool
    let outageAlert: Bool

    struct SleepNow: Decodable { let state: String; let since: Double }
}

struct NurseryEvent: Decodable, Identifiable, Hashable {
    let id: Int
    let ts: Double
    let kind: String
    let title: String
    let detail: String
    var date: Date { Date(timeIntervalSince1970: ts) }

    static func color(_ kind: String) -> Color {
        switch kind {
        case "cry": .red
        case "sound": .orange
        case "person": .blue
        case "motion": .green
        case "asleep", "awake": .indigo
        default: .gray
        }
    }
}

struct CameraInfo: Decodable {
    let connected: Bool
    let presets: [String]
    let nightVision: Bool?
    let privacy: Bool
}

struct AlertSettings: Codable, Equatable {
    var cryAlert: Bool
    var cryThreshold: Double
    var crySeconds: Double
    var soundAlert: Bool
    var soundDb: Double
    var motionAlert: Bool
    var personAlert: Bool
    var offlineAlert: Bool
    var wakeAlert: Bool
    var listeningOn: Bool
    var recordingOn: Bool
    var quietOn: Bool
    var quietFrom: Double  // minutes after midnight
    var quietTo: Double
    var facesOn: Bool
    var sleepOn: Bool
    var summaryAt: Double
    var cribX: Double
    var cribY: Double
    var cribW: Double
    var cribH: Double

    func save() async throws {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        try await API.send("PUT", "settings", body: try encoder.encode(self))
    }
}
