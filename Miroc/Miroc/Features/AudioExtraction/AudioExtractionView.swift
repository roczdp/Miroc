import SwiftUI
import UniformTypeIdentifiers

struct AudioExtractionView: View {
    @ObservedObject var model: AudioExtractionModel
    @Environment(\.openSettings) private var openSettings
    @State private var importer = false
    @State private var locating = false
    @State private var replacing: URL?
    @State private var showingInfo = false
    @State private var dropTarget = false

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 16) {
                header
                waveformCard.frame(maxHeight: .infinity)
                processingCard
                tracksCard
                status
            }
            .padding(22)
            .frame(maxWidth: .infinity)
            Divider()
            inspector.frame(width: 294)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .overlay { if dropTarget { RoundedRectangle(cornerRadius: 10).strokeBorder(Color.accentColor, lineWidth: 3).padding(6).allowsHitTesting(false) } }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                HStack(spacing: 8) {
                    Button { locating = false; importer = true } label: { Label("Import", systemImage: "plus") }
                        .disabled(model.busy || model.exporting)
                    Button { openSettings() } label: { Label("Settings", systemImage: "gearshape") }
                        .accessibilityLabel(Text("Settings"))
                    Button { showingInfo.toggle() } label: { Label("Info", systemImage: "info.circle") }
                        .disabled(model.source == nil)
                        .accessibilityLabel(Text("Info"))
                        .popover(isPresented: $showingInfo, arrowEdge: .bottom) { sourceInfo }
                }
                .labelStyle(.titleAndIcon)
                .buttonStyle(ExtractionButtonStyle())
                .fixedSize()
            }
        }
        .fileImporter(isPresented: $importer, allowedContentTypes: [.movie, .audio], allowsMultipleSelection: false) { result in
            do { if let url = try result.get().first { accept(url) } }
            catch { model.error = error.localizedDescription }
        }
        .onDrop(of: [.fileURL], isTargeted: $dropTarget) { providers in
            guard !model.busy, !model.exporting, let provider = providers.first else { return false }
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                guard let url else { return }
                Task { @MainActor in locating = false; accept(url) }
            }
            return true
        }
        .confirmationDialog("Replace the source media?", isPresented: Binding(get: { replacing != nil }, set: { if !$0 { replacing = nil } }), titleVisibility: .visible) {
            Button("Replace media", role: .destructive) { if let url = replacing { model.load(url) }; replacing = nil }
            Button("Cancel", role: .cancel) { replacing = nil }
        } message: { Text("Importing another file resets the trim and audio processing settings. If importing fails, your current work is kept.") }
        .alert("Unable to complete", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("OK", role: .cancel) { model.error = nil }
        } message: { Text(model.error ?? "") }
        .alert("Replace existing output?", isPresented: Binding(get: { !model.replacementURLs.isEmpty }, set: { if !$0 { model.replacementURLs = [] } })) {
            Button("Replace", role: .destructive) { model.extract() }
            Button("Cancel", role: .cancel) { model.replacementURLs = [] }
        } message: {
            VStack(alignment: .leading, spacing: 8) {
                Text("The selected output files already exist. Extracting will replace them.")
                Text(verbatim: model.replacementURLs.map(\.lastPathComponent).joined(separator: "\n"))
            }
        }
    }

    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 5) {
                Text("Audio Waveform Trimmer").font(.system(size: 19, weight: .semibold))
                if let source = model.source {
                    HStack(spacing: 5) {
                        Text(verbatim: source.url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                        Text(verbatim: "· " + ExtractionFiles.timecode(source.duration))
                        Text("· \(source.tracks.count) audio tracks")
                    }
                    .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("Extract the sound. Keep every detail.").font(.callout).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            if model.source != nil {
                Text(model.settings.effectiveFormat == .copy ? "Stream copy" : "Re-encode")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(model.settings.effectiveFormat == .copy ? Color.green : Color.accentColor)
                    .padding(.horizontal, 9).padding(.vertical, 5)
                    .background((model.settings.effectiveFormat == .copy ? Color.green : Color.accentColor).opacity(0.09), in: Capsule())
            }
        }
    }

    private var waveformCard: some View {
        VStack(spacing: 0) {
            if model.source == nil || model.missing {
                VStack(spacing: 15) {
                    Image(systemName: model.missing ? "waveform.badge.exclamationmark" : "waveform")
                        .font(.system(size: 44, weight: .ultraLight)).foregroundStyle(.tint)
                    Text(model.missing ? "Source media is missing" : "Drop a video or audio file here").font(.headline)
                    Text(model.missing ? "Locate the original file to restore your saved extraction settings." : "Import media to view its waveform and select audio tracks.")
                        .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 370)
                    Button {
                        locating = model.missing; importer = true
                    } label: { Label(model.missing ? "Locate media…" : "Import media…", systemImage: "plus") }
                        .buttonStyle(ExtractionButtonStyle(prominent: true))
                        .disabled(model.busy)
                    if model.busy { ProgressView().controlSize(.small) }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .frame(minHeight: 225)
            } else {
                ExtractionWaveformView(model: model).frame(minHeight: 160)
                    .overlay {
                        if model.loadingWaveform {
                            HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Reading waveform…").font(.caption) }
                                .padding(12).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                        }
                    }
                trimSummary
            }
            Divider()
            transport
        }
        .background(Color(nsColor: .textBackgroundColor).opacity(0.55))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.12)))
    }

    private var trimSummary: some View {
        HStack(spacing: 10) {
            timeInput("In", value: model.settings.start) { value in model.update { $0.start = min(value, $0.end - 0.001) } }
            Spacer(minLength: 0)
            VStack(spacing: 2) {
                Text("Trimmed Duration").font(.system(size: 9)).foregroundStyle(.secondary)
                Text(verbatim: ExtractionFiles.timecode(model.settings.duration)).font(.system(size: 11, weight: .medium, design: .monospaced))
            }
            Spacer(minLength: 0)
            timeInput("Out", value: model.settings.end) { value in model.update { $0.end = value } }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(Color.primary.opacity(0.025))
        .disabled(model.busy || model.exporting)
    }

    private func timeInput(_ title: String, value: Double, change: @escaping (Double) -> Void) -> some View {
        HStack(spacing: 5) {
            Text(LocalizedStringKey(title)).font(.system(size: 10, weight: .semibold))
            TextField("Seconds", value: Binding(get: { value }, set: change), format: .number.precision(.fractionLength(3)))
                .font(.system(size: 10, design: .monospaced)).textFieldStyle(.plain).multilineTextAlignment(.trailing).frame(width: 69)
                .accessibilityLabel(Text(LocalizedStringKey(title)))
            Text("s").font(.system(size: 9)).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 7).padding(.vertical, 5)
        .background(Color.yellow.opacity(0.2), in: RoundedRectangle(cornerRadius: 5))
    }

    private var transport: some View {
        HStack(spacing: 9) {
            HStack(spacing: 2) {
                transportButton("Jump to In", symbol: "backward.end.fill") { model.seek(model.settings.start) }
                transportButton("Step backward", symbol: "backward.fill") { model.step(-1) }
                transportButton(model.isPlaying ? "Pause" : "Play", symbol: model.isPlaying ? "pause.fill" : "play.fill") { model.togglePlayback() }
                    .keyboardShortcut(.space, modifiers: [])
                    .disabled(model.preparingPreview || model.busy)
                transportButton("Step forward", symbol: "forward.fill") { model.step(1) }
                transportButton("Loop selection", symbol: "repeat", selected: model.project.loops) { model.toggleLoop() }
            }
            Spacer(minLength: 0)
            HStack(spacing: 3) {
                Text(verbatim: ExtractionFiles.timecode(model.playhead)).foregroundStyle(.primary)
                Text(verbatim: "/ " + ExtractionFiles.timecode(model.source?.duration ?? 0)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            HStack(spacing: 4) {
                transportButton("Zoom out", symbol: "minus") { model.setZoom(model.project.zoom / 1.5) }
                    .disabled(model.project.zoom <= 1)
                Slider(value: Binding(get: { model.project.zoom }, set: { model.setZoom($0) }), in: 1...16).frame(width: 48).controlSize(.mini)
                    .accessibilityLabel(Text("Waveform zoom"))
                transportButton("Zoom in", symbol: "plus") { model.setZoom(model.project.zoom * 1.5) }
                    .disabled(model.project.zoom >= 16)
            }
            Image(systemName: model.project.volume == 0 ? "speaker.slash" : "speaker.wave.2").foregroundStyle(.secondary)
            Slider(value: Binding(get: { model.project.volume }, set: { model.setVolume($0) }), in: 0...1).frame(width: 48).controlSize(.mini)
                .accessibilityLabel(Text("Monitor volume"))
            TimelineView(.periodic(from: .now, by: 1 / 20)) { _ in EditLevelMeter(level: model.level).frame(width: 44, height: 12) }
        }
        .font(.system(size: 11, design: .monospaced))
        .padding(.horizontal, 10).frame(height: 47)
        .disabled(model.source == nil || model.missing || model.exporting)
    }

    private func transportButton(_ title: String, symbol: String, selected: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).frame(width: 22, height: 25).contentShape(Rectangle()) }
            .buttonStyle(.plain)
            .foregroundStyle(selected ? Color.accentColor : Color.secondary)
            .background(selected ? Color.accentColor.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 5))
            .help(Text(LocalizedStringKey(title))).accessibilityLabel(Text(LocalizedStringKey(title)))
    }

    private var processingCard: some View {
        HStack(alignment: .top, spacing: 14) {
            fadeControl(incoming: true)
            Divider()
            fadeControl(incoming: false)
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                Toggle("Normalize Audio", isOn: setting(\.normalize)).font(.system(size: 11, weight: .medium))
                HStack(spacing: 4) {
                    Text("EBU R128").foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    TextField("LUFS", value: setting(\.targetLUFS), format: .number.precision(.fractionLength(0)))
                        .textFieldStyle(.plain).multilineTextAlignment(.trailing).frame(width: 28).disabled(!model.settings.normalize)
                    Text("LUFS").foregroundStyle(.secondary)
                }.font(.system(size: 10))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .toggleStyle(.checkbox)
        .padding(13).fixedSize(horizontal: false, vertical: true)
        .extractionCard()
        .disabled(model.source == nil || model.busy || model.exporting)
    }

    private func fadeControl(incoming: Bool) -> some View {
        let enabled = incoming ? setting(\.fadeIn) : setting(\.fadeOut)
        let duration = incoming ? setting(\.fadeInDuration) : setting(\.fadeOutDuration)
        let curve = incoming ? setting(\.fadeInCurve) : setting(\.fadeOutCurve)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 5) {
                Toggle(incoming ? "Fade In" : "Fade Out", isOn: enabled).font(.system(size: 11, weight: .medium))
                Spacer(minLength: 0)
                TextField("Seconds", value: duration, format: .number.precision(.fractionLength(1)))
                    .textFieldStyle(.plain).multilineTextAlignment(.trailing).frame(width: 27)
                    .padding(.horizontal, 4).padding(.vertical, 3).background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 4))
                    .disabled(!enabled.wrappedValue)
                    .accessibilityLabel(Text(incoming ? "Fade in duration" : "Fade out duration"))
                Text("s").foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                Image(systemName: incoming ? "waveform.path" : "waveform.path").foregroundStyle(.secondary)
                Slider(value: curve, in: 0.25...4).controlSize(.mini)
                    .disabled(!enabled.wrappedValue)
                    .accessibilityLabel(Text(incoming ? "Fade in curve" : "Fade out curve"))
                Text("Curve").foregroundStyle(.secondary)
            }.font(.system(size: 10))
        }
        .font(.system(size: 10)).frame(maxWidth: .infinity, alignment: .leading)
    }

    private var tracksCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Audio Track Selector").font(.system(size: 12, weight: .semibold))
                Spacer()
                Text("Select tracks to extract separately").font(.system(size: 10)).foregroundStyle(.tertiary)
            }
            if let source = model.source {
                ScrollView {
                    VStack(spacing: 5) {
                        ForEach(source.tracks) { track in
                            HStack(spacing: 9) {
                                Toggle("Select track", isOn: Binding(get: { model.project.selectedTrackIDs.contains(track.id) }, set: { _ in model.toggleTrack(track.id) }))
                                    .labelsHidden().toggleStyle(.checkbox)
                                    .accessibilityLabel(Text("Select track \(track.number)"))
                                Image(systemName: "waveform").font(.system(size: 14))
                                    .foregroundStyle(model.project.previewTrackID == track.id ? Color.accentColor : .secondary)
                                    .frame(width: 30, height: 26)
                                    .background(Color.accentColor.opacity(model.project.previewTrackID == track.id ? 0.1 : 0.035), in: RoundedRectangle(cornerRadius: 5))
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 4) {
                                        Text("Track \(track.number)").fontWeight(.medium)
                                        if !track.name.isEmpty { Text(verbatim: "· " + track.name).lineLimit(1) }
                                    }
                                    Text(verbatim: track.summary).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
                                }.frame(maxWidth: .infinity, alignment: .leading)
                                Button { model.selectPreviewTrack(track.id) } label: {
                                    Image(systemName: model.project.previewTrackID == track.id ? "speaker.wave.2.fill" : "speaker")
                                }
                                .buttonStyle(.plain).foregroundStyle(model.project.previewTrackID == track.id ? Color.accentColor : .secondary)
                                .help("Preview this track").accessibilityLabel(Text("Preview track \(track.number)"))
                            }
                            .font(.system(size: 11)).padding(.vertical, 3)
                        }
                    }
                }.frame(height: min(116, CGFloat(source.tracks.count) * 39))
            } else {
                Text("Audio tracks appear here after import.").font(.caption).foregroundStyle(.tertiary).frame(height: 54)
            }
            Divider()
            HStack {
                Text("\(model.selectedTracks.count) of \(model.source?.tracks.count ?? 0) tracks selected")
                Text(verbatim: "· " + ExtractionFiles.timecode(model.settings.duration))
            }.font(.system(size: 10)).foregroundStyle(.secondary)
        }
        .padding(14).extractionCard()
        .disabled(model.busy || model.exporting)
    }

    private var inspector: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Text("Extraction Settings").font(.system(size: 16, weight: .semibold))
                    VStack(alignment: .leading, spacing: 7) {
                        Text("Format").font(.system(size: 11, weight: .medium))
                        Picker("Format", selection: setting(\.format)) {
                            ForEach(ExtractionFormat.allCases) { format in Text(LocalizedStringKey(format.title)).tag(format) }
                        }.labelsHidden().pickerStyle(.menu).frame(maxWidth: .infinity)
                        Text(model.settings.effectiveFormat == .copy ? "Original audio. No re-encoding." : "Encode to the selected audio format.")
                            .font(.system(size: 10)).foregroundStyle(.secondary)
                        if model.settings.format == .copy && model.settings.processesAudio {
                            Label("Audio processing uses AAC encoding.", systemImage: "info.circle")
                                .font(.system(size: 10)).foregroundStyle(.tint).fixedSize(horizontal: false, vertical: true)
                        }
                        if model.settings.effectiveFormat == .copy && model.selectedTracks.contains(where: { $0.copyExtension == "mov" }) {
                            Text("This codec uses a MOV audio container for stream copy.").font(.system(size: 10)).foregroundStyle(.secondary)
                        }
                    }
                    Divider()
                    quality
                    Divider()
                    destination
                }
                .padding(20)
                .disabled(model.busy || model.exporting)
            }
            VStack(alignment: .leading, spacing: 15) {
                estimate
                if model.exporting {
                    VStack(spacing: 8) {
                        ProgressView(value: model.progress)
                        HStack {
                            Text("Extracting audio…").font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            Text(model.progress, format: .percent.precision(.fractionLength(0))).font(.caption.monospacedDigit())
                            Button("Cancel") { model.cancel() }.font(.caption).buttonStyle(.plain).foregroundStyle(.tint)
                        }
                    }
                } else {
                    Button { model.requestExtraction() } label: {
                        Label("Extract Audio", systemImage: "arrow.down.circle").font(.system(size: 12, weight: .semibold)).frame(maxWidth: .infinity).frame(height: 20)
                    }
                    .buttonStyle(ExtractionButtonStyle(prominent: true))
                    .disabled(!model.canExtract)
                }
            }
            .padding(20).padding(.top, 2)
        }
        .background(Color.primary.opacity(0.018))
    }

    private var quality: some View {
        let copy = model.settings.effectiveFormat == .copy
        let lossless = [.alac, .wav].contains(model.settings.effectiveFormat)
        return VStack(alignment: .leading, spacing: 13) {
            Text("Audio Quality").font(.system(size: 12, weight: .semibold))
            VStack(alignment: .leading, spacing: 5) {
                Text("Bitrate").font(.system(size: 11))
                if copy || lossless {
                    HStack {
                        Text(copy ? "Original (No conversion)" : "Lossless · 24-bit")
                        Spacer(); Image(systemName: "lock.fill").font(.system(size: 9))
                    }.font(.system(size: 11)).foregroundStyle(.tertiary).padding(7)
                        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 5))
                } else {
                    Picker("Bitrate", selection: setting(\.bitrate)) {
                        ForEach([64, 96, 128, 160, 192, 256, 320], id: \.self) { Text(verbatim: "\($0) kbps").tag($0) }
                    }.labelsHidden().frame(maxWidth: .infinity)
                }
            }
            VStack(alignment: .leading, spacing: 5) {
                Text("Sample Rate").font(.system(size: 11))
                Picker("Sample Rate", selection: copy ? .constant(0.0) : setting(\.sampleRate)) {
                    Text("Keep source").tag(0.0)
                    ForEach([22050.0, 44100, 48000, 88200, 96000, 192000], id: \.self) { Text(verbatim: "\(($0 / 1000).formatted()) kHz").tag($0) }
                }.labelsHidden().frame(maxWidth: .infinity).disabled(copy)
            }
            VStack(alignment: .leading, spacing: 5) {
                Text("Channels").font(.system(size: 11))
                Picker("Channels", selection: copy ? .constant(0) : setting(\.channels)) {
                    Text(copy ? "Keep source" : "Automatic (mono / stereo)").tag(0)
                    Text("Mono (1.0)").tag(1)
                    Text("Stereo (2.0)").tag(2)
                }.labelsHidden().frame(maxWidth: .infinity).disabled(copy)
            }
        }
    }

    private var destination: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Destination").font(.system(size: 12, weight: .semibold))
            VStack(alignment: .leading, spacing: 7) {
                Text("Save To").font(.system(size: 11))
                HStack(spacing: 6) {
                    if let directory = model.directory {
                        Text(verbatim: directory.path(percentEncoded: false)).lineLimit(2).truncationMode(.middle).help(directory.path)
                    } else { Text("Choose an output folder").foregroundStyle(.tertiary) }
                    Spacer(minLength: 0)
                    Button("Browse…") { model.chooseDirectory() }.buttonStyle(ExtractionButtonStyle())
                }.font(.system(size: 10))
            }
            VStack(alignment: .leading, spacing: 7) {
                Text("Output File Name").font(.system(size: 11))
                TextField("Output file name", text: Binding(get: { model.project.outputName }, set: { model.setOutputName($0) }))
                    .textFieldStyle(.plain).font(.system(size: 11))
                    .padding(8).background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 5))
                    .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color.primary.opacity(0.08)))
                if let directory = model.directory, let urls = try? ExtractionFiles.destinations(model.project, directory: directory) {
                    Text(verbatim: urls.map(\.lastPathComponent).joined(separator: "\n"))
                        .font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(3)
                }
                if !model.project.outputName.isEmpty && !ExtractionFiles.validName(model.project.outputName) {
                    Text("Enter a valid output filename.").font(.system(size: 10)).foregroundStyle(.red)
                }
            }
        }
    }

    private var estimate: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center) {
                Text("Estimated File Size").font(.system(size: 11, weight: .semibold))
                Spacer(minLength: 5)
                Text(verbatim: model.source == nil ? "—" : ByteCountFormatter.string(fromByteCount: model.estimatedBytes, countStyle: .file))
                    .font(.system(size: 10, weight: .semibold)).foregroundStyle(.white)
                    .padding(.horizontal, 7).padding(.vertical, 4).background(Color.green, in: Capsule())
            }
            Text(verbatim: model.outputSummary).font(.system(size: 10)).foregroundStyle(.secondary)
            if model.settings.effectiveFormat == .copy {
                Label("No Quality Loss", systemImage: "checkmark.seal").font(.system(size: 10)).foregroundStyle(.green)
            } else if [.alac, .wav].contains(model.settings.effectiveFormat) {
                Label("Lossless encoding", systemImage: "checkmark.seal").font(.system(size: 10)).foregroundStyle(.green)
            }
        }.padding(13).extractionCard()
    }

    private var status: some View {
        HStack(spacing: 6) {
            if model.busy || model.preparingPreview {
                ProgressView().controlSize(.mini)
                Text(model.busy ? "Reading media…" : "Preparing audio preview…")
            } else if let notice = model.notice {
                Image(systemName: "info.circle")
                Text(verbatim: notice).lineLimit(1)
                if !model.project.resultURLs.isEmpty { Button("Show in Finder") { model.reveal() }.buttonStyle(.plain).foregroundStyle(.tint) }
            } else {
                Image(systemName: "headphones")
                Text("Preview one track at a time. Extract selected tracks separately.")
            }
            Spacer(minLength: 0)
        }
        .font(.system(size: 10)).foregroundStyle(.secondary).frame(height: 14)
    }

    private var sourceInfo: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Source Information", systemImage: "info.circle").font(.headline)
            if let source = model.source {
                Text(verbatim: source.url.lastPathComponent).font(.callout).textSelection(.enabled)
                Text(verbatim: source.url.pathExtension.uppercased() + " · " + ExtractionFiles.timecode(source.duration) + " · " + ByteCountFormatter.string(fromByteCount: source.bytes, countStyle: .file))
                    .font(.caption).foregroundStyle(.secondary)
                Divider()
                ForEach(source.tracks) { track in
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Track \(track.number)").font(.caption.weight(.semibold))
                        Text(verbatim: track.summary).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }.padding(20).frame(width: 390)
    }

    private func setting<T>(_ path: WritableKeyPath<ExtractionSettings, T>) -> Binding<T> {
        Binding(get: { model.settings[keyPath: path] }, set: { value in model.update { $0[keyPath: path] = value } })
    }
    private func accept(_ url: URL) {
        if locating { locating = false; model.load(url, relocating: true) }
        else if model.source != nil { replacing = url }
        else { model.load(url) }
    }
}

struct ExtractionButtonStyle: ButtonStyle {
    var prominent = false
    @Environment(\.isEnabled) private var isEnabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 11))
            .padding(.horizontal, 10).padding(.vertical, prominent ? 6 : 5)
            .foregroundStyle(prominent ? Color.white : .primary)
            .background(prominent ? Color.accentColor.opacity(configuration.isPressed ? 0.75 : 1) : Color.primary.opacity(configuration.isPressed ? 0.1 : 0.04), in: RoundedRectangle(cornerRadius: 5))
            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(prominent ? Color.clear : Color.primary.opacity(0.12)))
            .opacity(isEnabled ? 1 : 0.4)
    }
}

private extension View {
    func extractionCard() -> some View {
        background(Color.primary.opacity(0.025), in: RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Color.primary.opacity(0.11)))
    }
}
