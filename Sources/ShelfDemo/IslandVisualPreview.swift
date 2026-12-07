import SwiftUI

// Local sample data only: never starts media, capture, or the real notch.
struct IslandVisualPreview: View {
    let attached: Bool
    let expanded: Bool
    var artwork = true
    var indicator = true
    var favorite = false
    var output = false
    var volume = false
    var outline = false
    var opacity = 0.35
    var curvature = 0.0
    var widthOffset = 0.0
    var heightOffset = 0.0
    var topGap = 8.0
    var shadow = false
    private var radius: CGFloat { CGFloat(max(4, min(28, (expanded ? 17 : 9) + curvature))) }
    var body: some View {
        GeometryReader { geo in
            let width = max(1, min(geo.size.width - 12, max(58, (expanded ? 222 : (attached ? 154 : 105)) + CGFloat(widthOffset) * 0.65)))
            let h: CGFloat = expanded ? (volume ? 99 : 87) + CGFloat(heightOffset) * 0.5 : 25
            let shape = IslandShape(attached: attached, radius: radius)
            VStack(spacing: 0) {
                if !attached { Color.clear.frame(height: CGFloat(topGap) * 0.55) }
                Group {
                    if expanded { player } else { HStack(spacing: 4) { if artwork { album(17) }; Spacer(minLength: 0); if indicator { bars } } }
                }
                .padding(.horizontal, expanded ? 12 : 9)
                .frame(width: width, height: h)
                .background(Color.black, in: shape)
                .overlay { if outline { shape.stroke(Color.white.opacity(opacity), lineWidth: 1) } }
                .clipShape(shape)
                .shadow(color: !attached && shadow ? .black.opacity(0.45) : .clear, radius: 4, y: 3)
                Spacer(minLength: 0)
            }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .frame(height: expanded ? 126 : 61)
        .background { LinearGradient(colors: [Color(red: 0.13, green: 0.24, blue: 0.36), Color(red: 0.40, green: 0.49, blue: 0.57)], startPoint: .top, endPoint: .bottom) }
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .foregroundStyle(.white)
        .accessibilityHidden(true)
    }
    private func album(_ size: CGFloat) -> some View {
        ZStack {
            LinearGradient(colors: [.indigo, .purple, .orange.opacity(0.8)], startPoint: .topLeading, endPoint: .bottomTrailing)
            Image(systemName: "moon.stars.fill").font(.system(size: size * 0.4)).foregroundStyle(.white.opacity(0.9))
        }.frame(width: size, height: size).clipShape(RoundedRectangle(cornerRadius: 4))
    }
    private var bars: some View {
        HStack(spacing: 2) { ForEach(0..<5) { i in Capsule().fill(Color(red: 0.74, green: 0.73, blue: 0.46)).frame(width: 2, height: CGFloat([6, 11, 15, 10, 6][i])) } }
    }
    private var player: some View {
        VStack(spacing: 5) {
            HStack(spacing: 6) {
                album(26)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Midnight Echo").font(.system(size: 10, weight: .semibold)).lineLimit(1)
                    Text("Sample artist").font(.system(size: 8)).foregroundStyle(.white.opacity(0.6)).lineLimit(1)
                }
                Spacer(minLength: 0)
                if indicator { bars }
            }
            HStack(spacing: 4) {
                Text("1:01")
                GeometryReader { g in ZStack(alignment: .leading) { Capsule().fill(.white.opacity(0.2)); Capsule().fill(.white.opacity(0.65)).frame(width: g.size.width * 0.32) } }.frame(height: 3)
                Text("3:20")
            }.font(.system(size: 7)).foregroundStyle(.white.opacity(0.65))
            HStack(spacing: 0) {
                if favorite { Image(systemName: "star").foregroundStyle(.white.opacity(0.65)); Spacer(minLength: 3) }
                Image(systemName: "backward.fill"); Spacer(minLength: 5)
                Image(systemName: "pause.fill").font(.system(size: 16)); Spacer(minLength: 5)
                Image(systemName: "forward.fill")
                if output { Spacer(minLength: 3); Image(systemName: "headphones").foregroundStyle(.white.opacity(0.65)) }
            }.font(.system(size: 12)).padding(.horizontal, 4)
            if volume { HStack(spacing: 4) { Image(systemName: "speaker.fill"); Capsule().fill(.white.opacity(0.45)).frame(height: 3) }.font(.system(size: 7)) }
        }
    }
}
