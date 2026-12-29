import SwiftUI

/// Faces the camera has seen. Naming one lets alerts say who it looks like.
struct PeopleView: View {
    struct Face: Decodable, Identifiable { let id: Int; let ts: Double; let name: String? }
    @State private var faces: [Face] = []
    @State private var naming: Face?
    @State private var name = ""
    @State private var problem: String?

    var body: some View {
        List {
            if let problem { Text(problem).foregroundStyle(.red) }
            ForEach(faces) { face in
                Button {
                    name = face.name ?? ""
                    naming = face
                } label: {
                    HStack(spacing: 12) {
                        AsyncImage(url: API.url("faces/\(face.id).jpg")) { $0.resizable().aspectRatio(contentMode: .fill) } placeholder: { Color.gray.opacity(0.2) }
                            .frame(width: 56, height: 56).clipShape(Circle())
                        VStack(alignment: .leading) {
                            Text(face.name ?? "Who is this?").foregroundStyle(face.name == nil ? .secondary : .primary)
                            Text(Date(timeIntervalSince1970: face.ts), format: .dateTime.day().month().hour().minute()).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .onDelete { rows in
                let gone = rows.map { faces[$0].id }
                Task { for id in gone { await change { try await API.send("DELETE", "faces/\(id)") } } }
            }
        }
        .overlay { if faces.isEmpty, problem == nil { ContentUnavailableView("No faces yet", systemImage: "person.crop.circle.dashed", description: Text("When someone looks towards the camera, their face appears here to be named.")) } }
        .navigationTitle("People")
        .task { await load() }
        .refreshable { await load() }
        .alert("Who is this?", isPresented: Binding(get: { naming != nil }, set: { if !$0 { naming = nil } }), presenting: naming) { face in
            TextField("Name", text: $name)
            Button("Save") {
                let body = try? JSONEncoder().encode(["name": name])
                Task { await change { try await API.send("PUT", "faces/\(face.id)", body: body) } }
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func change(_ action: () async throws -> Data) async {
        do { _ = try await action(); await load() } catch { problem = error.localizedDescription }
    }

    private func load() async {
        do { faces = try await API.get("faces"); problem = nil } catch { problem = error.localizedDescription }
    }
}
