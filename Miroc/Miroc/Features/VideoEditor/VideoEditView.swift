import AVKit
import SwiftUI
import UniformTypeIdentifiers

struct VideoEditView: View {
    @ObservedObject var model: VideoEditModel
    @State private var importer = false
    @State private var importKind = "video"
    @State private var replacing: URL?
    @State private var locatingSource = false
    @State private var editingSRT = false
    @State private var srtDraft = ""
    @State private var srtError: String?
    @State private var showingTrim = false
    @Environment(\.locale) private var locale

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                canvas.frame(maxWidth: .infinity, maxHeight: .infinity)
                transport
                EditTimelineView(model: model).frame(height: 184)
                statusBar
            }
            Divider()
            inspector.frame(width: 292)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                HStack(spacing: 8) {
                    Button { choose("video") } label: { Label("Import", systemImage: "plus") }
                        .disabled(model.busy || model.exporting)
                    Menu {
                        ForEach([0.5, 0.75, 1.0, 1.25, 1.5, 2.0], id: \.self) { zoom in
                            Button { model.setZoom(canvas: zoom) } label: {
                                Text(zoom, format: .percent.precision(.fractionLength(0)))
                            }
                        }
                    } label: { Text("Zoom") }
                        .help("Canvas zoom")
                    Menu {
                        ForEach(["Original", "Free", "16:9", "9:16", "1:1", "4:3"], id: \.self) { aspect in
                            Button { model.setAspect(aspect) } label: {
                                if model.settings.aspect == aspect { Label(LocalizedStringKey(aspect), systemImage: "checkmark") }
                                else { Text(LocalizedStringKey(aspect)) }
                            }
                        }
                        Divider()
                        Button("Reset to full frame") { model.setAspect("Original") }
                    } label: { Text(LocalizedStringKey(model.settings.aspect)) }
                        .disabled(model.source == nil || model.exporting)
                        .help("Crop aspect ratio")
                }
                .labelStyle(.titleAndIcon)
                .menuStyle(.borderlessButton)
                .fixedSize()
                .buttonStyle(EditCompactButtonStyle())
            }
        }
        .fileImporter(isPresented: $importer, allowedContentTypes: importKind == "srt" ? [.init(filenameExtension: "srt") ?? .plainText] : importKind == "audio" ? [.audio, .movie] : [.movie], allowsMultipleSelection: false) { result in
            do {
                guard let url = try result.get().first else { return }
                if importKind == "srt" { model.importSRT(url) }
                else if importKind == "audio" { model.importAudio(url) }
                else { accept(url) }
            } catch { model.error = error.localizedDescription }
        }
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            guard !model.busy, !model.exporting, let provider = providers.first else { return false }
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                guard let url else { return }
                Task { @MainActor in accept(url) }
            }
            return true
        }
        .confirmationDialog("Replace the source video?", isPresented: Binding(get: { replacing != nil }, set: { if !$0 { replacing = nil } }), titleVisibility: .visible) {
            Button("Replace video", role: .destructive) { if let url = replacing { model.load(url) }; replacing = nil }
            Button("Cancel", role: .cancel) { replacing = nil }
        } message: { Text("Importing another video resets the current edits, added audio, and subtitles. If importing fails, your current work is kept.") }
        .alert("Unable to complete", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("OK", role: .cancel) { model.error = nil }
        } message: { Text(model.error ?? "") }
        .alert("Replace existing output?", isPresented: Binding(get: { model.exportReplacementURL != nil }, set: { if !$0 { model.exportReplacementURL = nil } }), presenting: model.exportReplacementURL) { destination in
            Button("Replace", role: .destructive) { model.exportReplacementURL = nil; model.export(to: destination) }
            Button("Cancel", role: .cancel) { model.exportReplacementURL = nil }
        } message: { destination in
            Text("The selected output file already exists. Exporting will replace it.")
                + Text(verbatim: "\n\n" + destination.path)
        }
        .alert("Unable to save the exported video", isPresented: Binding(get: { model.exportSaveFailureURL != nil }, set: { if !$0 { model.exportSaveFailureURL = nil } }), presenting: model.exportSaveFailureURL) { destination in
            Button("Choose file and retry…") { model.chooseExport(suggesting: destination) }
            Button("Cancel", role: .cancel) { model.exportSaveFailureURL = nil }
        } message: { destination in
            Text("The video is ready in the application cache. Select the file again to grant write access, or choose another location. Retrying will reuse the finished video if the edit settings are unchanged.")
                + Text(verbatim: "\n\n" + model.exportSaveFailureReason)
                + Text(verbatim: "\n\n" + destination.path)
        }
        .sheet(isPresented: $editingSRT) { subtitleEditor }
    }

    private var canvas: some View {
        GeometryReader { geometry in
            ZStack {
                Color(nsColor: .underPageBackgroundColor)
                if let source = model.source, !model.missing {
                    let available = CGSize(width: max(1, geometry.size.width - 64), height: max(1, geometry.size.height - 54))
                    let scale = min(available.width / Double(source.width), available.height / Double(source.height)) * model.project.canvasZoom
                    let size = CGSize(width: Double(source.width) * scale, height: Double(source.height) * scale)
                    ZStack(alignment: .topLeading) {
                        EditPlayerSurface(player: model.player).frame(width: size.width, height: size.height)
                        EditCropOverlay(crop: Binding(get: { model.settings.crop }, set: { value in model.update({ $0.crop = value }, rebuild: false) }), aspect: model.settings.aspect, sourceSize: CGSize(width: source.width, height: source.height))
                        let crop = model.settings.crop
                        let rect = CGRect(x: crop.x * size.width, y: crop.y * size.height, width: crop.width * size.width, height: crop.height * size.height)
                        if !model.currentSubtitle.isEmpty {
                            Text(verbatim: model.currentSubtitle)
                                .font(.custom(model.settings.subtitleFont, size: model.settings.subtitleSize * scale))
                                .multilineTextAlignment(model.settings.subtitleAlignment == "left" ? .leading : model.settings.subtitleAlignment == "right" ? .trailing : .center)
                                .foregroundStyle(.white)
                                .shadow(color: .black, radius: 2, y: 1)
                                .padding(.horizontal, rect.width * 0.06)
                                .padding(.bottom, rect.height * 0.075)
                                .frame(width: rect.width, height: rect.height, alignment: model.settings.subtitleAlignment == "left" ? .bottomLeading : model.settings.subtitleAlignment == "right" ? .bottomTrailing : .bottom)
                                .position(x: rect.midX, y: rect.midY)
                                .allowsHitTesting(false)
                        }
                        HStack(spacing: 5) {
                            Image(systemName: model.settings.aspect == "Free" ? "lock.open" : "lock")
                            Text(LocalizedStringKey(model.settings.aspect))
                            Text(verbatim: "· \(Int(model.outputRect.width)) × \(Int(model.outputRect.height))")
                        }
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8).padding(.vertical, 5)
                        .background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 5))
                        .offset(x: rect.minX, y: max(-26, rect.minY - 27))
                        .allowsHitTesting(false)
                    }
                    .frame(width: size.width, height: size.height)
                    .position(x: geometry.size.width / 2, y: geometry.size.height / 2 + 6)
                    .disabled(model.exporting)
                } else {
                    VStack(spacing: 16) {
                        Image(systemName: model.missing ? "exclamationmark.triangle" : "film.stack")
                            .font(.system(size: 42, weight: .ultraLight)).foregroundStyle(.secondary)
                        VStack(spacing: 7) {
                            Text(model.missing ? "Source video unavailable" : "Your next cut starts here")
                                .font(.title2.weight(.medium))
                            Text(model.missing ? "Locate the original video to restore your edits." : "Drop a video to trim, crop, and make it yours.")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                        Button { choose("video", locating: model.missing) } label: {
                            Label(model.missing ? "Locate video…" : "Import video…", systemImage: "plus")
                        }.buttonStyle(.borderedProminent).controlSize(.large)
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                if model.busy || model.preparingPreview {
                    ProgressView().controlSize(.small).padding(12).background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 9))
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing).padding(14)
                }
            }.clipped()
        }
    }
    private var transport: some View {
        HStack(spacing: 14) {
            Text(verbatim: EditFiles.timecode(model.playhead, fps: model.source?.fps ?? 30))
                .foregroundStyle(.primary)
            + Text(verbatim: " / " + EditFiles.timecode(model.source?.duration ?? 0, fps: model.source?.fps ?? 30)).foregroundStyle(.secondary)
            Spacer(minLength: 8)
            HStack(spacing: 19) {
                transportButton("backward.end.fill", "Go to trim start") { model.seek(model.settings.start) }
                transportButton("backward.frame.fill", "Previous frame") { model.frame(-1) }
                Button(action: model.togglePlayback) { Image(systemName: model.isPlaying ? "pause.fill" : "play.fill").font(.system(size: 18)) }
                    .buttonStyle(.plain).keyboardShortcut(.space, modifiers: [])
                    .accessibilityLabel(model.isPlaying ? Text("Pause") : Text("Play"))
                transportButton("forward.frame.fill", "Next frame") { model.frame(1) }
                Button { model.loops.toggle() } label: { Image(systemName: "repeat").foregroundStyle(model.loops ? Color.accentColor : .secondary) }
                    .buttonStyle(.plain).help("Loop playback")
            }.disabled(model.player == nil || model.preparingPreview || model.exporting)
            Spacer(minLength: 8)
            Image(systemName: "speaker.wave.2.fill").foregroundStyle(.secondary)
            EditLevelMeter(level: model.level).frame(width: 74, height: 16)
                .help("Live audio peak level")
        }
        .font(.system(size: 11, design: .monospaced))
        .padding(.horizontal, 16).frame(height: 44)
        .background(Color(nsColor: .controlBackgroundColor))
        .overlay(alignment: .top) { Divider() }
    }
    private func transportButton(_ symbol: String, _ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol) }.buttonStyle(.plain).foregroundStyle(.secondary)
            .help(LocalizedStringKey(title)).accessibilityLabel(Text(LocalizedStringKey(title)))
    }
    private var statusBar: some View {
        HStack(spacing: 6) {
            Button { showingTrim.toggle() } label: { Label("Duration", systemImage: "scissors") }
                .buttonStyle(.plain)
                .popover(isPresented: $showingTrim) {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Trim Range").font(.headline)
                        HStack {
                            Text("In (seconds)")
                            TextField("In (seconds)", value: setting(\.start), format: .number.precision(.fractionLength(3)))
                        }
                        HStack {
                            Text("Out (seconds)")
                            TextField("Out (seconds)", value: setting(\.end), format: .number.precision(.fractionLength(3)))
                        }
                    }.textFieldStyle(.roundedBorder).padding(18).frame(width: 280)
                }
                .disabled(model.source == nil || model.exporting)
            Text(verbatim: EditFiles.timecode(model.settings.duration, fps: model.source?.fps ?? 30))
            Text(verbatim: "·")
            Text(verbatim: "\(Int(model.outputRect.width)) × \(Int(model.outputRect.height))")
            if let source = model.source { Text(verbatim: "· \(source.fps.formatted(.number.precision(.fractionLength(0...2)))) fps") }
            Spacer()
            Image(systemName: "minus.magnifyingglass")
            Slider(value: Binding(get: { model.project.timelineZoom }, set: { model.setZoom(timeline: $0) }), in: 1...6)
                .frame(width: 92).accessibilityLabel(Text("Timeline zoom"))
            Image(systemName: "plus.magnifyingglass")
        }.font(.system(size: 10)).foregroundStyle(.secondary)
            .padding(.horizontal, 14).frame(height: 30).background(Color(nsColor: .windowBackgroundColor))
    }
    private var inspector: some View {
        VStack(spacing: 0) {
            HStack { Text("Properties & Adjustments").font(.headline); Spacer(); Image(systemName: "slider.horizontal.3").foregroundStyle(.secondary) }
                .padding(.horizontal, 16).frame(height: 42)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    inspectorSection("Video Speed") {
                        HStack {
                            Slider(value: setting(\.speed), in: 0.5...2, step: 0.05).accessibilityLabel(Text("Video Speed"))
                            Text(verbatim: "\(model.settings.speed.formatted(.number.precision(.fractionLength(0...2))))×")
                                .monospacedDigit().frame(width: 44, alignment: .trailing)
                        }
                        HStack(spacing: 5) {
                            ForEach([0.5, 1, 1.25, 1.5, 2], id: \.self) { value in
                                Button { model.update { $0.speed = value } } label: { Text(verbatim: "\(value.formatted())×").frame(maxWidth: .infinity) }
                                    .buttonStyle(EditCompactButtonStyle(selected: abs(model.settings.speed - value) < 0.001))
                            }
                        }.controlSize(.small)
                        Toggle("Preserve Pitch", isOn: setting(\.preservePitch)).toggleStyle(.checkbox)
                    }
                    inspectorSection("Volume & Audio") {
                        HStack {
                            Image(systemName: "speaker.wave.2").foregroundStyle(.secondary)
                            Slider(value: setting(\.gainDB), in: -60...12, step: 0.5).accessibilityLabel(Text("Audio gain"))
                            Text(verbatim: String(format: "%+.1f dB", model.settings.gainDB)).monospacedDigit().frame(width: 58, alignment: .trailing)
                        }
                        EditLevelMeter(level: model.level).frame(height: 7).padding(.bottom, 4)
                        Toggle("Mute Original Audio", isOn: setting(\.muteOriginal)).toggleStyle(.checkbox)
                    }
                    inspectorSection("Audio Track") {
                        if let audio = model.project.audio {
                            Label { Text(verbatim: audio.url.lastPathComponent).lineLimit(2).textSelection(.enabled) } icon: { Image(systemName: "waveform").foregroundStyle(.tint) }
                            if model.audioMissing { Text("Added audio is unavailable. Locate the file or remove it.").foregroundStyle(.orange) }
                            HStack {
                                Button("Replace Audio…") { choose("audio") }
                                Button(action: model.removeAudio) { Image(systemName: "xmark") }.help("Remove added audio")
                            }.controlSize(.small)
                            Toggle("Mix with original audio", isOn: setting(\.mixOriginal)).toggleStyle(.checkbox)
                            Text("Added audio starts at the beginning of the finished video and keeps its original speed.")
                                .font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                        } else {
                            Text("No added audio").foregroundStyle(.secondary)
                            Button("Add audio…") { choose("audio") }.controlSize(.small)
                        }
                    }
                    inspectorSection("SRT Subtitles") {
                        HStack {
                            Text(verbatim: model.project.subtitleName ?? AppLocalization.string(model.cues.isEmpty ? "No subtitles" : "Project subtitles", locale: locale))
                                .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                            Spacer(minLength: 4)
                            Button("Edit SRT") { srtDraft = model.project.srt; srtError = nil; editingSRT = true }.controlSize(.small)
                        }
                        HStack {
                            Button("Import SRT…") { choose("srt") }
                            if !model.project.srt.isEmpty { Button { model.removeSRT() } label: { Image(systemName: "xmark") }.help("Remove subtitles") }
                        }.controlSize(.small)
                        Toggle("Burn into Video", isOn: setting(\.burnSubtitles, rebuild: false)).toggleStyle(.checkbox)
                        HStack(spacing: 6) {
                            Picker("Font", selection: setting(\.subtitleFont, rebuild: false)) {
                                ForEach(["Helvetica Neue", "Arial", "PingFang SC", "Menlo"], id: \.self) { Text(verbatim: $0).tag($0) }
                            }.labelsHidden().frame(maxWidth: .infinity)
                            TextField("Size", value: setting(\.subtitleSize, rebuild: false), format: .number)
                                .textFieldStyle(.roundedBorder).frame(width: 36)
                                .onSubmit { model.update({ $0.subtitleSize = min(96, max(12, $0.subtitleSize)) }, rebuild: false) }
                            Picker("Alignment", selection: setting(\.subtitleAlignment, rebuild: false)) {
                            Image(systemName: "text.alignleft").tag("left")
                            Image(systemName: "text.aligncenter").tag("center")
                            Image(systemName: "text.alignright").tag("right")
                            }.pickerStyle(.segmented).labelsHidden().frame(width: 78)
                        }
                        Text(model.settings.burnSubtitles ? "Subtitles are permanently rendered into the picture." : "Subtitles are embedded as a switchable text track.")
                            .font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                    }
                }.padding(.horizontal, 16)
                .buttonStyle(EditCompactButtonStyle())
            }.disabled(model.source == nil || model.busy || model.exporting)
            Divider()
            VStack(alignment: .leading, spacing: 12) {
                outputDestination
                estimateCard
                Button(action: model.exportConfiguredOutput) {
                    Label("Export", systemImage: "square.and.arrow.up")
                        .frame(maxWidth: .infinity, minHeight: 34)
                }
                .buttonStyle(EditCompactButtonStyle(prominent: true))
                .disabled(!model.canExport || !model.outputNameIsValid)
                .keyboardShortcut(.return, modifiers: .command)
                .accessibilityLabel(Text("Export"))
            }.padding(14)
        }.background(Color(nsColor: .controlBackgroundColor))
    }
    private var outputDestination: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Output Destination").font(.system(size: 12, weight: .semibold))
            Text("Save to").foregroundStyle(.secondary)
            HStack(spacing: 8) {
                Text(verbatim: model.outputDirectory.path)
                    .font(.system(size: 10)).foregroundStyle(.secondary)
                    .lineLimit(2).truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .help(model.outputDirectory.path)
                Button("Browse…", action: model.chooseOutput)
                    .buttonStyle(EditCompactButtonStyle())
            }
            Text("Output filename").foregroundStyle(.secondary)
            TextField("Output filename", text: Binding(get: { model.outputName }, set: model.setOutputName))
                .textFieldStyle(.roundedBorder)
                .onSubmit(model.normalizeOutputName)
                .accessibilityLabel(Text("Output filename"))
            if !model.outputNameIsValid {
                Text("Enter a filename without slashes or colons.").font(.caption2).foregroundStyle(.orange)
            }
        }.font(.system(size: 11))
            .disabled(model.busy || model.exporting)
    }
    private var estimateCard: some View {
        VStack(alignment: .leading, spacing: 9) {
            if model.exporting {
                HStack { Text("Exporting video…"); Spacer(); Text(model.progress, format: .percent.precision(.fractionLength(0))).monospacedDigit() }
                ProgressView(value: model.progress)
                Button("Cancel", action: model.cancel).controlSize(.small)
            } else {
                HStack {
                    Text("Estimated Output").foregroundStyle(.secondary)
                    Spacer()
                    Text(verbatim: model.source == nil ? "—" : ByteCountFormatter.string(fromByteCount: model.estimatedBytes, countStyle: .file)).fontWeight(.semibold)
                }
                HStack(spacing: 4) {
                    Text("Reference limit").foregroundStyle(.secondary)
                    Text(verbatim: "\(model.settings.sizeLimitMB.formatted()) MB").foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    let fraction = Double(model.estimatedBytes) / max(1, model.settings.sizeLimitMB * 1_000_000)
                    Text(fraction, format: .percent.precision(.fractionLength(0)))
                        .foregroundStyle(fraction > 1 ? .orange : .green).monospacedDigit()
                }
                Text("Approximate size only. Export uses standard quality; this limit is a reference.")
                    .font(.caption2).foregroundStyle(.secondary)
                if let notice = model.notice { Text(notice).font(.caption2).foregroundStyle(.secondary) }
                if model.project.resultURL != nil { Button("Show in Finder", action: model.reveal).controlSize(.small) }
            }
        }.font(.system(size: 11)).padding(12)
            .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(.separator))
    }
    private var subtitleEditor: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Edit SRT").font(.title2.weight(.semibold))
            Text("Edits are saved in this project. The original subtitle file is kept.").foregroundStyle(.secondary)
            TextEditor(text: $srtDraft).font(.system(.body, design: .monospaced)).border(.separator)
            if let srtError { Text(srtError).foregroundStyle(.red) }
            HStack {
                Text("HH:MM:SS,mmm → HH:MM:SS,mmm").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Cancel", role: .cancel) { editingSRT = false }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    do { try model.saveSRT(srtDraft); editingSRT = false } catch { srtError = error.localizedDescription }
                }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            }
        }.padding(24).frame(width: 660, height: 480)
    }
    private func inspectorSection<Content: View>(_ title: LocalizedStringKey, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(title).font(.system(size: 12, weight: .semibold))
            content().font(.system(size: 11))
        }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 14)
            .overlay(alignment: .bottom) { Divider() }
    }
    private func setting<T>(_ path: WritableKeyPath<VideoEditSettings, T>, rebuild: Bool = true) -> Binding<T> {
        Binding(get: { model.settings[keyPath: path] }, set: { value in model.update({ $0[keyPath: path] = value }, rebuild: rebuild) })
    }
    private func choose(_ kind: String, locating: Bool = false) { importKind = kind; locatingSource = locating; importer = true }
    private func accept(_ url: URL) {
        if locatingSource { locatingSource = false; model.load(url, relocating: true) }
        else if model.source != nil { replacing = url }
        else { model.load(url) }
    }
}

