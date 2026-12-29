import SwiftUI

/// Draw a box around the crib; sleep tracking looks only inside it.
struct CribAreaView: View {
    @Binding var settings: AlertSettings

    var body: some View {
        VStack(spacing: 16) {
            AsyncImage(url: API.url("snapshot.jpg")) { image in
                image.resizable().overlay {
                    GeometryReader { area in
                        let size = area.size
                        Rectangle().stroke(.yellow, lineWidth: 3)
                            .frame(width: settings.cribW * size.width, height: settings.cribH * size.height)
                            .offset(x: settings.cribX * size.width, y: settings.cribY * size.height)
                        Color.clear.contentShape(Rectangle()).gesture(DragGesture(minimumDistance: 10).onChanged { drag in
                            func share(_ v: Double, _ whole: Double) -> Double { min(1, max(0, v / whole)) }
                            let (x1, x2) = (share(drag.startLocation.x, size.width), share(drag.location.x, size.width))
                            let (y1, y2) = (share(drag.startLocation.y, size.height), share(drag.location.y, size.height))
                            guard abs(x1 - x2) > 0.05, abs(y1 - y2) > 0.05 else { return }
                            (settings.cribX, settings.cribW) = (min(x1, x2), abs(x1 - x2))
                            (settings.cribY, settings.cribH) = (min(y1, y2), abs(y1 - y2))
                        })
                    }
                }
            } placeholder: { ProgressView() }
            .aspectRatio(16 / 9, contentMode: .fit)
            Text("Drag across the picture to draw a box around the crib. Do this again whenever the camera moves.").foregroundStyle(.secondary).padding(.horizontal)
            Button("Use the whole picture") { (settings.cribX, settings.cribY, settings.cribW, settings.cribH) = (0, 0, 1, 1) }
            Spacer()
        }
        .navigationTitle("Crib area")
    }
}
