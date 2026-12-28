import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct FormatConverterView: View {
    @ObservedObject var model: ConversionModel
    @Environment(\.locale) private var locale
    @State private var importing = false
    @State private var dropping = false
    @State private var pendingSource: URL?
    @State private var replacingOutput = false
    @State private var projectName = ""
    @State private var renaming = false
    @State private var forceReplace = false
    private var workspace: ConversionWorkspace { model.workspace }
    private var settings: ConversionSettings { workspace.settings }
    private var types: [UTType] { switch model.kind { case .video: [.movie, .video]; case .audio: [.audio]; case .image: [.image, .rawImage] } }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if model.missing {
                HStack { Label("The source file is unavailable. Locate it to continue.", systemImage: "exclamationmark.triangle").foregroundStyle(.orange); Spacer(); Button("Locate source…") { forceReplace = false; importing = true }; Button("Replace File…") { forceReplace = true; importing = true } }.font(.callout).padding(.horizontal, 24).padding(.vertical, 12)
                Divider()
            }
            HSplitView {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        if model.kind == .audio, let source = workspace.source { sourceCard(source) }
                        preview
                        if let source = workspace.source {
                            if model.kind != .audio { sourceCard(source) }
                            if model.kind == .image, !source.details.isEmpty { Text(verbatim: source.details).font(.caption).foregroundStyle(.secondary).textSelection(.enabled).padding(12).frame(maxWidth: .infinity, alignment: .leading).background(.quaternary.opacity(0.2), in: RoundedRectangle(cornerRadius: 8)) }
                            if let detail = model.previewError { Label(detail, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange) }
                        }
                    }.padding(24).frame(maxWidth: .infinity)
                }.frame(minWidth: 560, maxWidth: .infinity)
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        Label("Export Settings", systemImage: "slider.horizontal.3").font(.headline)
                        switch model.kind { case .video: videoSettings; case .audio: audioSettings; case .image: imageSettings }
                        outputSettings
                    }.padding(20)
                }.frame(minWidth: 310, idealWidth: 340, maxWidth: 400).background(.quaternary.opacity(0.12)).disabled(model.busy)
            }
            Divider()
            footer
        }
        .background(.background)
        .overlay { if dropping { RoundedRectangle(cornerRadius: 14).strokeBorder(.tint, style: StrokeStyle(lineWidth: 3, dash: [8])).padding(5).allowsHitTesting(false) } }
        .dropDestination(for: URL.self) { urls, _ in
            guard !model.busy, urls.count == 1, let url = urls.first, url.isFileURL else { return false }
            accept(url); return true
        } isTargeted: { dropping = $0 }
        .fileImporter(isPresented: $importing, allowedContentTypes: types) { result in
            switch result { case .success(let url): accept(url)
            case .failure(let error): if (error as NSError).code != NSUserCancelledError { model.error = error.localizedDescription } }
        }
        .alert("Replace source file?", isPresented: Binding(get: { pendingSource != nil }, set: { if !$0 { pendingSource = nil } })) {
            Button("Cancel", role: .cancel) { pendingSource = nil }
            Button("Replace", role: .destructive) { if let url = pendingSource { model.load(url) }; pendingSource = nil }
        } message: { Text("This project will use the new source. Export settings are kept. If importing fails, the current source is kept.") }
        .alert("Replace existing output?", isPresented: $replacingOutput) {
            Button("Cancel", role: .cancel) { }
            Button("Replace", role: .destructive) { model.convert(replace: true) }
        } message: { Text("The existing output will be replaced only after conversion finishes successfully.") }
        .alert("Rename project", isPresented: $renaming) {
            TextField("Project name", text: $projectName)
            Button("Cancel", role: .cancel) { }
            Button("Save") { model.rename(projectName) }
        }
        .alert("Unable to complete", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("OK", role: .cancel) { model.error = nil }
        } message: { Text(model.error ?? "") }
    }
    private var header: some View {
        HStack(spacing: 20) {
            VStack(alignment: .leading, spacing: 4) {
                Text(LocalizedStringKey(model.kind.converterTitle)).font(.title2.weight(.semibold))
                Button { projectName = model.project.name; renaming = true } label: { HStack(spacing: 6) { Text(verbatim: model.project.name).lineLimit(1); Image(systemName: "pencil").font(.caption2) } }.buttonStyle(.plain).foregroundStyle(.secondary)
            }.frame(maxWidth: .infinity, alignment: .leading)
            Spacer(minLength: 0)
            Button { importing = true } label: { Label(model.missing ? "Locate source…" : workspace.source == nil ? "Choose file…" : "Replace File…", systemImage: "folder") }.disabled(model.busy)
        }.padding(.horizontal, 24).padding(.vertical, 16)
    }
    @ViewBuilder private var preview: some View {
        if workspace.source == nil || model.missing {
            VStack(spacing: 18) {
                Image(systemName: model.kind.symbol).font(.system(size: 48, weight: .light)).foregroundStyle(.tint)
                Text(model.missing ? "Source file missing" : model.kind == .video ? "Drop a video here" : model.kind == .audio ? "Drop an audio file here" : "Drop a photo or RAW here").font(.title2.weight(.medium))
                Text("Preview, choose your settings, and convert on your Mac.").foregroundStyle(.secondary).multilineTextAlignment(.center)
                Button("Choose file…") { importing = true }.buttonStyle(.borderedProminent).controlSize(.large).disabled(model.busy)
                Label("Processed locally on your Mac", systemImage: "lock.shield").font(.caption).foregroundStyle(.secondary)
            }.padding(32).frame(maxWidth: .infinity, minHeight: 370).background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 16))
        } else {
            switch model.kind {
            case .video:
                ConversionVideoPlayer(player: model.player).frame(minHeight: 320, idealHeight: 370).clipShape(RoundedRectangle(cornerRadius: 12))
            case .audio:
                ConversionWaveformView(peaks: model.waveform, player: model.player, duration: workspace.source?.duration ?? 0)
                    .overlay { if model.waveformBusy { ProgressView("Analyzing waveform…").padding(12).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10)) } }
            case .image:
                if let preview = model.imagePreview { ConversionComparisonView(preview: preview, raw: workspace.source?.raw == true).frame(height: 430) }
                else {
                    VStack(spacing: 12) { if model.previewBusy { ProgressView("Preparing export preview…") } else { Image(systemName: "photo.badge.exclamationmark").font(.largeTitle); Text("Preview unavailable").foregroundStyle(.secondary) } }.frame(maxWidth: .infinity, minHeight: 430).background(.quaternary.opacity(0.2), in: RoundedRectangle(cornerRadius: 12))
                }
            }
        }
    }
    private func sourceCard(_ source: ConversionSource) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack { Text("Source File").font(.headline); Spacer(); Button("Replace File…") { forceReplace = true; importing = true }.disabled(model.busy) }
            HStack(spacing: 12) {
                Image(systemName: model.kind.symbol).font(.title).foregroundStyle(.tint).frame(width: 48, height: 48).background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                VStack(alignment: .leading, spacing: 6) { Text(verbatim: source.url.lastPathComponent).font(.callout.weight(.semibold)).lineLimit(2); Text(verbatim: source.summary).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }
            }
        }.padding(16).frame(maxWidth: .infinity, alignment: .leading).background(.quaternary.opacity(0.2), in: RoundedRectangle(cornerRadius: 12))
    }
    private func setting<T>(_ path: WritableKeyPath<ConversionSettings, T>) -> Binding<T> {
        Binding(get: { model.workspace.settings[keyPath: path] }, set: { value in model.update { $0.settings[keyPath: path] = value } })
    }
    private func card<Content: View>(_ title: LocalizedStringKey, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) { Text(title).font(.subheadline.weight(.semibold)); content() }.padding(14).frame(maxWidth: .infinity, alignment: .leading).background(.quaternary.opacity(0.24), in: RoundedRectangle(cornerRadius: 10))
    }
    private var videoSettings: some View {
        Group {
            card("Format") {
                Picker("Container", selection: setting(\.videoContainer)) { Text(verbatim: "MP4").tag("mp4"); Text(verbatim: "QuickTime MOV").tag("mov") }.disabled(settings.videoCodec == "prores")
                Picker("Video Codec", selection: setting(\.videoCodec)) {
                    ForEach(["h264", "hevc", "prores", "av1"], id: \.self) { codec in Text(verbatim: ["h264": "H.264", "hevc": "HEVC (H.265)", "prores": "Apple ProRes", "av1": "AV1 (SVT-AV1)"][codec]!).tag(codec).disabled(!model.capabilities.supportsVideo(codec)) }
                }
                if settings.videoCodec == "prores" {
                    Picker("Profile", selection: setting(\.videoProfile)) { Text(verbatim: "ProRes 422").tag("422"); Text(verbatim: "ProRes 422 HQ").tag("422hq") }
                } else if settings.videoCodec != "h264" {
                    Picker("Profile", selection: setting(\.videoProfile)) { Text("Main · 8-bit").tag("main"); Text("Main 10 · 10-bit").tag("main10") }
                }
            }
            card("Video") {
                Picker("Resolution", selection: setting(\.maxDimension)) { Text("Keep Original").tag(0); Text("Long edge · 3840 px").tag(3840); Text("Long edge · 1920 px").tag(1920); Text("Long edge · 1280 px").tag(1280); Text("Long edge · 640 px").tag(640) }
                Picker("Frame rate", selection: setting(\.fps)) { Text("Match Source").tag(0.0); ForEach([23.976, 24, 25, 29.97, 30, 50, 59.94, 60], id: \.self) { Text(verbatim: "\($0.formatted()) fps").tag($0) } }
                if settings.videoCodec != "prores" {
                    videoBitratePicker
                }
                if workspace.source?.hdr == true {
                    Picker("HDR", selection: setting(\.hdrMode)) { Text("Preserve HDR · 10-bit").tag("preserve").disabled(settings.videoCodec == "h264"); Text("Tone-map to SDR").tag("sdr") }
                    Text("Preserving HDR uses a 10-bit encoding path.").font(.caption).foregroundStyle(.secondary)
                }
            }
            card("Performance") {
                if settings.videoCodec == "av1" { Label("SVT-AV1 · Software encoding", systemImage: "cpu").font(.callout) }
                else { Toggle("Hardware Acceleration", isOn: setting(\.hardware)); Text("VideoToolbox · The conversion reports an error if the selected hardware encoder is unavailable.").font(.caption).foregroundStyle(.secondary) }
            }
            card("Audio") {
                Picker("Audio Codec", selection: setting(\.videoAudio)) { Text("AAC").tag("aac"); Text("Apple Lossless").tag("alac"); Text("No Audio").tag("none") }
                if settings.videoAudio == "aac" { bitratePicker }
                Toggle("Preserve Metadata", isOn: setting(\.preserveMetadata))
            }
        }
    }
    private var videoBitratePicker: some View {
        let plan = workspace.source.map { VideoConversionPlan(source: $0, settings: settings) }
        return VStack(alignment: .leading, spacing: 8) {
            Picker("Target bitrate", selection: Binding(get: { plan?.preset ?? settings.bitratePreset }, set: { value in
                model.update { $0.settings.bitratePreset = value }
            })) {
                ForEach(VideoBitratePreset.allCases, id: \.self) { preset in
                    Text(LocalizedStringKey(preset.title)).tag(preset)
                        .disabled(preset == .source && (workspace.source?.bitrate ?? 0) <= 0)
                }
            }.pickerStyle(.menu)
            if let bitrate = plan?.bitrate {
                HStack {
                    Text("Automatic target")
                    Spacer()
                    Text(verbatim: "\((Double(bitrate) / 1_000_000).formatted(.number.precision(.fractionLength(2)))) Mbps").monospacedDigit()
                }.font(.caption).foregroundStyle(.secondary)
            }
            Text(plan?.preset == .source
                 ? "Matches the source video’s average bitrate. Re-encoding may change quality and file size."
                 : "High favors detail; Low saves space. The target adapts to codec, resolution, frame rate, and HDR.")
                .font(.caption).foregroundStyle(.secondary)
            if settings.bitratePreset == .source && plan?.preset != .source {
                Text("Source bitrate unavailable. Using Medium.").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
    private var audioSettings: some View {
        Group {
            card("Format & Quality") {
                Picker("Format", selection: setting(\.audioFormat)) {
                    ForEach(["flac", "alac", "mp3", "aac", "opus", "wav", "aiff"], id: \.self) { Text(verbatim: $0.uppercased()).tag($0).disabled(["mp3", "opus"].contains($0) && !model.capabilities.extras) }
                }
                Picker("Sample rate", selection: setting(\.sampleRate)) {
                    Text("Match Source").tag(0.0).disabled(settings.audioFormat == "opus")
                    ForEach([22050.0, 32000, 44100, 48000, 88200, 96000, 192000], id: \.self) { rate in Text(verbatim: "\((rate / 1000).formatted()) kHz").tag(rate).disabled((settings.audioFormat == "opus" && rate != 48000) || (settings.audioFormat == "mp3" && rate > 48000)) }
                }
                if ["aac", "mp3", "opus"].contains(settings.audioFormat) { bitratePicker }
                else { Picker("Bit Depth", selection: setting(\.bitDepth)) { Text("16-bit").tag(16); Text("24-bit").tag(24) } }
                Picker("Channels", selection: setting(\.channels)) { Text("Match Source").tag(0).disabled((workspace.source?.channels ?? 0) > 2); Text("Mono").tag(1); Text("Stereo").tag(2) }
                if settings.audioFormat == "flac" {
                    if model.capabilities.extras { Picker("Compression Level", selection: setting(\.compression)) { ForEach(0...8, id: \.self) { Text(verbatim: "\($0)").tag($0) } } }
                    Text("Lossless compression · Higher levels use more time, with the same audio quality.").font(.caption).foregroundStyle(.secondary)
                }
            }
            card("Metadata & Loudness") {
                Toggle("Preserve Metadata & Tags", isOn: setting(\.preserveMetadata))
                Text("Keeps title, artist, album, date, track, genre, comments, and artwork when supported by the source and target.").font(.caption).foregroundStyle(.secondary)
                Toggle("Normalize Audio", isOn: setting(\.normalize))
                Text("Target −16 LUFS · Sample peak limit −1 dBFS. The peak limit may prevent reaching the target loudness.").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
    private var bitratePicker: some View {
        Picker("Bitrate", selection: setting(\.audioKbps)) { ForEach([64, 96, 128, 192, 256, 320], id: \.self) { Text(verbatim: "\($0) kbps").tag($0) } }
    }
    private var imageSettings: some View {
        Group {
            card("Format") {
                Picker("Format", selection: setting(\.imageFormat)) { ForEach(["heic", "avif", "webp", "jpeg", "png", "tiff"], id: \.self) { format in Text(verbatim: format.uppercased()).tag(format).disabled(!model.capabilities.supportsImage(format)) } }
            }
            card("Color Space") {
                Picker("Color Space", selection: setting(\.colorSpace)) { Text(verbatim: "Display P3").tag("p3"); Text(verbatim: "sRGB").tag("srgb") }.pickerStyle(.segmented).labelsHidden()
                if !["png", "tiff"].contains(settings.imageFormat) {
                    HStack { Text("Quality"); Spacer(); Text(settings.quality, format: .percent.precision(.fractionLength(0))).foregroundStyle(.secondary).monospacedDigit() }
                    Slider(value: setting(\.quality), in: 0.1...1, step: 0.01)
                } else { Text("Lossless pixel encoding").font(.caption).foregroundStyle(.secondary) }
            }
            card("Metadata") { Toggle("Preserve EXIF & Metadata", isOn: setting(\.preserveMetadata)); Toggle("Embed Color Profile", isOn: setting(\.embedProfile)) }
        }
    }
    private var outputSettings: some View {
        card("Output Destination") {
            HStack {
                Text(verbatim: workspace.outputDirectory.map { ConversionFiles.resolve($0, bookmark: workspace.outputBookmark).path } ?? AppLocalization.string("Choose a folder…", locale: locale)).font(.caption).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                Spacer(minLength: 4); Button("Browse…", action: model.chooseOutput)
            }
            TextField("Output filename", text: Binding(get: { model.workspace.outputName }, set: { value in model.update { $0.outputName = value } })).textFieldStyle(.roundedBorder)
            Text("The extension follows the selected format.").font(.caption).foregroundStyle(.tertiary)
            if let estimate = model.estimate { Text("Estimated output: \(estimate)").font(.caption).foregroundStyle(.secondary) }
            else { Text("Output size is available after conversion.").font(.caption).foregroundStyle(.secondary) }
        }
    }
    private var footer: some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text(model.paused ? "Paused" : LocalizedStringKey(model.progress.phase)).font(.callout).lineLimit(1)
                    if model.busy && model.operation == "convert" {
                        Text(model.progress.fraction, format: .percent.precision(.fractionLength(0))).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        if model.progress.unitsPerSecond > 0 { Text(verbatim: model.kind == .video ? "\(Int(model.progress.unitsPerSecond)) fps" : "\(ByteCountFormatter.string(fromByteCount: Int64(model.progress.unitsPerSecond), countStyle: .file))/s").font(.caption.monospacedDigit()).foregroundStyle(.secondary) }
                        if let remaining = model.progress.remaining, remaining.isFinite { Text("\(Int(max(0, remaining))) s remaining").font(.caption.monospacedDigit()).foregroundStyle(.secondary) }
                    } else if let bytes = workspace.resultBytes { Text(verbatim: ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)).font(.caption).foregroundStyle(.secondary) }
                }
                if model.busy { if model.operation == "import" { ProgressView().progressViewStyle(.linear) } else { ProgressView(value: model.progress.fraction) } }
                else if let estimate = model.estimate { Text("Estimated output: \(estimate)").font(.caption).foregroundStyle(.secondary) }
            }.frame(maxWidth: .infinity, alignment: .leading)
            if model.busy {
                if model.canPause { Button(action: model.togglePause) { Image(systemName: model.paused ? "play.fill" : "pause.fill") }.help(model.paused ? "Resume" : "Pause") }
                Button("Cancel", action: model.cancel).keyboardShortcut(.cancelAction)
            } else {
                if model.hasResult { Button("Show in Finder", action: model.reveal) }
                Button(action: convert) { Label("Convert", systemImage: "arrow.right") }.buttonStyle(.borderedProminent).controlSize(.large).disabled(!model.canConvert).keyboardShortcut(.return, modifiers: [.command])
            }
        }.padding(.horizontal, 24).padding(.vertical, 16).background(.bar)
    }
    private func accept(_ url: URL) { if forceReplace { forceReplace = false; pendingSource = url } else if model.missing { model.load(url, relocating: true) } else if workspace.source != nil { pendingSource = url } else { model.load(url) } }
    private func convert() {
        do {
            let destination = try ConversionFiles.destination(workspace: workspace, kind: model.kind)
            let directory = workspace.outputDirectory.map { ConversionFiles.resolve($0, bookmark: workspace.outputBookmark) }
            let access = directory?.startAccessingSecurityScopedResource() ?? false
            defer { if access { directory?.stopAccessingSecurityScopedResource() } }
            if FileManager.default.fileExists(atPath: destination.path) { replacingOutput = true } else { model.convert() }
        } catch { model.error = error.localizedDescription }
    }
}
