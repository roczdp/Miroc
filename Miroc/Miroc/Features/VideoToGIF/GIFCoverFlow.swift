import AppKit
import SwiftUI

struct GIFCoverFlow: View {
    let frames: [GIFFrame]
    let selectedIDs: Set<Int>
    @Binding var focusedIndex: Int
    let toggle: (Int) -> Void
    @FocusState private var hasFocus: Bool

    private var visibleIndices: [Int] {
        guard !frames.isEmpty else { return [] }
        return Array(max(0, focusedIndex - 4)...min(frames.count - 1, focusedIndex + 4))
    }

    var body: some View {
        VStack(spacing: 12) {
            GeometryReader { geometry in
                let cardWidth = min(280.0, geometry.size.width * 0.48)
                let spacing = min(100.0, geometry.size.width * 0.17)
                ZStack {
                    ForEach(visibleIndices, id: \.self) { index in
                        card(index, width: cardWidth)
                            .scaleEffect(index == focusedIndex ? 1 : 0.77)
                            .rotation3DEffect(.degrees(index == focusedIndex ? 0 : (index < focusedIndex ? 48 : -48)),
                                              axis: (x: 0, y: 1, z: 0), perspective: 0.5)
                            .offset(x: CGFloat(index - focusedIndex) * spacing,
                                    y: index == focusedIndex ? 0 : 9)
                            .zIndex(Double(10 - abs(index - focusedIndex)))
                    }
                }
                .frame(width: geometry.size.width, height: geometry.size.height)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 15).onEnded { value in
                    move(value.translation.width < 0 ? 1 : -1)
                })
                .onTapGesture { hasFocus = true }
            }
            .frame(height: 215)
            .background(CoverFlowScrollInput { move($0) })
            .clipped()
            .background(.black.opacity(0.90), in: RoundedRectangle(cornerRadius: 12))
            .focusable()
            .focused($hasFocus)
            .onKeyPress(.leftArrow) { move(-1); return .handled }
            .onKeyPress(.rightArrow) { move(1); return .handled }
            .onKeyPress(.space) {
                if frames.indices.contains(focusedIndex) { toggle(frames[focusedIndex].id) }
                return .handled
            }
            HStack {
                Button { move(-1) } label: { Image(systemName: "chevron.left") }
                    .accessibilityLabel(Text("Previous frame")).disabled(focusedIndex <= 0)
                if frames.indices.contains(focusedIndex) {
                    Text("Frame \(focusedIndex + 1) / \(frames.count) · \(frames[focusedIndex].actualTime, specifier: "%.3f") s")
                        .font(.caption.monospacedDigit())
                }
                Spacer()
                Button { move(1) } label: { Image(systemName: "chevron.right") }
                    .accessibilityLabel(Text("Next frame")).disabled(focusedIndex >= frames.count - 1)
            }
            GeometryReader { geometry in
                Canvas { context, size in
                    guard !frames.isEmpty else { return }
                    let width = size.width / Double(frames.count)
                    for (index, frame) in frames.enumerated() {
                        let rect = CGRect(x: Double(index) * width, y: 4, width: max(1, width - 1), height: size.height - 8)
                        context.fill(Path(roundedRect: rect, cornerRadius: 1),
                                     with: .color(selectedIDs.contains(frame.id) ? .accentColor : .secondary.opacity(0.25)))
                    }
                    let x = (Double(focusedIndex) + 0.5) * width
                    context.fill(Path(CGRect(x: x - 1.5, y: 0, width: 3, height: size.height)), with: .color(.primary))
                }
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                    guard !frames.isEmpty else { return }
                    focusedIndex = min(frames.count - 1, max(0, Int(value.location.x / max(1, geometry.size.width) * Double(frames.count))))
                })
                .accessibilityLabel(Text("Candidate frames timeline"))
                .accessibilityValue(Text("Frame \(focusedIndex + 1) of \(frames.count)"))
                .accessibilityAdjustableAction { direction in move(direction == .increment ? 1 : -1) }
            }
            .frame(height: 28)
            if frames.count > 1 {
                Slider(value: Binding(get: { Double(focusedIndex) }, set: { focusedIndex = Int($0.rounded()) }),
                       in: 0...Double(frames.count - 1), step: 1)
                    .accessibilityLabel(Text("Browse frames"))
            }
        }
    }

    private func move(_ delta: Int) {
        guard !frames.isEmpty else { return }
        withAnimation(.easeOut(duration: 0.18)) {
            focusedIndex = max(0, min(frames.count - 1, focusedIndex + delta))
        }
        hasFocus = true
    }

    private func card(_ index: Int, width: CGFloat) -> some View {
        let frame = frames[index]
        let selected = selectedIDs.contains(frame.id)
        return Button {
            hasFocus = true
            if index == focusedIndex { toggle(frame.id) }
            else { withAnimation(.easeOut(duration: 0.18)) { focusedIndex = index } }
        } label: {
            Image(decorative: frame.thumbnail, scale: 1)
                .resizable().scaledToFit()
                .frame(width: width, height: 168)
                .background(.black)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay {
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(selected ? Color.accentColor : .white.opacity(0.22), lineWidth: selected ? 3 : 1)
                }
                .overlay(alignment: .topTrailing) {
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(selected ? Color.accentColor : .gray, .white)
                        .padding(8)
                        .onTapGesture { hasFocus = true; toggle(frame.id) }
                }
                .opacity(selected ? 1 : 0.55)
                .shadow(color: .black.opacity(0.5), radius: 10, y: 7)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("Frame at \(frame.actualTime, specifier: "%.2f") seconds"))
        .accessibilityValue(selected ? Text("Selected") : Text("Excluded"))
    }
}

/// Capture the wheel only while the pointer is inside the Cover Flow surface.
private struct CoverFlowScrollInput: NSViewRepresentable {
    let move: (Int) -> Void

    func makeNSView(context: Context) -> ScrollView {
        let view = ScrollView()
        view.move = move
        return view
    }

    func updateNSView(_ nsView: ScrollView, context: Context) { nsView.move = move }

    static func dismantleNSView(_ nsView: ScrollView, coordinator: ()) { nsView.stop() }

    final class ScrollView: NSView {
        var move: ((Int) -> Void)?
        private var monitor: Any?
        private var lastEvent = 0.0
        private var accumulated = 0.0

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                guard let self, self.window === event.window,
                      self.bounds.contains(self.convert(event.locationInWindow, from: nil)) else { return event }
                let delta = abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY)
                    ? event.scrollingDeltaX : event.scrollingDeltaY
                if event.timestamp - self.lastEvent > 0.25 { self.accumulated = 0 }
                self.accumulated += delta
                if abs(self.accumulated) >= (event.hasPreciseScrollingDeltas ? 12 : 1),
                   event.timestamp - self.lastEvent > 0.09 {
                    self.move?(self.accumulated < 0 ? 1 : -1)
                    self.accumulated = 0
                    self.lastEvent = event.timestamp
                }
                return nil
            }
        }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
    }
}
