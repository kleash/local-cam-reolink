import Charts
import SwiftUI

struct SleepView: View {
    @State private var day = Calendar.current.date(byAdding: .hour, value: -20, to: .now)!  // last night, until 8 in the evening
    @State private var night: Night?
    @State private var trend: [Night] = []
    @State private var problem: String?

    var body: some View {
        NavigationStack {
            List {
                DatePicker("Night starting", selection: $day, in: ...Date.now, displayedComponents: .date)
                if let problem {
                    Text(problem).foregroundStyle(.red)
                } else if let night, let blocks = night.blocks, !blocks.isEmpty {
                    Section {
                        if let score = night.score { LabeledContent("Score") { Text("\(score) of 100").font(.title2.bold()) } }
                        LabeledContent("Asleep", value: Night.hours(night.asleep))
                        LabeledContent("Longest stretch", value: Night.hours(night.longest))
                        LabeledContent("Wake-ups", value: "\(night.wakes)")
                        LabeledContent("Time to fall asleep", value: "\(night.toFallAsleep) min")
                        LabeledContent("Visits", value: "\(night.visits)")
                    }
                    Section("Through the night") {
                        Chart(blocks, id: \.start) { block in
                            RectangleMark(xStart: .value("From", Date(timeIntervalSince1970: block.start)), xEnd: .value("To", Date(timeIntervalSince1970: block.end)), y: .value("State", block.label))
                                .foregroundStyle(by: .value("State", block.label))
                        }
                        .chartForegroundStyleScale(["Asleep": Color.indigo, "Awake": .orange, "Not in crib": .gray])
                        .chartLegend(.hidden)
                        .frame(height: 130)
                    }
                    if let breaths = night.breaths {
                        Section {
                            LabeledContent("Breathing rhythm", value: "about \(breaths) a minute")
                        } footer: {
                            Text("Experimental and often missing or wrong. It is not a medical or safety device and never sends an alert.")
                        }
                    }
                } else {
                    ContentUnavailableView("No sleep recorded", systemImage: "moon.zzz", description: Text("Turn on sleep tracking in Settings once the camera looks at the crib."))
                }
                if trend.count > 1 {
                    Section("Last 30 nights") {
                        Chart(trend, id: \.day) { night in
                            BarMark(x: .value("Night", night.date, unit: .day), y: .value("Hours asleep", Double(night.asleep) / 60)).foregroundStyle(.indigo)
                        }
                        .chartYAxisLabel("Hours asleep")
                        .frame(height: 160)
                    }
                }
            }
            .navigationTitle("Sleep")
            .task(id: day.dayName) { await load() }
            .refreshable { await load() }
        }
    }

    private func load() async {
        do {
            night = try await API.get("sleep/\(day.dayName)")
            trend = try await API.get("sleep")
            problem = nil
        } catch where !Task.isCancelled {
            problem = error.localizedDescription
        } catch {}
    }
}

struct Night: Decodable {
    struct Block: Decodable {
        let state: String
        let start: Double
        let end: Double
        var label: String { ["asleep": "Asleep", "awake": "Awake"][state] ?? "Not in crib" }
    }
    let day: String
    let blocks: [Block]?
    let visits: Int
    let asleep: Int
    let longest: Int
    let wakes: Int
    let toFallAsleep: Int
    let score: Int?
    let breaths: Int?

    var date: Date {
        let n = Int(day) ?? 0
        return Calendar.current.date(from: DateComponents(year: n / 10000, month: n / 100 % 100, day: n % 100)) ?? .now
    }
    static func hours(_ minutes: Int) -> String { "\(minutes / 60) h \(minutes % 60) min" }
}
