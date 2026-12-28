import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct AudiobookView: View {
    @ObservedObject var model: AudiobookModel
    @Environment(\.locale) private var locale
    @Environment(\.openWindow) private var openWindow
    @EnvironmentObject private var store: AudiobookProjectStore
    @State private var search = ""
    @State private var dragging: UUID?
    @State private var coverCandidate: URL?
    @State private var coverPreview: NSImage?
    @State private var showCoverPreview = false
    @State private var sourceSearch = ""
    @State private var confirmClearSources = false
    @State private var showNaming = false
    @State private var confirmExport = false
    @FocusState private var editingText: Bool

    var body: some View {
        VStack(spacing: 0) {
            header
            steps
            Divider()
            if model.showResult, let result = model.project.result { resultCard(result) }
            else {
                Group {
                    switch model.project.step {
                    case 2: chaptersStep
                    case 3: metadataStep
                    default: importStep
                    }
                }
                .disabled(model.busy)
                footer
            }
            if let phase = model.phase {
                HStack(spacing: 14) {
                    Text(LocalizedStringKey(phase)).font(.callout).frame(minWidth: 180, alignment: .leading)
                    ProgressView(value: model.progress)
                    Button("Cancel", action: model.cancel)
                }.padding(16).background(.bar)
            }
        }
        .background(.background)
        .onKeyPress(.space) {
            guard model.project.step == 2, !editingText else { return .ignored }
            model.togglePlayback(); return .handled
        }
        .onChange(of: model.project.step) { _, _ in model.pause() }
        .alert("Unable to complete", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("OK", role: .cancel) { model.error = nil }
        } message: { Text(model.error ?? "") }
        .alert("Replace existing audiobook?", isPresented: $confirmExport) {
            Button("Cancel", role: .cancel) { }
            Button("Replace", role: .destructive) { model.export() }
        } message: { Text("The existing output is replaced only after the new file passes validation.") }
        .alert("Clear all audio files?", isPresented: $confirmClearSources) {
            Button("Cancel", role: .cancel) { }
            Button("Clear all", role: .destructive) { model.remove(Set(model.project.sources.map(\.id))) }
        } message: { Text("Audio files and generated chapters will be removed from this project. Original files are kept. This action can be undone.") }
        .sheet(isPresented: $showNaming) { namingSheet }
        .sheet(isPresented: $showCoverPreview) { coverSheet }
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text("Audiobook Packager").font(.title2.weight(.semibold))
                TextField("Project name", text: $model.project.name).textFieldStyle(.plain).font(.callout).focused($editingText)
                    .onSubmit { model.changed() }
            }
            Spacer()
            Text("Saved automatically").font(.caption).foregroundStyle(.secondary)
            Button { store.flush() } label: { Label("Save project", systemImage: "square.and.arrow.down") }
        }.padding(.horizontal, 24).padding(.vertical, 16)
        .onChange(of: model.project.name) { _, _ in model.changed() }
    }
    private var steps: some View {
        HStack(spacing: 8) {
            step(1, "Import & Sort", enabled: true)
            Image(systemName: "chevron.right").foregroundStyle(.tertiary)
            step(2, "Chapters & Preview", enabled: !model.project.chapters.isEmpty)
            Image(systemName: "chevron.right").foregroundStyle(.tertiary)
            step(3, "Metadata & Package", enabled: !model.project.chapters.isEmpty)
        }.padding(.horizontal, 24).padding(.bottom, 16).disabled(model.busy)
    }
    private func step(_ number: Int, _ title: LocalizedStringKey, enabled: Bool) -> some View {
        Button { model.project.step = number; model.changed() } label: {
            HStack(spacing: 8) {
                Text("\(number)").font(.caption.weight(.bold)).frame(width: 23, height: 23)
                    .background(model.project.step == number ? Color.accentColor : Color.secondary.opacity(0.15), in: Circle())
                    .foregroundStyle(model.project.step == number ? .white : .primary)
                Text(title).font(.callout.weight(model.project.step == number ? .semibold : .regular))
            }.frame(maxWidth: .infinity, alignment: .leading).padding(9)
                .background(model.project.step == number ? Color.accentColor.opacity(0.10) : .clear, in: RoundedRectangle(cornerRadius: 10))
        }.buttonStyle(.plain).disabled(!enabled)
    }

    private var importStep: some View {
        VStack(spacing: 14) {
            if model.project.mixedFormats {
                notice("Mixed sample rates or channels. Export will automatically use a unified 48 kHz format.")
            }
            if !model.missingIDs.isEmpty {
                HStack {
                    notice("Some source files are unavailable. Locate the originals to continue.")
                    Button("Locate folder…") {
                        let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = false
                        panel.begin { response in if response == .OK, let url = panel.url { model.relocateFolder(url) } }
                    }
                }
            }
            if model.project.sources.isEmpty {
                VStack(spacing: 18) {
                    Image(systemName: "waveform.badge.plus").font(.system(size: 48, weight: .light)).foregroundStyle(.tint)
                    Text("Drop audio files or folders here").font(.title2.weight(.medium))
                    Text("Arrange your audio, review chapters, then package an .m4b audiobook.").foregroundStyle(.secondary)
                    HStack {
                        Button("Add audio…") { pickAudio(folder: false) }.buttonStyle(.borderedProminent)
                        Button("Add folder…") { pickAudio(folder: true) }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.accentColor.opacity(0.025), in: RoundedRectangle(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(.secondary.opacity(0.4), style: StrokeStyle(lineWidth: 1, dash: [7])))
            } else {
                VStack(spacing: 0) {
                    importToolbar
                    Divider()
                    HSplitView {
                        sourceTable.frame(minWidth: 480)
                        summary.frame(minWidth: 210, idealWidth: 240, maxWidth: 280)
                    }
                }
                .background(.quaternary.opacity(0.15), in: RoundedRectangle(cornerRadius: 12))
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(.separator.opacity(0.5)))
            }
        }
        .padding(24)
        .dropDestination(for: URL.self) { urls, _ in guard !model.busy else { return false }; model.importFiles(urls); return true }
    }
    private var filteredSources: [(offset: Int, element: AudiobookSource)] {
        model.project.sources.enumerated().filter { sourceSearch.isEmpty || $0.element.url.lastPathComponent.localizedStandardContains(sourceSearch) }
    }
    private var importToolbar: some View {
        VStack(spacing: 12) {
            HStack(spacing: 10) {
                Text("Files to merge").font(.headline)
                Text("\(model.project.sources.count) audio files · \(audiobookTime(model.project.duration))")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button { pickAudio(folder: false) } label: { Label("Add audio…", systemImage: "plus") }
                Button { pickAudio(folder: true) } label: { Label("Add folder…", systemImage: "folder.badge.plus") }
            }
            HStack(spacing: 12) {
                Toggle("Natural sort", isOn: Binding(get: { model.project.naturalSort }, set: { model.setNaturalSort($0) }))
                    .toggleStyle(.switch).fixedSize().help(Text("Sort numbered filenames as 01, 02, …, 10."))
                Button("Remove duplicates", action: model.removeDuplicates)
                    .disabled(model.duplicateIDs.isEmpty)
                    .help(Text("Identical files are skipped automatically during import."))
                Button("Clear all") { confirmClearSources = true }
                Spacer(minLength: 0)
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Search files", text: $sourceSearch).textFieldStyle(.plain).focused($editingText)
                    if !sourceSearch.isEmpty {
                        Button { sourceSearch = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                            .buttonStyle(.plain).help(Text("Clear search"))
                    }
                }
                .padding(.horizontal, 8).padding(.vertical, 5)
                .background(.background, in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(.separator.opacity(0.5)))
                .frame(minWidth: 120, idealWidth: 190, maxWidth: 240)
                Menu {
                    ForEach(AudiobookSourceSort.allCases, id: \.self) { order in
                        Button { model.setSourceSort(order) } label: {
                            if model.project.sourceSort == order || (order == .fileName && model.project.sourceSort == nil && model.project.naturalSort) {
                                Label(LocalizedStringKey(order.title), systemImage: "checkmark")
                            } else { Text(LocalizedStringKey(order.title)) }
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.up.arrow.down")
                        Text("Sort by: \(AppLocalization.string(sourceSortTitle, locale: locale))")
                    }
                }.fixedSize()
            }.controlSize(.small)
        }.padding(12)
    }
    private var sourceSortTitle: String {
        model.project.sourceSort?.title ?? (model.project.naturalSort ? "File name" : "Manual order")
    }
    private var sourceTable: some View {
        VStack(spacing: 0) {
            GeometryReader { geometry in
                ScrollView(.horizontal) {
                    VStack(spacing: 0) {
                        sourceTableHeader
                        Divider()
                        if filteredSources.isEmpty {
                            ContentUnavailableView.search(text: sourceSearch).frame(maxWidth: .infinity, maxHeight: .infinity)
                        } else {
                            ScrollView {
                                LazyVStack(spacing: 0) {
                                    ForEach(filteredSources, id: \.element.id) { index, source in
                                        sourceRow(source, index: index)
                                        Divider()
                                    }
                                }
                            }
                        }
                    }.frame(width: max(780, geometry.size.width), height: geometry.size.height)
                }
            }
            Divider()
            Label("Drop more files or folders to append", systemImage: "square.and.arrow.down")
                .font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(12)
        }
    }
    private var sourceTableHeader: some View {
        HStack(spacing: 10) {
            Color.clear.frame(width: 14, height: 1)
            Text("#").frame(width: 28, alignment: .trailing)
            Text("Name").frame(maxWidth: .infinity, alignment: .leading)
            Text("Duration").frame(width: 62, alignment: .trailing)
            Text("Audio type").frame(width: 150, alignment: .leading)
            Text("Size").frame(width: 70, alignment: .trailing)
            Text("Status").frame(width: 108, alignment: .leading)
            Color.clear.frame(width: 18, height: 1)
        }
        .font(.caption.weight(.medium)).foregroundStyle(.secondary)
        .padding(.horizontal, 12).padding(.vertical, 9).background(.quaternary.opacity(0.25))
    }
    private func sourceRow(_ source: AudiobookSource, index: Int) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "line.3.horizontal").foregroundStyle(.tertiary).frame(width: 14)
                .help(Text("Drag to reorder"))
                .onDrag { dragging = source.id; return NSItemProvider(object: source.id.uuidString as NSString) }
            Text("\(index + 1)").monospacedDigit().font(.caption).foregroundStyle(.secondary).frame(width: 28, alignment: .trailing)
            HStack(spacing: 8) {
                Image(systemName: "doc.waveform").foregroundStyle(.secondary)
                Text(verbatim: source.url.lastPathComponent).lineLimit(1).truncationMode(.middle)
            }.frame(maxWidth: .infinity, alignment: .leading).help(source.url.path)
            Text(audiobookTime(source.duration)).font(.caption.monospacedDigit()).frame(width: 62, alignment: .trailing)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: sourceType(source)).lineLimit(1)
                HStack(spacing: 4) {
                    if let bitrate = source.bitrate { Text("\(max(1, Int((Double(bitrate) / 1000).rounded()))) kbps") }
                    Text("\(source.channels) ch")
                }.foregroundStyle(.secondary)
            }.font(.caption).frame(width: 150, alignment: .leading)
            Text(ByteCountFormatter.string(fromByteCount: source.size, countStyle: .file))
                .font(.caption.monospacedDigit()).lineLimit(1).frame(width: 70, alignment: .trailing)
            sourceStatus(source).frame(width: 108, alignment: .leading)
            Button { model.remove([source.id]) } label: { Image(systemName: "xmark").font(.caption).frame(width: 18) }
                .buttonStyle(.borderless).help(Text("Remove from project"))
        }
        .padding(.horizontal, 12).padding(.vertical, 11).contentShape(Rectangle())
        .onDrop(of: [.text], isTargeted: nil) { providers in
            guard sourceSearch.isEmpty, let dragging, let provider = providers.first, provider.canLoadObject(ofClass: NSString.self) else { return false }
            provider.loadObject(ofClass: NSString.self) { value, _ in
                guard let value = value as? String, value == dragging.uuidString else { return }
                Task { @MainActor in model.move(dragging, before: source.id); self.dragging = nil }
            }
            return true
        }
    }
    private func sourceType(_ source: AudiobookSource) -> String {
        let rate = (source.sampleRate / 1000).formatted(.number.precision(.fractionLength(0...1)))
        return "\(rate) kHz · \(source.codec ?? source.url.pathExtension.uppercased())"
    }
    @ViewBuilder private func sourceStatus(_ source: AudiobookSource) -> some View {
        if model.missingIDs.contains(source.id) {
            Button("Locate…") { locate(source.id) }.controlSize(.small)
        } else if let issue = source.issue {
            badge("Damaged", color: .red).help(issue)
        } else if source.isSilent { badge("Silent", color: .orange) }
        else if source.duration < 2 { badge("Very short", color: .orange) }
        else if source.sampleRate != model.project.sources.first(where: \.isValid)?.sampleRate || source.channels != model.project.sources.first(where: \.isValid)?.channels {
            badge("Format mismatch", color: .orange)
        } else if !source.analyzed { badge("Pending check", color: .secondary) }
        else { badge("Verified", color: .green) }
    }
    private var summary: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Import summary").font(.headline)
            stat("Audio files", "\(model.project.sources.count)")
            stat("Total duration", audiobookTime(model.project.duration))
            stat("Source size", ByteCountFormatter.string(fromByteCount: model.project.sources.reduce(0) { $0 + $1.size }, countStyle: .file))
            stat("Formats", Set(model.project.sources.map { $0.url.pathExtension.uppercased() }).sorted().joined(separator: ", "))
            Divider()
            stat("Damaged", "\(model.project.sources.filter { !$0.isValid }.count)")
            stat("Silent", "\(model.project.sources.filter(\.isSilent).count)")
            stat("Very short", "\(model.project.sources.filter { $0.duration < 2 }.count)")
            if model.project.sources.contains(where: { !$0.isValid }) {
                Button("Remove damaged files") { model.remove(Set(model.project.sources.filter { !$0.isValid }.map(\.id))) }
            }
            if model.project.sources.contains(where: \.isSilent) {
                Button("Remove silent files") { model.remove(Set(model.project.sources.filter(\.isSilent).map(\.id))) }
            }
            if model.project.sources.contains(where: { $0.isValid && !$0.isSilent && $0.duration < 2 }) {
                Button("Remove very short files") { model.remove(Set(model.project.sources.filter { $0.isValid && !$0.isSilent && $0.duration < 2 }.map(\.id))) }
            }
            Text("Removing a row keeps the original file. Reordering audio resets generated chapters.").font(.caption).foregroundStyle(.secondary)
            Spacer()
        }.padding(18).frame(maxHeight: .infinity, alignment: .top)
    }

    private var chaptersStep: some View {
        HSplitView {
            VStack(spacing: 0) {
                HStack { Text("Chapters (\(model.project.chapters.count))").font(.headline); Spacer() }.padding(.bottom, 8)
                TextField("Search chapters", text: $search).textFieldStyle(.roundedBorder).focused($editingText)
                List(selection: Binding(get: { model.selectedChapter }, set: { if let id = $0 { model.select(id) } })) {
                    ForEach(model.project.chapters.filter { search.isEmpty || $0.title.localizedStandardContains(search) }) { chapter in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: chapter.title).lineLimit(2)
                            Text(audiobookTime(chapter.start)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }.padding(.vertical, 5).tag(chapter.id)
                    }
                }.listStyle(.inset).padding(.horizontal, -8)
                Button("Automatic naming rules…") { model.namingPreview = model.project.chapters.map { AudiobookFiles.cleanTitle($0.title) }; showNaming = true }
                    .frame(maxWidth: .infinity)
                HStack {
                    Button("Merge next", action: model.merge).disabled((model.selectedIndex ?? Int.max) >= model.project.chapters.count - 1)
                    Button("Split at cursor", action: model.split)
                }.controlSize(.small).padding(.top, 8)
            }.padding(16).frame(minWidth: 260, idealWidth: 300, maxWidth: 380)
            VStack(alignment: .leading, spacing: 16) {
                if let index = model.selectedIndex {
                    TextField("Chapter title", text: $model.project.chapters[index].title).textFieldStyle(.roundedBorder).font(.headline).focused($editingText)
                        .onChange(of: model.project.chapters[index].title) { _, _ in model.changed() }
                    HStack {
                        Text("\(audiobookTime(model.visibleStart)) — \(audiobookTime(model.visibleEnd))").monospacedDigit()
                        Spacer()
                        Button { model.zoom(2) } label: { Image(systemName: "minus.magnifyingglass") }
                        Button { model.zoom(0.5) } label: { Image(systemName: "plus.magnifyingglass") }
                    }.font(.caption).foregroundStyle(.secondary)
                    AudiobookWaveform(model: model).frame(minHeight: 190, maxHeight: .infinity)
                    HStack(spacing: 16) {
                        Button { model.seek(max(0, model.playhead - 5)) } label: { Image(systemName: "gobackward.5") }
                        Button(action: model.togglePlayback) { Image(systemName: model.isPlaying ? "pause.fill" : "play.fill").frame(width: 24) }
                            .buttonStyle(.borderedProminent)
                        Button { model.seek(min(model.project.duration, model.playhead + 5)) } label: { Image(systemName: "goforward.5") }
                        Text(audiobookTime(model.playhead)).font(.callout.monospacedDigit())
                        Spacer()
                        Button(action: model.addMarker) { Label("Add bookmark", systemImage: "bookmark") }
                    }
                    GroupBox("Chapter boundaries") {
                        VStack(alignment: .leading, spacing: 10) {
                            boundaryControl("Start", value: model.project.chapters[index].start, end: false, disabled: index == 0)
                            boundaryControl("End", value: model.selectedEnd, end: true, disabled: index == model.project.chapters.count - 1)
                            Text("Moving boundaries changes chapter divisions and keeps all audio continuous.").font(.caption).foregroundStyle(.secondary)
                        }.padding(8)
                    }
                    if !model.project.markers.isEmpty {
                        ScrollView(.horizontal) {
                            HStack {
                                ForEach(model.project.markers) { marker in
                                    Menu {
                                        Button("Go to bookmark") { model.seek(marker.time) }
                                        Button("Convert to chapter") { model.convertMarker(marker.id) }
                                        Button("Remove", role: .destructive) { model.checkpoint(); model.project.markers.removeAll { $0.id == marker.id }; model.changed() }
                                    } label: { Label(audiobookTime(marker.time), systemImage: "bookmark.fill") }
                                }
                            }
                        }.controlSize(.small)
                    }
                } else { ContentUnavailableView("Select a chapter", systemImage: "waveform") }
            }.padding(20).frame(minWidth: 560)
        }.padding(12)
    }
    private func boundaryControl(_ title: LocalizedStringKey, value: Double, end: Bool, disabled: Bool) -> some View {
        HStack {
            Text(title).frame(width: 45, alignment: .leading)
            TextField("Seconds", value: Binding(get: { value }, set: { model.boundary($0, end: end) }), format: .number.precision(.fractionLength(2)))
                .textFieldStyle(.roundedBorder).frame(width: 100).focused($editingText).disabled(disabled)
            Text(audiobookTime(value)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            Spacer()
            Button("−0.1 s") { model.checkpoint(); model.boundary(value - 0.1, end: end) }.disabled(disabled)
            Button("+0.1 s") { model.checkpoint(); model.boundary(value + 0.1, end: end) }.disabled(disabled)
        }.font(.callout)
    }

    private var metadataStep: some View {
        GeometryReader { geometry in
            let columnWidth = (geometry.size.width - 68) / 2
            ScrollView {
                HStack(alignment: .top, spacing: 20) {
                    VStack(alignment: .leading, spacing: 14) {
                        Text("Cover & book information").font(.headline)
                        metadataPanel {
                            HStack(alignment: .top, spacing: 18) {
                                coverArtwork.frame(width: min(220, max(145, (columnWidth - 50) * 0.40)))
                                bookInformation.frame(maxWidth: .infinity)
                            }
                            Spacer(minLength: 0)
                        }.frame(maxHeight: .infinity)
                    }.frame(width: columnWidth)
                    VStack(alignment: .leading, spacing: 14) {
                        Text("Export & encoding settings").font(.headline)
                        encodingSettings
                        outputSettings
                        packagingSummary
                    }.frame(width: columnWidth)
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(minHeight: max(0, geometry.size.height - 48), alignment: .top)
                .padding(24)
            }
        }
        .onChange(of: model.project.metadata) { _, _ in model.changed() }
        .onChange(of: model.project.preset) { _, _ in model.changed() }
        .onChange(of: model.project.normalize) { _, _ in model.changed() }
        .onChange(of: model.project.metadataOnly) { _, _ in model.changed() }
        .onChange(of: model.project.outputName) { _, _ in model.changed() }
    }
    private func metadataPanel<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12, content: content)
            .padding(16).frame(maxWidth: .infinity, alignment: .topLeading)
            .background(.quaternary.opacity(0.15), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(.separator.opacity(0.5)))
    }
    private var coverArtwork: some View {
        VStack(alignment: .center, spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10).fill(.quaternary.opacity(0.3))
                if let url = model.coverURL, let image = NSImage(contentsOf: url) {
                    Image(nsImage: image).resizable().scaledToFill().id(model.project.modifiedAt)
                } else {
                    VStack(spacing: 10) {
                        Image(systemName: "photo.badge.plus").font(.largeTitle).foregroundStyle(.secondary)
                        Text("Drop a JPG or PNG cover").font(.callout).multilineTextAlignment(.center)
                        Text("Square artwork recommended").font(.caption).foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }.padding(12)
                }
            }
            .aspectRatio(1, contentMode: .fit).clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.secondary.opacity(0.3), style: StrokeStyle(lineWidth: 1, dash: model.coverURL == nil ? [6] : [])))
            .dropDestination(for: URL.self) { urls, _ in guard let url = urls.first else { return false }; previewCover(url); return true }
            Button(action: pickCover) { Text(LocalizedStringKey(model.coverURL == nil ? "Choose cover…" : "Replace cover…")) }
            Text("Non-square artwork is center-cropped after preview. A copy is saved with this project.")
                .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
    }
    private var bookInformation: some View {
        VStack(alignment: .leading, spacing: 13) {
            metadataField("Book title", text: $model.project.metadata.title)
            metadataField("Author", text: $model.project.metadata.author)
            metadataField("Narrator", text: $model.project.metadata.narrator)
            metadataField("Year", text: $model.project.metadata.year)
            VStack(alignment: .leading, spacing: 6) {
                Text("Description").font(.caption).foregroundStyle(.secondary)
                TextEditor(text: $model.project.metadata.summary).font(.body)
                    .scrollContentBackground(.hidden).padding(4).frame(minHeight: 150)
                    .focused($editingText)
                    .background(.background, in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(.separator.opacity(0.7)))
            }
        }
    }
    private var encodingSettings: some View {
        metadataPanel {
            Text("Audio encoding presets").font(.headline)
            Picker("AAC preset", selection: $model.project.preset) {
                Text("Voice").tag(AudiobookPreset.compact)
                Text("Standard").tag(AudiobookPreset.standard)
                Text("Drama").tag(AudiobookPreset.drama)
            }.pickerStyle(.segmented).labelsHidden().frame(maxWidth: .infinity)
            settingsRow("Encoding") {
                Text(LocalizedStringKey(model.project.preset.title)).font(.callout)
            }
            settingsRow("Sample rate") { Text("48 kHz · AAC-LC").font(.callout) }
            if model.project.preset.channels == 1, model.project.sources.contains(where: { $0.channels > 1 }) {
                Text("Stereo sources will be mixed down to mono.").font(.caption).foregroundStyle(.orange)
            }
            Toggle("Normalize loudness", isOn: $model.project.normalize).toggleStyle(.switch).controlSize(.small)
            if model.project.normalize {
                Text("Integrated loudness: −18 LUFS mono / −16 LUFS stereo; −1 dBFS sample-peak ceiling.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if model.project.mixedFormats {
                Text("Mixed sources are automatically resampled to the selected output format.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
    private var outputSettings: some View {
        metadataPanel {
            Text("Output file settings").font(.headline)
            settingsRow("Format") { Text(".m4b · Apple Books").font(.callout) }
            settingsRow("File name") {
                TextField("File name", text: $model.project.outputName).textFieldStyle(.roundedBorder).focused($editingText)
            }
            settingsRow("Export folder") {
                HStack(spacing: 8) {
                    Text(model.project.outputDirectory?.path ?? AppLocalization.string("Choose an export folder", locale: locale))
                        .font(.callout).lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(model.project.outputDirectory == nil ? .secondary : .primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 8).padding(.vertical, 5)
                        .background(.background, in: RoundedRectangle(cornerRadius: 5))
                        .overlay(RoundedRectangle(cornerRadius: 5).stroke(.separator.opacity(0.5)))
                        .help(model.project.outputDirectory?.path ?? AppLocalization.string("Choose an export folder", locale: locale))
                    Button("Choose…", action: pickOutput)
                }
            }
            Divider()
            Toggle("Update metadata only (no re-encoding)", isOn: $model.project.metadataOnly)
                .toggleStyle(.checkbox).disabled(!model.project.canUpdateMetadata)
            if !model.project.canUpdateMetadata {
                Text("Available after a successful export when audio, chapters and encoding settings are unchanged.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if model.project.result != nil { Button("Show last export") { model.showResult = true } }
        }
    }
    private var packagingSummary: some View {
        metadataPanel {
            Text("Final summary").font(.headline)
            settingsRow("Chapters") { Text("\(model.project.chapters.count)").monospacedDigit() }
            settingsRow("Total duration") { Text(audiobookTime(model.project.duration)).monospacedDigit() }
            settingsRow("Estimated size") { Text(estimatedOutputSize).monospacedDigit() }
        }
    }
    private var estimatedOutputSize: String {
        let size = model.project.metadataOnly ? model.project.result?.size
            : Int64(model.project.duration * Double(model.project.preset.bitrate) / 8)
        return ByteCountFormatter.string(fromByteCount: size ?? 0, countStyle: .file)
    }
    private func settingsRow<Content: View>(_ title: LocalizedStringKey, @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(title).font(.callout).foregroundStyle(.secondary).frame(width: 88, alignment: .leading)
            content().frame(maxWidth: .infinity, alignment: .leading)
        }
    }
    private func metadataField(_ label: LocalizedStringKey, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            TextField(label, text: text).textFieldStyle(.roundedBorder).focused($editingText)
        }
    }
    private var footer: some View {
        HStack {
            if model.project.step == 3 {
                Text("\(model.project.chapters.count) chapters · \(audiobookTime(model.project.duration)) · ≈ \(estimatedOutputSize)")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text("\(model.project.sources.count) audio files · \(audiobookTime(model.project.duration))").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if model.project.step == 3 {
                Button { model.project.step = 2; model.changed() } label: { Label("Back to chapters", systemImage: "chevron.left") }
            } else if model.project.step > 1 {
                Button("Back") { model.project.step -= 1; model.changed() }
            }
            if model.project.step == 1 {
                Button("Next: Chapters", action: model.prepareChapters).buttonStyle(.borderedProminent).disabled(!model.canContinue)
            } else if model.project.step == 2 {
                Button("Next: Metadata & Package") {
                    if model.project.metadata.title.isEmpty { model.project.metadata.title = model.project.name }
                    model.project.step = 3; model.changed()
                }.buttonStyle(.borderedProminent).disabled(!model.canContinue)
            } else {
                Button(action: startExport) { Label("Start packaging to .m4b", systemImage: "checkmark.circle") }.buttonStyle(.borderedProminent)
                    .disabled(!model.canPackage || model.project.metadata.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.project.outputDirectory == nil)
            }
        }.padding(16).background(.bar).disabled(model.busy)
    }
    private func resultCard(_ result: AudiobookResult) -> some View {
        VStack(spacing: 22) {
            Spacer()
            Image(systemName: "checkmark.circle.fill").font(.system(size: 60)).foregroundStyle(.green)
            Text("Your audiobook is ready").font(.title.weight(.semibold))
            Text(verbatim: result.url.lastPathComponent).font(.headline)
            Text("\(ByteCountFormatter.string(fromByteCount: result.size, countStyle: .file)) · \(result.chapterCount) chapters · \(audiobookTime(result.duration))").foregroundStyle(.secondary)
            HStack {
                Button("Open in Books") {
                    let url = AudiobookFiles.resolve(result.url, bookmark: result.bookmark)
                    let access = url.startAccessingSecurityScopedResource(); defer { if access { url.stopAccessingSecurityScopedResource() } }
                    guard let books = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.iBooksX") else { model.error = "Apple Books is unavailable."; return }
                    NSWorkspace.shared.open([url], withApplicationAt: books, configuration: .init()) { _, error in
                        if let error { Task { @MainActor in model.error = error.localizedDescription } }
                    }
                }.buttonStyle(.borderedProminent)
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([result.url]) }
            }
            HStack {
                Button("Continue editing") { model.showResult = false }
                Button("Package another book") {
                    do {
                        let project = try store.create(name: AppLocalization.string("Untitled audiobook project", locale: locale))
                        openWindow(id: "audiobook-project", value: project.id)
                    } catch { model.error = error.localizedDescription }
                }
            }
            Spacer()
        }.frame(maxWidth: .infinity, maxHeight: .infinity).padding(24)
    }

    private var namingSheet: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Chapter naming preview").font(.title2.weight(.semibold))
            Text("Preview: remove leading numbers and replace underscores. You can edit each title before applying.").foregroundStyle(.secondary)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(model.namingPreview.indices, id: \.self) { index in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: model.project.chapters[index].title).font(.caption).foregroundStyle(.secondary)
                            TextField("Chapter title", text: $model.namingPreview[index]).textFieldStyle(.roundedBorder)
                        }
                    }
                }
            }
            HStack { Spacer(); Button("Cancel") { showNaming = false }; Button("Apply") { model.applyNames(); showNaming = false }.buttonStyle(.borderedProminent) }
        }.padding(24).frame(width: 620, height: 500)
    }
    private var coverSheet: some View {
        VStack(spacing: 18) {
            Text("Cover crop preview").font(.title2.weight(.semibold))
            if let image = coverPreview {
                Image(nsImage: image).resizable().scaledToFill().frame(width: 320, height: 320).clipped().clipShape(RoundedRectangle(cornerRadius: 12))
            }
            Text("The centered square will be saved as the cover.").foregroundStyle(.secondary)
            HStack { Button("Cancel") { showCoverPreview = false }; Button("Use cover") { if let coverCandidate { model.importCover(coverCandidate) }; showCoverPreview = false }.buttonStyle(.borderedProminent) }
        }.padding(24).frame(width: 460)
    }
    private func notice(_ text: LocalizedStringKey) -> some View {
        HStack { Label(text, systemImage: "exclamationmark.triangle.fill").font(.callout); Spacer() }
            .foregroundStyle(.orange).padding(12).background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }
    private func badge(_ title: LocalizedStringKey, color: Color) -> some View {
        Text(title).font(.caption2).foregroundStyle(color).padding(.horizontal, 7).padding(.vertical, 4).background(color.opacity(0.12), in: Capsule())
    }
    private func stat(_ title: LocalizedStringKey, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) { Text(title).foregroundStyle(.secondary); Spacer(); Text(verbatim: value).multilineTextAlignment(.trailing) }.font(.callout)
    }
    private func pickAudio(folder: Bool) {
        let panel = NSOpenPanel(); panel.canChooseDirectories = folder; panel.canChooseFiles = !folder; panel.allowsMultipleSelection = true
        if !folder { panel.allowedContentTypes = [.audio, .mpeg4Movie, .data] }
        panel.begin { response in if response == .OK { model.importFiles(panel.urls) } }
    }
    private func locate(_ id: UUID) {
        let panel = NSOpenPanel(); panel.canChooseDirectories = false
        panel.begin { response in if response == .OK, let url = panel.url { model.relocate(id, to: url) } }
    }
    private func pickCover() {
        let panel = NSOpenPanel(); panel.allowedContentTypes = [.jpeg, .png]
        panel.begin { response in if response == .OK, let url = panel.url { previewCover(url) } }
    }
    private func previewCover(_ url: URL) {
        guard ["jpg", "jpeg", "png"].contains(url.pathExtension.lowercased()) else { model.error = "Choose a JPG or PNG cover."; return }
        let access = url.startAccessingSecurityScopedResource(); defer { if access { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url), let image = NSImage(data: data) else { model.error = "Unable to read this cover image."; return }
        coverPreview = image
        coverCandidate = url; showCoverPreview = true
    }
    private func pickOutput() {
        let panel = NSOpenPanel(); panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.canCreateDirectories = true
        panel.begin { response in
            if response == .OK, let url = panel.url {
                do { model.project.outputBookmark = try AudiobookFiles.bookmark(url, readOnly: false); model.project.outputDirectory = url; model.changed() }
                catch { model.error = error.localizedDescription }
            }
        }
    }
    private func startExport() {
        guard let folder = model.project.outputDirectory else { return }
        let resolved = AudiobookFiles.resolve(folder, bookmark: model.project.outputBookmark)
        let access = resolved.startAccessingSecurityScopedResource(); defer { if access { resolved.stopAccessingSecurityScopedResource() } }
        if FileManager.default.fileExists(atPath: resolved.appendingPathComponent(URL(fileURLWithPath: model.project.outputName).lastPathComponent).path) { confirmExport = true }
        else { model.export() }
    }
}

