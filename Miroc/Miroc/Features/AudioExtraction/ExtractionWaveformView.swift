import SwiftUI

struct ExtractionWaveformView: View {
    @ObservedObject var model: AudioExtractionModel
    @State private var dragging = false
    @State private var dragStart = 0.0

    var body: some View {
        GeometryReader { geometry in
            let visibleWidth = max(1, geometry.size.width)
            let width = max(1, visibleWidth * model.project.zoom)
            let height = max(1, geometry.size.height)
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    ZStack(alignment: .topLeading) {
                        waveform(width: width, height: height)
                            .contentShape(Rectangle())
                            .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                                guard !model.busy, !model.exporting else { return }
                                model.seek(value.location.x / width * duration)
                            })
                        Rectangle().fill(Color.yellow.opacity(0.045))
                            .frame(width: max(1, (model.settings.end - model.settings.start) / duration * width), height: height - 30)
                            .offset(x: model.settings.start / duration * width, y: 30).allowsHitTesting(false)
                        handle(start: true, width: width, height: height)
                        handle(start: false, width: width, height: height)
                        Rectangle().fill(Color.accentColor)
                            .frame(width: 1.5, height: height - 20).offset(x: min(width - 1.5, model.playhead / duration * width), y: 20)
                            .allowsHitTesting(false)
                        Image(systemName: "arrowtriangle.down.fill").font(.system(size: 12))
                            .foregroundStyle(Color.accentColor).offset(x: min(width - 12, max(0, model.playhead / duration * width - 6)), y: 17)
                            .allowsHitTesting(false)
                        // The playhead anchor keeps zoom centered on the current listening position.
                        Color.clear.frame(width: 1, height: 1).offset(x: model.playhead / duration * width).id("playhead")
                            .allowsHitTesting(false)
                    }
                    .frame(width: width, height: height)
                }
                .scrollIndicators(model.project.zoom > 1 ? .visible : .hidden)
                .onChange(of: model.project.zoom) { _, _ in proxy.scrollTo("playhead", anchor: .center) }
            }
        }
        .clipped()
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Audio waveform trimmer"))
    }

    private var duration: Double { max(0.001, model.source?.duration ?? 1) }

    private func waveform(width: Double, height: Double) -> some View {
        Canvas { context, size in
            let rulerHeight = 30.0
            let usable = max(1, height - rulerHeight)
            let channels = max(1, model.waveform.count)
            let laneHeight = usable / Double(channels)
            let secondsPerTick = duration / max(1, width / 105)
            let choices = [0.01, 0.02, 0.05, 0.1, 0.2, 0.5, 1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 1800, 3600.0]
            let interval = choices.first { $0 >= secondsPerTick } ?? 7200
            var grid = Path()
            for tick in 0...Int(duration / interval) {
                let time = Double(tick) * interval
                let x = time / duration * width
                grid.move(to: CGPoint(x: x, y: 0)); grid.addLine(to: CGPoint(x: x, y: height))
                let text = Text(verbatim: ExtractionFiles.timecode(time))
                    .font(.system(size: 9, design: .monospaced)).foregroundColor(.secondary)
                context.draw(text, at: CGPoint(x: x + 6, y: 11), anchor: .leading)
                for minor in 1...3 {
                    let mx = x + Double(minor) * interval / 4 / duration * width
                    if mx < width { grid.move(to: CGPoint(x: mx, y: 25)); grid.addLine(to: CGPoint(x: mx, y: 30)) }
                }
            }
            grid.move(to: CGPoint(x: 0, y: rulerHeight)); grid.addLine(to: CGPoint(x: width, y: rulerHeight))
            for lane in 0...channels {
                let y = rulerHeight + Double(lane) * laneHeight
                grid.move(to: CGPoint(x: 0, y: y)); grid.addLine(to: CGPoint(x: width, y: y))
            }
            context.stroke(grid, with: .color(.primary.opacity(0.08)), lineWidth: 0.7)
            for (channel, peaks) in model.waveform.enumerated() where !peaks.isEmpty {
                let center = rulerHeight + (Double(channel) + 0.5) * laneHeight
                var path = Path()
                let columns = min(peaks.count, max(1, Int(width)))
                for column in 0..<columns {
                    let lower = column * peaks.count / columns
                    let upper = max(lower + 1, (column + 1) * peaks.count / columns)
                    let peak = Double(peaks[lower..<min(peaks.count, upper)].max() ?? 0)
                    let amplitude = max(0.55, min(1, peak * 1.25) * laneHeight * 0.44)
                    let x = Double(column) / Double(max(1, columns - 1)) * width
                    path.move(to: CGPoint(x: x, y: center - amplitude)); path.addLine(to: CGPoint(x: x, y: center + amplitude))
                }
                context.stroke(path, with: .color(Color.accentColor.opacity(0.82)), lineWidth: max(0.8, width / Double(columns) * 0.85))
            }
            let left = model.settings.start / duration * width
            let right = model.settings.end / duration * width
            context.fill(Path(CGRect(x: 0, y: rulerHeight, width: left, height: usable)), with: .color(Color(nsColor: .windowBackgroundColor).opacity(0.7)))
            context.fill(Path(CGRect(x: right, y: rulerHeight, width: max(0, width - right), height: usable)), with: .color(Color(nsColor: .windowBackgroundColor).opacity(0.7)))
        }
    }

    private func handle(start: Bool, width: Double, height: Double) -> some View {
        let time = start ? model.settings.start : model.settings.end
        let x = time / duration * width
        return ZStack {
            Rectangle().fill(Color.yellow).frame(width: 2, height: height - 30)
            RoundedRectangle(cornerRadius: 4).fill(Color.yellow).frame(width: 12, height: 38)
                .overlay {
                    HStack(spacing: 2) {
                        Rectangle().fill(Color.black.opacity(0.5)).frame(width: 1, height: 14)
                        Rectangle().fill(Color.black.opacity(0.5)).frame(width: 1, height: 14)
                    }
                }
        }
        .frame(width: 24, height: height - 30)
        .contentShape(Rectangle())
        .position(x: min(width - 6, max(6, x)), y: (height + 30) / 2)
        .gesture(DragGesture(minimumDistance: 0).onChanged { value in
            guard !model.busy, !model.exporting else { return }
            if !dragging { dragging = true; dragStart = time; model.beginTrim() }
            model.trim(start: start, to: dragStart + value.translation.width / width * duration)
        }.onEnded { _ in dragging = false; model.endTrim() })
        .accessibilityLabel(Text(start ? "In point" : "Out point"))
        .accessibilityValue(Text(verbatim: ExtractionFiles.timecode(time)))
        .accessibilityAdjustableAction { direction in
            model.beginTrim()
            model.trim(start: start, to: time + (direction == .increment ? 0.001 : -0.001))
            model.endTrim()
        }
    }
}
