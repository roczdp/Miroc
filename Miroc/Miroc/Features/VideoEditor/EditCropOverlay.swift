import SwiftUI

struct EditCropOverlay: View {
    @Binding var crop: EditCrop
    let aspect: String
    let sourceSize: CGSize
    @State private var origin: EditCrop?

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let rect = CGRect(x: crop.x * size.width, y: crop.y * size.height, width: crop.width * size.width, height: crop.height * size.height)
            ZStack(alignment: .topLeading) {
                Path { path in
                    path.addRect(CGRect(origin: .zero, size: size)); path.addRect(rect)
                }.fill(.black.opacity(0.48), style: FillStyle(eoFill: true)).allowsHitTesting(false)
                Rectangle().fill(.clear).contentShape(Rectangle())
                    .frame(width: rect.width, height: rect.height)
                    .position(x: rect.midX, y: rect.midY)
                    .gesture(drag(handle: "move", size: size))
                    .accessibilityLabel(Text("Move crop area"))
                Rectangle().strokeBorder(.white.opacity(0.85), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                    .frame(width: rect.width, height: rect.height).position(x: rect.midX, y: rect.midY).allowsHitTesting(false)
                if origin != nil {
                    Path { path in
                        for third in 1...2 {
                            let x = rect.minX + rect.width * Double(third) / 3, y = rect.minY + rect.height * Double(third) / 3
                            path.move(to: CGPoint(x: x, y: rect.minY)); path.addLine(to: CGPoint(x: x, y: rect.maxY))
                            path.move(to: CGPoint(x: rect.minX, y: y)); path.addLine(to: CGPoint(x: rect.maxX, y: y))
                        }
                    }.stroke(.white.opacity(0.25), lineWidth: 0.5).allowsHitTesting(false)
                }
                ForEach(["tl", "t", "tr", "l", "r", "bl", "b", "br"], id: \.self) { handle in
                    let point = position(handle, rect: rect)
                    RoundedRectangle(cornerRadius: handle.count == 1 ? 3 : 5)
                        .fill(Color(white: 0.25)).overlay(RoundedRectangle(cornerRadius: handle.count == 1 ? 3 : 5).stroke(.white.opacity(0.9), lineWidth: 1))
                        .frame(width: handle == "l" || handle == "r" ? 5 : handle.count == 1 ? 14 : 9,
                               height: handle == "t" || handle == "b" ? 5 : handle.count == 1 ? 14 : 9)
                        .frame(width: 22, height: 22).contentShape(Rectangle())
                        .position(point)
                        .gesture(drag(handle: handle, size: size))
                        .accessibilityLabel(Text("Resize crop area"))
                }
            }
        }
    }
    private func position(_ handle: String, rect: CGRect) -> CGPoint {
        CGPoint(x: handle.contains("l") ? rect.minX : handle.contains("r") ? rect.maxX : rect.midX,
                y: handle.contains("t") ? rect.minY : handle.contains("b") ? rect.maxY : rect.midY)
    }
    private func drag(handle: String, size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 0).onChanged { value in
            if origin == nil { origin = crop }
            guard let initial = origin, size.width > 0, size.height > 0 else { return }
            let dx = value.translation.width / size.width, dy = value.translation.height / size.height
            if handle == "move" {
                crop.x = min(1 - initial.width, max(0, initial.x + dx))
                crop.y = min(1 - initial.height, max(0, initial.y + dy))
                return
            }
            let minW = max(0.01, 2 / sourceSize.width), minH = max(0.01, 2 / sourceSize.height)
            if aspect == "Free" {
                var left = initial.x, top = initial.y, right = initial.x + initial.width, bottom = initial.y + initial.height
                if handle.contains("l") { left = min(right - minW, max(0, initial.x + dx)) }
                if handle.contains("r") { right = min(1, max(left + minW, right + dx)) }
                if handle.contains("t") { top = min(bottom - minH, max(0, initial.y + dy)) }
                if handle.contains("b") { bottom = min(1, max(top + minH, bottom + dy)) }
                crop = EditCrop(x: left, y: top, width: right - left, height: bottom - top)
            } else {
                let ratio = initial.width / initial.height
                let centerX = initial.x + initial.width / 2, centerY = initial.y + initial.height / 2
                let horizontal = handle.contains("l") || handle.contains("r")
                let widthChange = handle.contains("l") ? -dx : dx
                let heightChange = handle.contains("t") ? -dy : dy
                let delta = horizontal ? widthChange : heightChange * ratio
                let anchorX = handle.contains("l") ? initial.x + initial.width : handle.contains("r") ? initial.x : centerX
                let anchorY = handle.contains("t") ? initial.y + initial.height : handle.contains("b") ? initial.y : centerY
                let maxWidth = handle.contains("l") ? anchorX : handle.contains("r") ? 1 - anchorX : min(centerX, 1 - centerX) * 2
                let maxHeight = handle.contains("t") ? anchorY : handle.contains("b") ? 1 - anchorY : min(centerY, 1 - centerY) * 2
                let width = min(maxWidth, maxHeight * ratio, max(minW, minH * ratio, initial.width + delta))
                let height = width / ratio
                let x = handle.contains("l") ? anchorX - width : handle.contains("r") ? anchorX : centerX - width / 2
                let y = handle.contains("t") ? anchorY - height : handle.contains("b") ? anchorY : centerY - height / 2
                crop = EditCrop(x: max(0, x), y: max(0, y), width: width, height: height)
            }
        }.onEnded { _ in origin = nil }
    }
}
