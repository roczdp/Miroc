import SwiftUI
import UniformTypeIdentifiers

struct SizeExportView: View {
    @ObservedObject var model: SizeExportModel
    @Environment(\.locale) private var locale
    @State private var importing = false
    @State private var replacing: URL?
    @State private var settingsOpen = false

    var body: some View {
        GeometryReader { geometry in
            HStack(alignment: .top, spacing: 0) {
                ScrollView {
                    controls.padding(24)
                }.frame(width: geometry.size.width * 0.57)
                Divider()
                ScrollView {
                    summary.padding(24)
                }.frame(maxWidth: .infinity)
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                HStack(spacing: 8) {
                    if let source = model.project.source {
                        Text(verbatim: source.url.lastPathComponent).font(.caption).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle).frame(maxWidth: 240)
                    }
                    Button { importing = true } label: { Label("Import", systemImage: "plus") }
                        .disabled(model.busy || model.exporting)
                    Button { settingsOpen = true } label: { Label("Settings", systemImage: "gearshape") }
                        .help("Settings").accessibilityLabel(Text("Settings"))
                }.labelStyle(.titleAndIcon).buttonStyle(SizeExportButtonStyle())
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.movie]) { result in
            do { accept(try result.get()) } catch { model.error = error.localizedDescription }
        }
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            guard !model.busy, !model.exporting, let provider = providers.first else { return false }
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                if let url { Task { @MainActor in accept(url) } }
            }
            return true
        }
        .confirmationDialog("Replace the source video?", isPresented: Binding(get: { replacing != nil }, set: { if !$0 { replacing = nil } }), titleVisibility: .visible) {
            Button("Replace video") { if let url = replacing { model.load(url) }; replacing = nil }
            Button("Cancel", role: .cancel) { replacing = nil }
        } message: { Text("Your export settings are kept. The source file is never modified.") }
        .alert("Unable to complete", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("OK", role: .cancel) { model.error = nil }
        } message: { Text(model.error ?? "") }
        .alert("Replace existing output?", isPresented: Binding(get: { model.replacementURL != nil }, set: { if !$0 { model.replacementURL = nil } }), presenting: model.replacementURL) { url in
            Button("Replace", role: .destructive) { model.replacementURL = nil; model.export(to: url) }
            Button("Cancel", role: .cancel) { model.replacementURL = nil }
        } message: { url in Text("The selected output file already exists. Exporting will replace it.") + Text(verbatim: "\n" + url.path) }
        .sheet(isPresented: $settingsOpen) {
            VStack(spacing: 0) {
                SettingsView()
                HStack { Spacer(); Button("Done") { settingsOpen = false }.keyboardShortcut(.defaultAction) }.padding(16)
            }.frame(width: 580, height: 590)
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 24) {
            Text("Target File Size Control & Encoding Strategy").font(.system(size: 17, weight: .semibold))
            VStack(alignment: .leading, spacing: 13) {
                heading("Target File Size Limit")
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    TextField("Target file size", value: setting(\.targetMB), format: .number.grouping(.never))
                        .font(.system(size: 30, weight: .semibold, design: .rounded))
                        .textFieldStyle(.plain).padding(.horizontal, 12).padding(.vertical, 4)
                        .frame(width: 112).background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 7))
                        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(.separator))
                        .accessibilityLabel(Text("Target file size in MB"))
                    Text(verbatim: "MB").font(.title3).foregroundStyle(.secondary)
                    Spacer()
                    Text("MAXIMUM SIZE").font(.system(size: 9, weight: .semibold)).tracking(1.2).foregroundStyle(.tertiary)
                }
                VStack(spacing: 5) {
                    Slider(value: setting(\.targetMB), in: 5...500, step: 1).accessibilityLabel(Text("Target file size in MB"))
                    HStack {
                        ForEach([5, 100, 200, 300, 400, 500], id: \.self) { size in
                            if size != 5 { Spacer(minLength: 0) }
                            Text(verbatim: "\(size) MB").font(.system(size: 10)).foregroundStyle(.secondary)
                        }
                    }
                }
                HStack(alignment: .top, spacing: 7) {
                    Image(systemName: "info.circle.fill").foregroundStyle(.tint)
                    Text("\(model.settings.safetyPercent.formatted())% safety margin · \((model.plan.effectiveBytes / 1_000_000).formatted(.number.precision(.fractionLength(1)))) MB effective target limit")
                        .foregroundStyle(.secondary)
                }.font(.system(size: 11))
            }
            VStack(alignment: .leading, spacing: 9) {
                heading("Encoding Strategy")
                HStack(spacing: 3) {
                    strategy("2-Pass High Accuracy", twoPass: true)
                    strategy("1-Pass Fast", twoPass: false)
                }.padding(3).background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 7))
                Text(model.settings.twoPass ? "Measures actual encoded size in pass 1, then corrects the bitrate in pass 2. Final size is verified." : "One encoding pass for a faster export. Final size is approximate.")
                    .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .leading, spacing: 9) {
                heading("Automatic Fallback Ladder")
                Text("When the video budget falls below 1.5 Mbps at 1080p30, apply the enabled steps in order:")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                card {
                    VStack(alignment: .leading, spacing: 12) {
                        fallback("Reduce Frame Rate (60 fps → 30 fps)", number: "1", path: \.reduceFPS)
                        fallback("Downscale Resolution (4K → 1080p → 720p)", number: "2", path: \.downscale)
                        fallback("Convert Codec (H.264 → HEVC / H.265)", number: "3", path: \.convertHEVC)
                        Divider()
                        HStack(alignment: .top, spacing: 7) {
                            Image(systemName: model.plan.changes.isEmpty ? "checkmark.circle" : "arrow.down.right.circle.fill")
                                .foregroundStyle(model.plan.changes.isEmpty ? Color.secondary : .accentColor)
                            VStack(alignment: .leading, spacing: 4) {
                                if model.plan.changes.isEmpty {
                                    Text("Current status: No fallback needed")
                                } else {
                                    ForEach(model.plan.changes, id: \.self) { Text(LocalizedStringKey($0)) }
                                }
                            }
                        }.font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                }
            }
            VStack(alignment: .leading, spacing: 13) {
                heading("Advanced Video & Audio Settings")
                HStack {
                    Text("Video Codec").foregroundStyle(.secondary).frame(width: 110, alignment: .leading)
                    Picker("Video Codec", selection: setting(\.codec)) {
                        Text(verbatim: "H.264 / AVC").tag("h264")
                        Text(verbatim: "HEVC / H.265").tag("hevc")
                    }.labelsHidden()
                }
                HStack {
                    Text("Audio Encoding").foregroundStyle(.secondary).frame(width: 110, alignment: .leading)
                    Picker("Audio Encoding", selection: setting(\.audioKbps)) {
                        ForEach([64, 96, 128, 192, 256], id: \.self) { Text(verbatim: "AAC · \($0) kbps").tag($0) }
                    }.labelsHidden().disabled(model.project.source?.channels == 0)
                }
                HStack {
                    Text("Safety Margin").foregroundStyle(.secondary).frame(width: 110, alignment: .leading)
                    Slider(value: setting(\.safetyPercent), in: 0...20, step: 1)
                    Text(verbatim: "\(Int(model.settings.safetyPercent))%")
                        .monospacedDigit().frame(width: 32, alignment: .trailing)
                }
                let audioBytes = Double(model.plan.audioBps) * (model.project.source?.duration ?? 0) / 8
                Text("Audio occupies ~\((audioBytes / 1_000_000).formatted(.number.precision(.fractionLength(1)))) MB (\((audioBytes / max(1, model.plan.effectiveBytes) * 100).formatted(.number.precision(.fractionLength(1))))% of effective budget)")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }.font(.system(size: 12))
        }.disabled(model.exporting || model.busy)
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Export Summary & Process").font(.system(size: 17, weight: .semibold)).padding(.bottom, 4)
            sourceCard
            budgetCard
            card {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 9) {
                        Text("Save To").foregroundStyle(.secondary).frame(width: 65, alignment: .leading)
                        Text(verbatim: model.outputDirectory.path).lineLimit(1).truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading).help(model.outputDirectory.path)
                        Button("Browse…", action: model.chooseOutput).buttonStyle(SizeExportButtonStyle())
                    }
                    HStack(spacing: 9) {
                        Text("File Name").foregroundStyle(.secondary).frame(width: 65, alignment: .leading)
                        TextField("Output filename", text: Binding(get: { model.outputName }, set: model.setOutputName))
                            .textFieldStyle(.plain).padding(6).background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 4))
                    }
                    if !model.outputNameIsValid { Text("Enter a filename without slashes or colons.").font(.caption).foregroundStyle(.orange) }
                }.font(.system(size: 12))
            }.disabled(model.exporting || model.busy)
            Divider().padding(.top, 4)
            process
        }
    }
    private var sourceCard: some View {
        card {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 14) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 7).fill(.quaternary.opacity(0.5))
                        if let image = model.thumbnail {
                            Image(decorative: image, scale: 1).resizable().scaledToFill()
                        } else {
                            Image(systemName: "film").font(.system(size: 28, weight: .light)).foregroundStyle(.tertiary)
                        }
                    }.frame(width: 128, height: 83).clipShape(RoundedRectangle(cornerRadius: 7))
                    VStack(spacing: 9) {
                        metric("Duration", value: model.project.source.map { EditFiles.timecode($0.duration) } ?? "—")
                        metric("Output", value: model.project.source == nil ? "—" : "\(model.plan.width) × \(model.plan.height) · \(model.plan.fps.formatted(.number.precision(.fractionLength(0...2)))) fps")
                        metric("Original Size", value: model.project.source.map { bytes($0.bytes) } ?? "—")
                    }.font(.system(size: 11))
                }
                if let source = model.project.source {
                    Text(verbatim: source.url.lastPathComponent).font(.system(size: 11)).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                    if model.missing { Label("Source unavailable. Import the video again to continue.", systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange) }
                } else {
                    HStack {
                        Text("Import a video to begin exporting.").font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button("Import") { importing = true }.buttonStyle(SizeExportButtonStyle())
                    }
                }
                if model.busy { ProgressView().controlSize(.small) }
            }
        }
    }
    private var budgetCard: some View {
        card {
            VStack(alignment: .leading, spacing: 13) {
                heading("Target Budget Analysis")
                metric("Estimated Video Bitrate", value: model.project.source == nil ? "—" : "\((model.plan.videoBps / 1000).formatted()) kbps", symbol: "film")
                metric("Estimated Audio Bitrate", value: model.project.source == nil ? "—" : "\(model.plan.audioBps / 1000) kbps", symbol: "speaker.wave.2")
                Divider()
                metric("Calculated Total Bitrate", value: model.project.source == nil ? "—" : "\((model.plan.totalBps / 1000).formatted()) kbps")
                metric("Expected File Size", value: model.project.source == nil ? "—" : bytes(Int64(model.plan.expectedBytes)))
                if model.project.source != nil {
                    HStack {
                        Spacer()
                        Label(model.plan.feasible ? "Within Target" : "Budget Too Small", systemImage: model.plan.feasible ? "checkmark" : "exclamationmark.triangle")
                            .font(.system(size: 10, weight: .medium))
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .foregroundStyle(model.plan.feasible ? Color.green : .orange)
                            .background((model.plan.feasible ? Color.green : .orange).opacity(0.12), in: Capsule())
                        Text("Estimate").font(.system(size: 10)).foregroundStyle(.secondary)
                    }
                    if !model.plan.feasible {
                        Text("The audio leaves too little space for video. Increase the target or lower the audio bitrate.").font(.caption).foregroundStyle(.orange)
                    } else if model.plan.qualityWarning {
                        Text("Video bitrate is low. Increase the target for better picture quality.").font(.caption).foregroundStyle(.orange)
                    }
                    Text(verbatim: model.plan.codec == "hevc" ? "HEVC / H.265 · MP4" : "H.264 / AVC · MP4").font(.caption).foregroundStyle(.secondary)
                }
            }.font(.system(size: 12))
        }
    }
    private var process: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack {
                Text(LocalizedStringKey(model.progress.phase)).fontWeight(.semibold)
                Spacer()
                Text(model.progress.fraction, format: .percent.precision(.fractionLength(0))).monospacedDigit()
            }.font(.system(size: 12))
            ProgressView(value: model.progress.fraction).tint(.accentColor)
            HStack {
                if model.exporting {
                    Text(verbatim: "\(model.progress.unitsPerSecond.formatted(.number.precision(.fractionLength(1)))) fps")
                    Spacer()
                    if let remaining = model.progress.remaining {
                        Text("\(Int(remaining)) s remaining in this pass")
                    }
                } else {
                    Text("Temporary files are removed after export or cancellation.")
                }
            }.font(.system(size: 10)).foregroundStyle(.secondary)
            if let notice = model.notice {
                Label { Text(LocalizedStringKey(notice)) } icon: { Image(systemName: "checkmark.circle") }
                    .font(.caption).foregroundStyle((model.project.resultBytes ?? 0) <= Int64(model.settings.targetMB * 1_000_000) ? .green : .orange)
                if let count = model.project.resultBytes {
                    HStack {
                        Text("Actual file size: \(bytes(count))").font(.caption).monospacedDigit()
                        Spacer()
                        Button("Show in Finder", action: model.reveal).buttonStyle(SizeExportButtonStyle())
                    }
                }
            }
            HStack {
                Button(action: model.cancel) { Label("Cancel Export", systemImage: "xmark") }
                    .disabled(!model.exporting)
                Spacer()
                Button(action: model.startExport) { Label("Start Export", systemImage: "square.and.arrow.up") }
                    .buttonStyle(SizeExportButtonStyle(prominent: true))
                    .disabled(!model.canExport).keyboardShortcut(.return, modifiers: .command)
            }.buttonStyle(SizeExportButtonStyle()).padding(.top, 8)
        }
    }
    private func metric(_ title: LocalizedStringKey, value: String, symbol: String? = nil) -> some View {
        HStack(spacing: 6) {
            if let symbol { Image(systemName: symbol).foregroundStyle(.secondary).frame(width: 14) }
            Text(title).foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Text(verbatim: value).fontWeight(.medium).monospacedDigit().lineLimit(1).minimumScaleFactor(0.8)
        }
    }
    private func heading(_ title: LocalizedStringKey) -> some View { Text(title).font(.system(size: 12, weight: .semibold)) }
    private func card<C: View>(@ViewBuilder content: () -> C) -> some View {
        content().frame(maxWidth: .infinity, alignment: .leading).padding(15)
            .background(Color.primary.opacity(0.025), in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.separator.opacity(0.8)))
    }
    private func strategy(_ title: LocalizedStringKey, twoPass: Bool) -> some View {
        Button { model.update { $0.twoPass = twoPass } } label: {
            Text(title).font(.system(size: 11, weight: .medium)).frame(maxWidth: .infinity).padding(.vertical, 7)
                .background(model.settings.twoPass == twoPass ? Color.primary.opacity(0.11) : .clear, in: RoundedRectangle(cornerRadius: 5))
        }.buttonStyle(.plain)
    }
    private func fallback(_ title: LocalizedStringKey, number: String, path: WritableKeyPath<SizeExportSettings, Bool>) -> some View {
        HStack(spacing: 8) {
            Text(verbatim: number).font(.system(size: 10, weight: .medium, design: .monospaced)).foregroundStyle(.tertiary)
            Toggle(title, isOn: setting(path)).toggleStyle(.checkbox).font(.system(size: 12))
        }
    }
    private func setting<T>(_ path: WritableKeyPath<SizeExportSettings, T>) -> Binding<T> {
        Binding(get: { model.settings[keyPath: path] }, set: { value in model.update { $0[keyPath: path] = value } })
    }
    private func bytes(_ value: Int64) -> String { "\((Double(value) / 1_000_000).formatted(.number.precision(.fractionLength(1)))) MB" }
    private func accept(_ url: URL) {
        guard !model.busy, !model.exporting else { return }
        if model.project.source != nil { replacing = url } else { model.load(url) }
    }
}

private struct SizeExportButtonStyle: ButtonStyle {
    var prominent = false
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 11, weight: prominent ? .semibold : .regular))
            .padding(.horizontal, 10).padding(.vertical, 6)
            .foregroundStyle(prominent ? Color.white : .primary)
            .background(prominent ? Color.accentColor : Color.primary.opacity(configuration.isPressed ? 0.12 : 0.055), in: RoundedRectangle(cornerRadius: 5))
            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(prominent ? .clear : Color.primary.opacity(0.1)))
            .opacity(enabled ? 1 : 0.4)
    }
}
