import AppKit
import SwiftUI

@MainActor
final class CaptureToolbarState: ObservableObject {
    @Published var selectedTool: AnnotationTool = .select
    @Published var selectedColor: AnnotationColor = AnnotationColor.palette[0]
    @Published var strokeWidth: AnnotationStrokeWidth = .medium
    @Published var canUndo: Bool = false

    var onUndo: (() -> Void)?
    var onClearAnnotations: (() -> Void)?
    var onOCR: (() -> Void)?
    var onTranslate: (() -> Void)?
    var onPin: (() -> Void)?
    var onSave: (() -> Void)?
    var onCopy: (() -> Void)?
    var onCancel: (() -> Void)?
}

struct CaptureToolbarView: View {
    @ObservedObject var state: CaptureToolbarState

    private var showStyleBar: Bool {
        state.selectedTool != .select
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                // Annotation Tools
                ForEach(AnnotationTool.allCases) { tool in
                    ToolbarIconButton(
                        symbol: tool.symbolName,
                        helpText: tool.tooltip,
                        isSelected: state.selectedTool == tool
                    ) {
                        state.selectedTool = tool
                    }
                }

                Divider()
                    .frame(height: 18)
                    .padding(.horizontal, 2)

                ToolbarIconButton(
                    symbol: "arrow.uturn.backward",
                    helpText: "撤销 (⌘Z)",
                    isDisabled: !state.canUndo
                ) {
                    state.onUndo?()
                }

                Divider()
                    .frame(height: 18)
                    .padding(.horizontal, 2)

                // AI & Output Actions
                ToolbarActionButton(symbol: "text.viewfinder", title: "OCR", tint: .blue) {
                    state.onOCR?()
                }
                ToolbarActionButton(symbol: "translate", title: "翻译", tint: .purple) {
                    state.onTranslate?()
                }
                ToolbarActionButton(symbol: "pin.fill", title: "贴图", tint: .orange) {
                    state.onPin?()
                }

                Divider()
                    .frame(height: 18)
                    .padding(.horizontal, 2)

                ToolbarIconButton(symbol: "square.and.arrow.down", helpText: "保存 PNG (⌘S)") {
                    state.onSave?()
                }
                ToolbarIconButton(symbol: "xmark", helpText: "取消 (ESC)") {
                    state.onCancel?()
                }
                Button(action: { state.onCopy?() }) {
                    HStack(spacing: 3) {
                        Image(systemName: "checkmark")
                            .font(.system(size: 11, weight: .bold))
                        Text("复制")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(Color.accentColor)
                    .cornerRadius(6)
                }
                .buttonStyle(.plain)
                .help("复制到剪贴板 (Enter)")
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(.ultraThinMaterial)
            .background(Color.black.opacity(0.62))
            .cornerRadius(10)
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(Color.white.opacity(0.18), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.35), radius: 10, x: 0, y: 4)

            if showStyleBar {
                HStack(spacing: 10) {
                    // Stroke Width / Size
                    HStack(spacing: 6) {
                        ForEach(AnnotationStrokeWidth.allCases) { width in
                            Button(action: { state.strokeWidth = width }) {
                                Circle()
                                    .fill(state.strokeWidth == width ? Color.white : Color.white.opacity(0.45))
                                    .frame(width: dotSize(for: width), height: dotSize(for: width))
                                    .frame(width: 20, height: 20)
                                    .background(
                                        Circle()
                                            .fill(state.strokeWidth == width ? Color.accentColor.opacity(0.75) : Color.clear)
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    if state.selectedTool != .mosaic {
                        Divider()
                            .frame(height: 14)

                        HStack(spacing: 6) {
                            ForEach(AnnotationColor.palette) { color in
                                Button(action: { state.selectedColor = color }) {
                                    Circle()
                                        .fill(Color(nsColor: color.nsColor))
                                        .frame(width: 14, height: 14)
                                        .overlay(
                                            Circle()
                                                .stroke(
                                                    state.selectedColor == color ? Color.white : Color.white.opacity(0.25),
                                                    lineWidth: state.selectedColor == color ? 2 : 1
                                                )
                                        )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    } else {
                        Text("拖拽区域即可打马赛克")
                            .font(.system(size: 11))
                            .foregroundColor(.white.opacity(0.75))
                    }

                    if state.selectedTool == .text {
                        Text("点击选区输入文字，Enter 确认")
                            .font(.system(size: 11))
                            .foregroundColor(.white.opacity(0.75))
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(.ultraThinMaterial)
                .background(Color.black.opacity(0.62))
                .cornerRadius(8)
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color.white.opacity(0.16), lineWidth: 1)
                )
            }
        }
        .preferredColorScheme(.dark)
    }

    private func dotSize(for width: AnnotationStrokeWidth) -> CGFloat {
        switch width {
        case .thin: return 5
        case .medium: return 8
        case .thick: return 11
        }
    }
}

private struct ToolbarIconButton: View {
    let symbol: String
    let helpText: String
    var isSelected: Bool = false
    var isDisabled: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(
                    isDisabled ? .white.opacity(0.28) : (isSelected ? .white : .white.opacity(0.88))
                )
                .frame(width: 26, height: 26)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(isSelected ? Color.accentColor : Color.white.opacity(0.001))
                )
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .help(helpText)
    }
}

private struct ToolbarActionButton: View {
    let symbol: String
    let title: String
    let tint: Color
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Image(systemName: symbol)
                    .font(.system(size: 11, weight: .semibold))
                Text(title)
                    .font(.system(size: 11, weight: .medium))
            }
            .foregroundColor(.white)
            .padding(.horizontal, 7)
            .padding(.vertical, 5)
            .background(tint.opacity(0.28))
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(tint.opacity(0.55), lineWidth: 0.8)
            )
            .cornerRadius(6)
        }
        .buttonStyle(.plain)
    }
}