private struct AudiobookWaveform: View {
    @ObservedObject var model: AudiobookModel
    @State private var draggingBoundary = false
    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width; let height = geometry.size.height
            let duration = max(0.01, model.visibleEnd - model.visibleStart)
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 10).fill(Color.accentColor.opacity(0.06))
                Canvas { context, size in
                    var path = Path()
                    for (index, value) in model.waveform.enumerated() {
                        let x = CGFloat(index) / CGFloat(max(1, model.waveform.count - 1)) * size.width
                        let amplitude = CGFloat(min(1, max(0.005, value))) * size.height * 0.44
                        path.move(to: CGPoint(x: x, y: size.height / 2 - amplitude)); path.addLine(to: CGPoint(x: x, y: size.height / 2 + amplitude))
                    }
                    context.stroke(path, with: .color(.accentColor.opacity(0.7)), lineWidth: max(1, size.width / CGFloat(max(1, model.waveform.count))))
                }
                Rectangle().fill(.secondary.opacity(0.2)).frame(height: 1).offset(y: height / 2)
                if let index = model.selectedIndex {
                    boundary(model.project.chapters[index].start, end: false, width: width, duration: duration).opacity(index == 0 ? 0.4 : 1)
                    boundary(model.selectedEnd, end: true, width: width, duration: duration).opacity(index == model.project.chapters.count - 1 ? 0.4 : 1)
                }
                Rectangle().fill(Color.accentColor).frame(width: 2).offset(x: CGFloat((model.playhead - model.visibleStart) / duration) * width)
                    .allowsHitTesting(false)
                if model.waveform.isEmpty {
                    Text("Waveform cache unavailable. Playback is still available.").font(.caption).foregroundStyle(.secondary).padding(14)
                }
            }
            .coordinateSpace(name: "audiobook-waveform")
            .clipped().contentShape(Rectangle())
            .onTapGesture { location in model.seek(model.visibleStart + location.x / width * duration) }
        }
    }
    private func boundary(_ value: Double, end: Bool, width: Double, duration: Double) -> some View {
        Rectangle().fill(.orange).frame(width: 3)
            .overlay(alignment: .top) { RoundedRectangle(cornerRadius: 3).fill(.orange).frame(width: 12, height: 22) }
            .padding(.horizontal, 7).contentShape(Rectangle())
            .offset(x: (value - model.visibleStart) / duration * width - 7)
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named("audiobook-waveform")).onChanged { gesture in
                if !draggingBoundary { model.checkpoint(); draggingBoundary = true; model.pause() }
                model.boundary(model.visibleStart + gesture.location.x / width * duration, end: end)
            }.onEnded { _ in draggingBoundary = false })
    }
}
