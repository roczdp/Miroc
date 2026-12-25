import AppKit
import AVKit
import SwiftUI
import UniformTypeIdentifiers

struct VideoToGIFView: View {
    @ObservedObject var model: VideoToGIFModel
    @Binding var projectName: String
    @State private var showsImporter = false
    @State private var pendingVideo: VideoSource?
    @State private var isDropTarget = false
    @Environment(\.locale) private var locale

    var body: some View {
        VStack(spacing: 0) {
            header
            if model.needsSource {
                HStack(spacing: 12) {
                    Label("The source video is unavailable. Locate the original video to continue.", systemImage: "exclamationmark.triangle")
                        .font(.callout).foregroundStyle(.orange)
                    Spacer()
                    Button("Locate video…") { showsImporter = true }
                }
                .padding(.horizontal, 24).padding(.bottom, 16)
            }
            steps
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    switch model.step {
                    case 2: selectionStep
                    case 3: exportStep
                    default: clipStep
                    }
                }
                .padding(24)
                .frame(maxWidth: 1100)
                .frame(maxWidth: .infinity)
            }
            .id(model.step)
            .disabled(model.needsSource)
            if let phase = model.phase {
                HStack(spacing: 14) {
                    Text(LocalizedStringKey(phase))
                    ProgressView(value: model.progress)
                    Button("Cancel", action: model.cancel)
                }
                .padding(16)
                .background(.bar)
            }
        }
        .background(.background)
        .overlay {
            if isDropTarget {
                RoundedRectangle(cornerRadius: 16)
                    .strokeBorder(.tint, style: StrokeStyle(lineWidth: 3, dash: [10]))
                    .padding(6)
                    .allowsHitTesting(false)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard !model.isBusy, urls.count == 1, let url = urls.first, url.isFileURL else { return false }
            open(url)
            return true
        } isTargeted: { isDropTarget = $0 }
        .fileImporter(isPresented: $showsImporter, allowedContentTypes: [.movie, .video]) { result in
            switch result {
            case .success(let url): open(url)
            case .failure(let error):
                if (error as NSError).code != NSUserCancelledError {
                    model.errorKey = "The video could not be opened. Try another file."
                    model.errorDetail = error.localizedDescription
                }
            }
        }
        .alert("Open a new video?", isPresented: Binding(
            get: { pendingVideo != nil },
            set: { if !$0 { pendingVideo = nil } }
        )) {
            Button("Cancel", role: .cancel) { pendingVideo = nil }
            Button("Open new video", role: .destructive) {
                if let video = pendingVideo { model.load(video.url) }
                pendingVideo = nil
            }
        } message: {
            Text("Opening a new video clears the clip, frame selection, crop, and export settings. The current work is kept if opening fails.")
        }
        .alert("Unable to complete", isPresented: Binding(
            get: { model.errorKey != nil },
            set: { if !$0 { model.errorKey = nil; model.errorDetail = nil } }
        )) {
            Button("OK", role: .cancel) { model.errorKey = nil }
        } message: {
            Text(errorMessage)
        }
        .onChange(of: model.step) { _, _ in model.player?.pause() }
        .onDisappear { model.player?.pause() }
        .disabled(model.isRestoring)
    }

    private var errorMessage: String {
        let message = AppLocalization.string(model.errorKey ?? "", locale: locale)
        return model.errorDetail.map { message + "\n" + $0 } ?? message
    }

    private func open(_ url: URL) {
        if model.needsSource { model.locateSource(url) }
        else if model.source == nil { model.load(url) }
        else { pendingVideo = VideoSource(url: url) }
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text("Video to GIF").font(.title2.weight(.semibold))
                GIFProjectNameField(name: $projectName)
                    .padding(.vertical, 4)
                if let source = model.source {
                    Text(verbatim: source.url.lastPathComponent)
                        .font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                } else if model.needsSource {
                    Text("Source video missing").font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("Choose a moment. Keep the frames that matter.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            Button { showsImporter = true } label: {
                Label(model.needsSource ? "Locate video…" : (model.source == nil ? "Choose video…" : "Change video"), systemImage: "folder")
            }
            .disabled(model.isBusy)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 16)
    }

    private var steps: some View {
        HStack(spacing: 8) {
            stepButton(1, title: "Extract video clip", enabled: true)
            Image(systemName: "chevron.right").foregroundStyle(.tertiary)
            stepButton(2, title: "Select video frames", enabled: !model.frames.isEmpty)
            Image(systemName: "chevron.right").foregroundStyle(.tertiary)
            stepButton(3, title: "Size & export", enabled: !model.appliedFrames.isEmpty)
        }
        .padding(.horizontal, 24)
        .padding(.bottom, 16)
    }

    private func stepButton(_ number: Int, title: LocalizedStringKey, enabled: Bool) -> some View {
        Button { model.step = number } label: {
            HStack(spacing: 8) {
                Text(verbatim: "\(number)")
                    .font(.caption.weight(.bold))
                    .frame(width: 23, height: 23)
                    .background(model.step == number ? Color.accentColor : Color.secondary.opacity(0.15), in: Circle())
                    .foregroundStyle(model.step == number ? .white : .primary)
                Text(title).font(.callout.weight(model.step == number ? .semibold : .regular))
                    .lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(9)
            .background(model.step == number ? Color.accentColor.opacity(0.10) : .clear, in: RoundedRectangle(cornerRadius: 10))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled || model.isBusy)
    }

    @ViewBuilder private var clipStep: some View {
        if let metadata = model.metadata {
            MutedVideoPlayer(player: model.player, duration: metadata.duration)
                .frame(height: 320)
                .disabled(model.isBusy)
                .clipShape(RoundedRectangle(cornerRadius: 12))
            HStack {
                Label("Muted playback", systemImage: "speaker.slash.fill")
                Spacer()
                Text(verbatim: "\(metadata.width) × \(metadata.height) px · \(metadata.duration.formatted(.number.precision(.fractionLength(2)))) s · \(metadata.fps.formatted(.number.precision(.fractionLength(0...3)))) fps")
            }
            .font(.caption).foregroundStyle(.secondary)
            group("Clip range") {
                timeControl("Start", value: $model.start, duration: metadata.duration, record: model.recordStart)
                timeControl("End", value: $model.end, duration: metadata.duration, record: model.recordEnd)
                Text("Clip duration: \(max(0, model.end - model.start), specifier: "%.3f") s")
                    .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                if !model.rangeIsValid {
                    warning("Choose a clip of at least 1 second within the video. For shorter videos, select the whole video.")
                }
            }
            group("Frame extraction") {
                HStack {
                    Picker("Extraction FPS", selection: $model.fps) {
                        ForEach(metadata.frameRates, id: \.self) { fps in
                            Text(verbatim: "\(fps.formatted(.number.precision(.fractionLength(0...3)))) fps").tag(fps)
                        }
                    }
                    .frame(maxWidth: 260)
                    Spacer()
                    Text("\(model.clip.frameCount) / 300 frames")
                        .monospacedDigit().foregroundStyle(model.clip.frameCount > 300 ? .orange : .secondary)
                }
                if model.clip.frameCount > 300 {
                    warning("This selection exceeds 300 frames. Shorten the clip or lower the frame rate.")
                    Text("Maximum clip length at this FPS: \(300 / max(0.001, model.fps), specifier: "%.3f") s")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Text("Candidate frames are sampled before the end boundary. Duplicate source frames in variable-rate video are kept only once.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .disabled(model.isBusy)
            applyFooter("Apply & select frames", enabled: model.canExtract, action: model.extract)
        } else {
            VStack(spacing: 18) {
                Image(systemName: "film.stack").font(.system(size: 48, weight: .light)).foregroundStyle(.tint)
                Text("Drop a video here").font(.title2.weight(.medium))
                Text("Trim a clip, select frames, and create a GIF on your Mac.")
                    .foregroundStyle(.secondary).multilineTextAlignment(.center)
                Button("Choose video…") { showsImporter = true }
                    .buttonStyle(.borderedProminent).controlSize(.large).disabled(model.isBusy)
                Label("Processed locally on your Mac", systemImage: "lock.shield")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(32)
            .frame(maxWidth: .infinity, minHeight: 370)
            .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 16))
        }
    }

    private func timeControl(_ title: LocalizedStringKey, value: Binding<Double>, duration: Double,
                             record: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title).frame(width: 42, alignment: .leading)
                TextField(title, value: value, format: .number.precision(.fractionLength(0...3)))
                    .textFieldStyle(.roundedBorder).frame(width: 100)
                    .monospacedDigit()
                Text("s").foregroundStyle(.secondary)
                Spacer()
                Button("Set to playhead", action: record)
            }
            Slider(value: value, in: 0...duration) { editing in
                if !editing { model.seek(value.wrappedValue) }
            }
            .accessibilityLabel(Text(title))
        }
        .disabled(model.isBusy)
    }

    @ViewBuilder private var selectionStep: some View {
        if !model.framesAreCurrent {
            warning("Step 1 has unapplied changes. Apply step 1 before continuing or exporting.")
        }
        group("Select video frames") {
            HStack {
                Text("\(model.selectedIDs.count) of \(model.frames.count) selected").font(.callout.monospacedDigit())
                Spacer()
                Button("All") { model.selectAll(true) }
                Button("None") { model.selectAll(false) }
                Button("Invert", action: model.invertSelection)
            }
            GIFCoverFlow(frames: model.frames, selectedIDs: model.selectedIDs,
                         focusedIndex: $model.focusedIndex, toggle: model.toggleFrame)
                .id(model.selectionRevision)
            Text("Browse with the timeline, scrolling, or arrow keys. Click the centered frame or press Space to select it.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .disabled(model.isBusy)
        group("Rule-based selection") {
            HStack {
                Text("Keep 1 in every")
                TextField("Frame interval", value: $model.selectionInterval, format: .number)
                    .textFieldStyle(.roundedBorder).frame(width: 65)
                Text("frames")
                Spacer()
                Button("Select by rule") { model.selectEvery(model.selectionInterval) }
                    .disabled(model.selectionInterval < 1 || model.selectionInterval > 300)
                Button("Undo", action: model.undoFrameSelection).disabled(model.undoSelection == nil)
            }
            Text("Starts at frame 1 and replaces the current selection. An interval of 3 keeps frames 1, 4, 7…")
                .font(.caption).foregroundStyle(.secondary)
        }
        .disabled(model.isBusy)
        group("Selected frames preview") {
            Picker("Playback timing", selection: $model.playbackMode) {
                ForEach(GIFPlaybackMode.allCases, id: \.self) { mode in
                    Text(LocalizedStringKey(mode.titleKey)).tag(mode)
                }
            }
            .disabled(model.isBusy)
            Text(model.playbackMode == .fixed
                 ? "Removing frames shortens the animation."
                 : "Retained frames hold until the next retained frame. The first frame also covers any leading gap.")
                .font(.caption).foregroundStyle(.secondary)
            if let source = model.source, let metadata = model.metadata {
                GIFPlaybackView(source: source, metadata: metadata, frames: model.selectedFrames,
                                timeline: model.selectionTimeline)
                    .id(model.selectionRevision)
            }
            timingNote
        }
        applyFooter("Apply & set export", enabled: model.canApplySelection, action: model.applySelection)
    }

    @ViewBuilder private var exportStep: some View {
        if model.hasUnappliedChanges {
            warning("An earlier step has unapplied changes. Apply it before exporting; later work will be cleared.")
        }
        if let source = model.source, let metadata = model.metadata {
            group("Crop selected frames") {
                GIFPlaybackView(source: source, metadata: metadata, frames: model.appliedFrames,
                                timeline: model.outputTimeline, crop: $model.crop,
                                locksAspectRatio: model.locksAspectRatio)
                    .id(model.outputRevision)
                Text("Drag inside the crop to move it. Drag an edge or corner to resize. Editing pauses playback.")
                    .font(.caption).foregroundStyle(.secondary)
                ViewThatFits(in: .horizontal) {
                    HStack { cropFields }
                    VStack(alignment: .leading, spacing: 10) {
                        HStack { cropField("X", keyPath: \.x); cropField("Y", keyPath: \.y) }
                        HStack { cropField("Width", keyPath: \.width); cropField("Height", keyPath: \.height) }
                    }
                }
                HStack {
                    Toggle("Lock aspect ratio", isOn: $model.locksAspectRatio).toggleStyle(.checkbox)
                    Spacer()
                    Button("Reset crop", action: model.resetCrop)
                }
                Text("Coordinates use the upright video's original pixels, with (0, 0) at the top left.")
                    .font(.caption).foregroundStyle(.secondary)
                if !model.cropIsValid { warning("Keep the crop inside the video and choose a scale above 0% and at most 100%.") }
            }
            .disabled(model.isBusy)
            group("GIF size") {
                HStack {
                    Text("Scale")
                    Slider(value: $model.scale, in: 1...100, step: 1)
                    TextField("Scale", value: $model.scale, format: .number.precision(.fractionLength(0...2)))
                        .textFieldStyle(.roundedBorder).frame(width: 70)
                    Text("%")
                }
                .disabled(model.isBusy)
                Text("100% keeps one output pixel per source pixel.").font(.caption).foregroundStyle(.secondary)
                if model.outputIsValid {
                    Text("\(model.settings.width) × \(model.settings.height) px · \(model.appliedFrames.count) frames · \(model.outputTimeline.duration, specifier: "%.2f") s")
                        .font(.headline.monospacedDigit())
                } else {
                    warning("Keep the crop inside the video and choose a scale above 0% and at most 100%.")
                }
                Label("Loop forever", systemImage: "repeat").font(.caption).foregroundStyle(.secondary)
                timingNote
                if model.outputIsValid {
                    let bytes = Double(model.settings.width) * Double(model.settings.height) * Double(model.appliedFrames.count) * 4
                    Text("Uncompressed frame data: \(ByteCountFormatter.string(fromByteCount: Int64(min(bytes, Double(Int64.max / 2))), countStyle: .memory)) (GIF file size is determined after encoding).")
                        .font(.caption).foregroundStyle(.secondary)
                    if bytes > 256 * 1024 * 1024 {
                        warning("Large output: encoding at this size may use substantial memory. Reduce the crop or scale if needed.")
                    }
                }
            }
            group("Final preview") {
                if model.outputIsValid {
                    GIFPlaybackView(source: source, metadata: metadata, frames: model.appliedFrames,
                                    timeline: model.outputTimeline, outputSettings: model.settings,
                                    encodedURL: model.result?.url)
                        .id(model.outputRevision)
                }
                HStack {
                    Text(model.result == nil ? "Live simulation. Generate an exact preview to check GIF colors and file size." : "Exact GIF preview")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Generate exact preview", action: model.generate)
                        .disabled(!model.canEncode || model.result != nil)
                }
                if let result = model.result {
                    Text(verbatim: "\(result.width) × \(result.height) px · \(ByteCountFormatter.string(fromByteCount: Int64(result.byteCount), countStyle: .file))")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            HStack {
                if model.savedURL != nil {
                    Label("GIF saved", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    Button("Show in Finder", action: model.revealSavedFile)
                }
                Spacer()
                Button(action: model.export) { Label("Export GIF…", systemImage: "square.and.arrow.down") }
                    .buttonStyle(.borderedProminent).controlSize(.large).disabled(!model.canEncode)
            }
        }
    }

    private var cropFields: some View {
        Group {
            cropField("X", keyPath: \.x)
            cropField("Y", keyPath: \.y)
            cropField("Width", keyPath: \.width)
            cropField("Height", keyPath: \.height)
        }
    }

    private func cropField(_ title: LocalizedStringKey, keyPath: WritableKeyPath<GIFCrop, Int>) -> some View {
        HStack(spacing: 5) {
            Text(title).font(.callout)
            TextField(title, value: Binding(
                get: { model.crop[keyPath: keyPath] },
                set: { model.crop[keyPath: keyPath] = $0 }
            ), format: .number.grouping(.never))
                .textFieldStyle(.roundedBorder).frame(minWidth: 48, maxWidth: 90)
                .monospacedDigit()
        }
    }

    private var timingNote: some View {
        Text("Preview and export share 0.01 s timing units, with a 0.02 s minimum per frame for playback compatibility. High extraction FPS can increase playback duration.")
            .font(.caption).foregroundStyle(.secondary)
    }

    private func group<Content: View>(_ title: LocalizedStringKey, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.headline)
            content()
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 14))
    }

    private func warning(_ text: LocalizedStringKey) -> some View {
        Label(text, systemImage: "exclamationmark.triangle")
            .font(.caption).foregroundStyle(.orange)
    }

    private func applyFooter(_ title: LocalizedStringKey, enabled: Bool, action: @escaping () -> Void) -> some View {
        VStack(alignment: .trailing, spacing: 10) {
            Text("Applying this step discards all work in the following steps.")
                .font(.caption).foregroundStyle(.secondary)
            Button(action: action) { Text(title) }
                .buttonStyle(.borderedProminent).controlSize(.large).disabled(!enabled)
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
    }
}

private struct GIFProjectNameField: View {
    @Binding var name: String
    @State private var draft: String
    @FocusState private var isFocused: Bool

    init(name: Binding<String>) {
        _name = name
        _draft = State(initialValue: name.wrappedValue)
    }

    var body: some View {
        HStack(spacing: 8) {
            Text("Project name").font(.callout).foregroundStyle(.secondary)
            TextField("Project name", text: $draft)
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: 320)
                .focused($isFocused)
                .onChange(of: draft) { _, value in
                    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty && trimmed != name { name = trimmed }
                }
                .onChange(of: name) { _, value in
                    if !isFocused { draft = value }
                }
                .onChange(of: isFocused) { _, focused in
                    if !focused { draft = name }
                }
                .onSubmit { draft = name; isFocused = false }
        }
    }
}

private struct VideoPreview: NSViewRepresentable {
    let player: AVPlayer?

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .none
        view.showsFullScreenToggleButton = false
        view.player = player
        player?.isMuted = true
        return view
    }

    func updateNSView(_ nsView: AVPlayerView, context: Context) {
        if nsView.player !== player { nsView.player = player }
        player?.isMuted = true
    }

    static func dismantleNSView(_ nsView: AVPlayerView, coordinator: ()) {
        nsView.player?.pause()
        nsView.player = nil
    }
}

private struct MutedVideoPlayer: View {
    let player: AVPlayer?
    let duration: Double

    var body: some View {
        VStack(spacing: 8) {
            VideoPreview(player: player)
            TimelineView(.periodic(from: .now, by: 0.05)) { _ in
                let time = max(0, min(duration, player?.currentTime().seconds ?? 0))
                HStack {
                    Button {
                        player?.isMuted = true
                        if player?.rate == 0 { player?.play() } else { player?.pause() }
                    } label: { Image(systemName: player?.rate == 0 ? "play.fill" : "pause.fill") }
                        .accessibilityLabel(player?.rate == 0 ? Text("Play") : Text("Pause"))
                    Slider(value: Binding(get: { time }, set: { value in
                        player?.seek(to: CMTime(seconds: value, preferredTimescale: 60000),
                                     toleranceBefore: .zero, toleranceAfter: .zero)
                    }), in: 0...duration)
                        .accessibilityLabel(Text("Video playback timeline"))
                    Text(verbatim: String(format: "%.3f / %.3f s", time, duration))
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
        }
    }
}