private struct EditPlayerSurface: NSViewRepresentable {
    let player: AVPlayer?
    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView(); view.controlsStyle = .none; view.showsFullScreenToggleButton = false
        view.videoGravity = .resizeAspect; view.player = player
        return view
    }
    func updateNSView(_ view: AVPlayerView, context: Context) { if view.player !== player { view.player = player } }
    static func dismantleNSView(_ view: AVPlayerView, coordinator: ()) { view.player = nil }
}

struct EditLevelMeter: View {
    let level: Double
    var body: some View {
        GeometryReader { geometry in
            HStack(spacing: 2) {
                ForEach(0..<22) { index in
                    RoundedRectangle(cornerRadius: 0.5)
                        .fill(index < Int(max(0, min(1, level)) * 22) ? (index > 19 ? Color.red : index > 16 ? .yellow : .green) : Color.secondary.opacity(0.2))
                }
            }.frame(width: geometry.size.width, height: geometry.size.height)
        }.accessibilityLabel(Text("Audio level")).accessibilityValue(Text(level, format: .percent))
    }
}

/// Compact rectangular controls echo the editor layout while using the app's semantic colors.
private struct EditCompactButtonStyle: ButtonStyle {
    var prominent = false
    var selected = false
    @Environment(\.isEnabled) private var isEnabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 11, weight: prominent ? .semibold : .regular))
            .padding(.horizontal, 9).frame(minHeight: 23)
            .foregroundStyle(prominent ? Color.white : selected ? Color.accentColor : Color.primary)
            .background(prominent ? Color.accentColor : selected ? Color.accentColor.opacity(0.12) : Color.primary.opacity(configuration.isPressed ? 0.12 : 0.045), in: RoundedRectangle(cornerRadius: 5))
            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(prominent ? Color.clear : Color.primary.opacity(0.1)))
            .opacity(isEnabled ? 1 : 0.4)
    }
}
