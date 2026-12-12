import SwiftUI

struct WeatherSceneTimeline<Content: View>: View {
    let framesPerSecond: Int
    let isAnimating: Bool
    @ViewBuilder let content: (TimeInterval) -> Content
    @State private var epoch = Date()

    var body: some View {
        if isAnimating {
            TimelineView(.animation(minimumInterval: 1 / Double(max(1, framesPerSecond)))) { frame in
                content(max(0, frame.date.timeIntervalSince(epoch)))
            }
        } else {
            content(0)
        }
    }
}
