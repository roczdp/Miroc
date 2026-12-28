import SwiftUI
import AVKit

struct ConversionVideoPlayer: NSViewRepresentable {
    let player: AVPlayer?
    func makeNSView(context: Context) -> AVPlayerView { let view = AVPlayerView(); view.controlsStyle = .inline; view.videoGravity = .resizeAspect; return view }
    func updateNSView(_ view: AVPlayerView, context: Context) { if view.player !== player { view.player = player } }
}

struct ConversionComparisonView: View {
    let preview: ConversionImagePreview
    let raw: Bool
    @State private var split = 0.5
    @State private var zoom = 1.0
    @State private var pan = CGSize.zero
    @State private var lastPan = CGSize.zero
    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { geometry in
                let size = geometry.size
                ZStack(alignment: .leading) {
                    Color.black.opacity(0.9)
                    picture(preview.after, size: size)
                    picture(preview.before, size: size).mask(alignment: .leading) { Rectangle().frame(width: size.width * split) }
                    HStack {
                        Text(raw ? "BEFORE · RAW development" : "BEFORE · Original")
                        Spacer()
                        Text("AFTER · Export preview")
                    }
                    .font(.caption.weight(.medium)).padding(9).background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8)).padding(12).frame(maxHeight: .infinity, alignment: .top)
                    Rectangle().fill(.white.opacity(0.85)).frame(width: 1).offset(x: size.width * split)
                    Image(systemName: "arrow.left.and.right").font(.caption.weight(.semibold))
                        .frame(width: 30, height: 30).background(.regularMaterial, in: Circle()).overlay(Circle().stroke(.white.opacity(0.8)))
                        .offset(x: size.width * split - 15)
                        .gesture(DragGesture(coordinateSpace: .named("comparison")).onChanged { split = min(0.98, max(0.02, $0.location.x / max(1, size.width))) })
                        .accessibilityLabel("Before and after divider")
                }
                .clipped().coordinateSpace(name: "comparison")
                .gesture(DragGesture().onChanged { pan = CGSize(width: lastPan.width + $0.translation.width, height: lastPan.height + $0.translation.height) }.onEnded { _ in lastPan = pan })
            }
            HStack {
                Image(systemName: "slider.horizontal.below.rectangle").foregroundStyle(.secondary)
                Text("Drag the divider to compare").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button { zoom = max(1, zoom - 0.25); if zoom == 1 { pan = .zero; lastPan = .zero } } label: { Image(systemName: "minus.magnifyingglass") }.disabled(zoom <= 1)
                Text(zoom, format: .percent.precision(.fractionLength(0))).font(.caption.monospacedDigit()).frame(width: 42)
                Button { zoom = min(4, zoom + 0.25) } label: { Image(systemName: "plus.magnifyingglass") }.disabled(zoom >= 4)
                Button("Fit") { zoom = 1; pan = .zero; lastPan = .zero }
            }.buttonStyle(.borderless).padding(12).background(.bar)
        }.clipShape(RoundedRectangle(cornerRadius: 12))
    }
    private func picture(_ image: CGImage, size: CGSize) -> some View {
        Image(decorative: image, scale: 1).resizable().scaledToFit().frame(width: size.width, height: size.height).scaleEffect(zoom).offset(pan)
    }
}

