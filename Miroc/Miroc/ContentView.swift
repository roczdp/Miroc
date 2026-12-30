import SwiftUI

struct ContentView: View {
    @State private var selection: NavigationDestination? = .tool(.videoToGIF)
    @State private var isSidebarVisible = true
    @Environment(\.locale) private var locale

    private var destination: NavigationDestination {
        selection ?? .tool(.videoToGIF)
    }

    private var titleKey: String {
        switch destination {
        case .tool(let tool): tool.titleKey
        case .settings: "Settings"
        }
    }

    var body: some View {
        // Bound each column to the window content height so its ideal size cannot
        // grow the split view beyond the title-bar safe area after a selection.
        GeometryReader { geometry in
            HSplitView {
                if isSidebarVisible {
                    sidebar
                        .frame(minWidth: 230, idealWidth: 260, maxWidth: 320)
                        .frame(height: geometry.size.height)
                }
                // Keep one detail root and one toolbar owner for every selection.
                // Sidebar selection replaces content instead of pushing navigation links.
                ZStack {
                    switch destination {
                    case .tool(.videoToGIF):
                        GIFProjectListView()
                    case .tool(.videoConverter):
                        ConversionProjectListView(kind: .video)
                    case .tool(.audioConverter):
                        ConversionProjectListView(kind: .audio)
                    case .tool(.imageConverter):
                        ConversionProjectListView(kind: .image)
                    case .tool(.finishedVideoEdit):
                        VideoEditProjectListView()
                    case .tool(.sizeControlledExport):
                        SizeExportProjectListView()
                    case .tool(.audioExtraction):
                        AudioExtractionProjectListView()
                    case .tool(.audiobook):
                        AudiobookProjectListView()
                    case .tool(let tool):
                        ToolPlaceholderView(tool: tool)
                    case .settings:
                        SettingsView()
                    }
                }
                .frame(maxWidth: .infinity)
                .frame(height: geometry.size.height)
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
        .navigationTitle(AppLocalization.string(titleKey, locale: locale))
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button {
                    isSidebarVisible.toggle()
                } label: {
                    Label("Toggle Sidebar", systemImage: "sidebar.left")
                }
            }
        }
        .frame(minWidth: 820, minHeight: 620)
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "waveform")
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: "Miroc")
                        .font(.title3.weight(.semibold))
                    Text("Audio & video tools")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 18)

            List(selection: $selection) {
                Section("Tools") {
                    ForEach(MediaTool.standalone) { tool in
                        SidebarToolRow(tool: tool)
                    }
                    SidebarGroup(group: .conversion)
                }

                Section("Workspaces") {
                    ForEach(ToolGroup.workspaces) { group in
                        SidebarGroup(group: group)
                    }
                }

                Section {
                    Label("Settings", systemImage: "gearshape")
                        .tag(NavigationDestination.settings)
                }
            }
            .listStyle(.sidebar)

            HStack {
                Text("Made for your media")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .background(.bar)
    }
}

private struct SidebarToolRow: View {
    let tool: MediaTool

    var body: some View {
        Label {
            Text(LocalizedStringKey(tool.titleKey))
        } icon: {
            Image(systemName: tool.symbol)
        }
        .tag(NavigationDestination.tool(tool))
    }
}

private struct SidebarGroup: View {
    let group: ToolGroup
    @State private var isExpanded = true

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            ForEach(group.tools) { tool in
                SidebarToolRow(tool: tool)
            }
        } label: {
            Label {
                Text(LocalizedStringKey(group.titleKey))
            } icon: {
                Image(systemName: group.symbol)
            }
            .foregroundStyle(.secondary)
        }
    }
}

#Preview {
    LanguageScope {
        ContentView()
            .environmentObject(GIFProjectStore())
            .environmentObject(AudiobookProjectStore())
            .environmentObject(ConversionProjectStore())
            .environmentObject(VideoEditProjectStore())
            .environmentObject(SizeExportProjectStore())
            .environmentObject(AudioExtractionProjectStore())
    }
}
