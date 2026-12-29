import SwiftUI

struct EditTimelineView: View {
    @ObservedObject var model: VideoEditModel
    @State private var trimOrigin: Double?
    @Namespace private var timelineSpace
    private let labelsWidth = 120.0
    private var duration: Double { max(0.01, model.source?.duration ?? 1) }

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                Color.clear.frame(height: 32)
                trackLabel("Video (Trimmed)", symbol: "film").frame(height: 58)
                trackLabel("Audio Track", symbol: "waveform").frame(height: 49)
                HStack { Image(systemName: "captions.bubble"); Text("Subtitles"); Spacer() }
                    .font(.system(size: 10)).foregroundStyle(.secondary).padding(.horizontal, 12).frame(height: 31)
            }.frame(width: labelsWidth).background(Color(nsColor: .controlBackgroundColor))
            Divider()
            GeometryReader { geometry in
                ScrollView(.horizontal) {
                    let width = max(1, geometry.size.width - 24) * model.project.timelineZoom
                    ZStack(alignment: .topLeading) {
                        VStack(spacing: 0) {
                            ruler(width: width).frame(height: 32)
                            videoTrack(width: width).frame(height: 58)
                            audioTrack(width: width).frame(height: 49)
                            subtitleTrack(width: width).frame(height: 31)
                        }
                        Rectangle().fill(Color.accentColor).frame(width: 1.5, height: 151)
                            .offset(x: model.playhead / duration * width, y: 20).allowsHitTesting(false)
                        RoundedRectangle(cornerRadius: 2).fill(Color.accentColor).frame(width: 9, height: 10)
                            .offset(x: model.playhead / duration * width - 3.75, y: 20).allowsHitTesting(false)
                    }.frame(width: width, height: 174)
                        .coordinateSpace(name: timelineSpace)
                        .padding(.horizontal, 12)
                }.scrollIndicators(.hidden)
            }
        }.background(Color(nsColor: .textBackgroundColor))
            .overlay(alignment: .top) { Divider() }
            .disabled(model.source == nil || model.exporting)
            .onDisappear { finishTrimming() }
    }
    private func trackLabel(_ text: LocalizedStringKey, symbol: String) -> some View {
        HStack(spacing: 6) { Image(systemName: symbol).foregroundStyle(.secondary); Text(text); Spacer(minLength: 0) }
            .font(.system(size: 10)).padding(.horizontal, 12).overlay(alignment: .bottom) { Divider() }
    }
    private func ruler(width: Double) -> some View {
        let showFrames = duration < 10
        let labelWidth = showFrames ? 66.0 : 49.0
        return ZStack(alignment: .topLeading) {
            Canvas { context, size in
                var path = Path()
                for tick in 0...50 {
                    let x = size.width * Double(tick) / 50
                    path.move(to: CGPoint(x: x, y: tick % 5 == 0 ? 22 : 27)); path.addLine(to: CGPoint(x: x, y: 32))
                }
                context.stroke(path, with: .color(.secondary.opacity(0.4)), lineWidth: 0.5)
            }
            ForEach(0..<6) { index in
                let timecode = EditFiles.timecode(duration * Double(index) / 5, fps: model.source?.fps ?? 30)
                Text(verbatim: showFrames ? timecode : String(timecode.prefix(8)))
                    .font(.system(size: 9, design: .monospaced)).foregroundStyle(.secondary)
                    .offset(x: min(max(0, width * Double(index) / 5 - labelWidth / 2), max(0, width - labelWidth)), y: 5)
            }
        }.contentShape(Rectangle()).gesture(seekGesture(width: width))
            .accessibilityLabel(Text("Video playback timeline"))
            .accessibilityAdjustableAction { direction in model.frame(direction == .increment ? 1 : -1) }
    }
    private func videoTrack(width: Double) -> some View {
        let start = model.settings.start / duration * width, end = model.settings.end / duration * width
        return ZStack(alignment: .leading) {
            Color(nsColor: .controlBackgroundColor)
            if !model.thumbnails.isEmpty {
                HStack(spacing: 1) {
                    ForEach(Array(model.thumbnails.enumerated()), id: \.offset) { _, image in
                        Image(decorative: image, scale: 1).resizable().scaledToFill().frame(width: max(1, width / Double(model.thumbnails.count) - 1), height: 34).clipped()
                    }
                }.frame(width: width, height: 34).opacity(0.9)
            }
            Color.black.opacity(0.65).frame(width: max(0, start), height: 40)
            Color.black.opacity(0.65).frame(width: max(0, width - end), height: 40).offset(x: end)
            RoundedRectangle(cornerRadius: 5).strokeBorder(Color.yellow, lineWidth: 2)
                .frame(width: max(12, end - start), height: 41).offset(x: start).allowsHitTesting(false)
            // Seeking and trimming have separate hit areas so a handle drag never also seeks.
            Color.clear.contentShape(Rectangle()).gesture(seekGesture(width: width))
            trimHandle(start: true, width: width).offset(x: start - 1)
            trimHandle(start: false, width: width).offset(x: max(start + 2, end - 11))
        }.frame(width: width, height: 49).clipped()
            .overlay(alignment: .bottom) { Divider() }
    }
    private func trimHandle(start: Bool, width: Double) -> some View {
        RoundedRectangle(cornerRadius: 3).fill(Color.yellow)
            .overlay { HStack(spacing: 2) { Rectangle().frame(width: 1); Rectangle().frame(width: 1) }.foregroundStyle(.black.opacity(0.55)).frame(height: 16) }
            .frame(width: 12, height: 41)
            .contentShape(Rectangle())
            // The handle moves with the edit. Measure in the fixed timeline content space,
            // preserving the original grab offset instead of feeding that motion back in.
            .highPriorityGesture(DragGesture(minimumDistance: 0, coordinateSpace: .named(timelineSpace)).onChanged { value in
                if trimOrigin == nil {
                    guard model.beginTrimming() else { return }
                    trimOrigin = start ? model.settings.start : model.settings.end
                }
                updateTrim(start: start, translation: value.translation.width, width: width)
            }.onEnded { value in
                updateTrim(start: start, translation: value.translation.width, width: width)
                finishTrimming()
            })
            .accessibilityLabel(start ? Text("Trim start") : Text("Trim end"))
            .accessibilityValue(Text((start ? model.settings.start : model.settings.end), format: .number.precision(.fractionLength(3))))
            .accessibilityAdjustableAction { direction in
                let delta = (direction == .increment ? 1.0 : -1.0) / (model.source?.fps ?? 30)
                model.update { if start { $0.start += delta } else { $0.end += delta } }
            }
    }
    private func updateTrim(start: Bool, translation: Double, width: Double) {
        guard let origin = trimOrigin else { return }
        model.trim(start: start, to: origin + translation / width * duration)
    }
    private func finishTrimming() {
        guard trimOrigin != nil else { return }
        trimOrigin = nil
        model.endTrimming()
    }
    private func audioTrack(width: Double) -> some View {
        Canvas { context, size in
            let isAdded = model.project.audio != nil
            let start = model.settings.start / duration * width
            let end = model.settings.end / duration * width
            let audioDuration = model.project.audio?.duration ?? duration
            let span = isAdded ? min(end - start, audioDuration * model.settings.speed / duration * width) : width
            let offset = isAdded ? start : 0
            let rect = CGRect(x: offset, y: 5, width: max(1, span), height: 35)
            context.fill(Path(roundedRect: rect, cornerRadius: 4), with: .color(isAdded ? .teal.opacity(0.16) : .secondary.opacity(0.1)))
            guard !model.waveform.isEmpty else { return }
            var waveform = Path()
            for (index, peak) in model.waveform.enumerated() {
                let x = offset + Double(index) / Double(model.waveform.count) * span
                let amplitude = max(1, Double(peak).squareRoot() * 15)
                waveform.move(to: CGPoint(x: x, y: 22.5 - amplitude)); waveform.addLine(to: CGPoint(x: x, y: 22.5 + amplitude))
            }
            context.stroke(waveform, with: .color(isAdded ? .teal.opacity(0.8) : .secondary.opacity(model.settings.muteOriginal ? 0.2 : 0.65)), lineWidth: max(1, span / Double(model.waveform.count) * 0.55))
        }.overlay(alignment: .bottom) { Divider() }.contentShape(Rectangle()).gesture(seekGesture(width: width))
    }
    private func subtitleTrack(width: Double) -> some View {
        ZStack(alignment: .leading) {
            ForEach(model.cues) { cue in
                let start = max(0, min(duration, cue.start)), end = max(0, min(duration, cue.end))
                if end > start {
                    RoundedRectangle(cornerRadius: 3).fill(.purple.opacity(0.45)).frame(width: max(2, (end - start) / duration * width), height: 17)
                        .overlay(alignment: .leading) { Text(verbatim: cue.text).font(.system(size: 8)).lineLimit(1).padding(.horizontal, 4) }
                        .clipped().offset(x: start / duration * width)
                }
            }
        }.frame(width: width, height: 29, alignment: .leading).contentShape(Rectangle()).gesture(seekGesture(width: width))
    }
    private func seekGesture(width: Double) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .named(timelineSpace))
            .onChanged { value in model.seek(value.location.x / width * duration) }
    }
}