struct ConversionWaveformView: View {
    let peaks: [Float]
    let player: AVPlayer?
    let duration: Double
    @State private var zoom = 1.0
    @State private var position = 0.0
    @State private var volume = 0.8
    private func time(_ value: Double) -> String { let value = max(0, Int(value.isFinite ? value : 0)); return String(format: "%02d:%02d", value / 60, value % 60) }
    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.08)) { _ in
            waveformContent(now: max(0, player?.currentTime().seconds ?? 0))
        }
        .background(.quaternary.opacity(0.2), in: RoundedRectangle(cornerRadius: 12))
    }
    private func waveformContent(now: Double) -> some View {
        let length = max(0.001, duration / zoom)
        let start = min(max(0, duration - length), position * duration)
        return VStack(spacing: 16) {
            waveformCanvas(now: now, start: start, length: length)
            timeline(now: now)
            controls(now: now)
            if zoom > 1 {
                HStack {
                    Text("Waveform position").font(.caption).foregroundStyle(.secondary)
                    Slider(value: $position, in: 0...max(0.001, 1 - 1 / zoom))
                    Text("\(Int(zoom))×").font(.caption.monospacedDigit())
                }
            }
        }.padding(18).onAppear { player?.volume = Float(volume) }
    }
    private func waveformCanvas(now: Double, start: Double, length: Double) -> some View {
        GeometryReader { geometry in
            Canvas { context, size in
                var path = Path(); let columns = max(1, Int(size.width))
                for column in 0..<columns {
                    let fromTime = start + Double(column) / Double(columns) * length
                    let toTime = start + Double(column + 1) / Double(columns) * length
                    let from = min(peaks.count, max(0, Int(fromTime / max(0.001, duration) * Double(peaks.count))))
                    let to = min(peaks.count, max(from + 1, Int(toTime / max(0.001, duration) * Double(peaks.count))))
                    let peak: Float = from < to ? (peaks[from..<to].max() ?? 0) : 0
                    let amplitude = max(1, Double(peak) * size.height * 0.46)
                    path.move(to: CGPoint(x: Double(column), y: size.height / 2 - amplitude))
                    path.addLine(to: CGPoint(x: Double(column), y: size.height / 2 + amplitude))
                }
                context.stroke(path, with: .color(.accentColor.opacity(0.72)), lineWidth: 1)
                if now >= start && now <= start + length {
                    let x = (now - start) / length * size.width
                    var playhead = Path(); playhead.move(to: CGPoint(x: x, y: 0)); playhead.addLine(to: CGPoint(x: x, y: size.height))
                    context.stroke(playhead, with: .color(.primary.opacity(0.7)), lineWidth: 1.5)
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { value in seek(start + min(1, max(0, value.location.x / max(1, geometry.size.width))) * length) })
            .accessibilityLabel("Audio waveform. Use the timeline slider to seek.")
        }.frame(minHeight: 160)
    }
    private func timeline(now: Double) -> some View {
        HStack {
            Text(time(now)).frame(width: 44)
            Slider(value: Binding(get: { min(duration, now.isFinite ? now : 0) }, set: seek), in: 0...max(0.001, duration)).accessibilityLabel("Playback position")
            Text(time(duration)).frame(width: 44)
        }.font(.caption.monospacedDigit()).foregroundStyle(.secondary)
    }
    private func controls(now: Double) -> some View {
        HStack(spacing: 16) {
            Button { seek(max(0, now - 10)) } label: { Image(systemName: "gobackward.10") }
            Button {
                guard let player else { return }
                if player.rate > 0 { player.pause() } else { if now >= duration - 0.05 { seek(0) }; player.play() }
            } label: { Image(systemName: (player?.rate ?? 0) > 0 ? "pause.fill" : "play.fill").frame(width: 20) }.keyboardShortcut(.space, modifiers: [])
            Button { seek(min(duration, now + 10)) } label: { Image(systemName: "goforward.10") }
            Spacer()
            Image(systemName: "speaker.wave.2").foregroundStyle(.secondary)
            Slider(value: $volume, in: 0...1).frame(width: 70).onChange(of: volume) { _, value in player?.volume = Float(value) }.accessibilityLabel("Volume")
            Button { zoom = max(1, zoom / 2) } label: { Image(systemName: "minus.magnifyingglass") }.disabled(zoom <= 1)
            Button { zoom = min(32, zoom * 2); position = min(max(0, 1 - 1 / zoom), now / max(0.001, duration)) } label: { Image(systemName: "plus.magnifyingglass") }.disabled(zoom >= 32)
        }.buttonStyle(.borderless).font(.title3)
    }
    private func seek(_ time: Double) { player?.seek(to: CMTime(seconds: time, preferredTimescale: 60000), toleranceBefore: .zero, toleranceAfter: .zero) }
}
