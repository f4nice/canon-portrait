import SwiftUI
import UIKit

/// Neutral photographic surfaces keep the image as the strongest colour on screen.
enum StudioTheme {
    static let canvas = Color.black
    static let background = adaptive(dark: 0x101114, light: 0xF5F3EF, contrast: 0x000000)
    static let surface = adaptive(dark: 0x1A1D22, light: 0xFFFFFF, contrast: 0x13161A)
    static let raised = adaptive(dark: 0x252A31, light: 0xE9E7E2, contrast: 0x292F38)
    static let text = adaptive(dark: 0xF4F0E8, light: 0x22252A, contrast: 0xFFFFFF)
    static let secondaryText = adaptive(dark: 0xB5BBC5, light: 0x585F69, contrast: 0xDCE1E8)
    static let accent = adaptive(dark: 0xE8BB73, light: 0x704819, contrast: 0xFFD18F)
    static let success = adaptive(dark: 0x86E6A6, light: 0x176139, contrast: 0xA8FCC1)
    static let border = secondaryText.opacity(0.32)
    static let cornerRadius: CGFloat = 20
    static let contentMaxWidth: CGFloat = 900

    private static func adaptive(dark: UInt, light: UInt, contrast: UInt) -> Color {
        Color(uiColor: UIColor { traits in
            let hex = traits.userInterfaceStyle == .dark
                ? (traits.accessibilityContrast == .high ? contrast : dark)
                : light
            return UIColor(red: CGFloat((hex >> 16) & 0xFF) / 255,
                           green: CGFloat((hex >> 8) & 0xFF) / 255,
                           blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        })
    }
}

private struct StudioCardModifier: ViewModifier {
    var padding: CGFloat

    func body(content: Content) -> some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(StudioTheme.surface, in: RoundedRectangle(cornerRadius: StudioTheme.cornerRadius))
            .overlay {
                RoundedRectangle(cornerRadius: StudioTheme.cornerRadius)
                    .strokeBorder(StudioTheme.border, lineWidth: 0.75)
                    .allowsHitTesting(false)
            }
    }
}

extension View {
    func studioCard(padding: CGFloat = 16) -> some View {
        modifier(StudioCardModifier(padding: padding))
    }
}

struct StudioCard<Content: View>: View {
    var title: String?
    var systemImage: String?
    var content: Content

    init(title: String? = nil, systemImage: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.systemImage = systemImage
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let title {
                StudioSectionHeader(title: title, systemImage: systemImage)
            }
            content
        }
        .studioCard()
    }
}

struct StudioSectionHeader: View {
    var title: String
    var subtitle: String? = nil
    var systemImage: String? = nil

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            if let systemImage {
                Image(systemName: systemImage)
                    .foregroundStyle(StudioTheme.secondaryText)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.headline)
                    .foregroundStyle(StudioTheme.text)
                    .accessibilityAddTraits(.isHeader)
                if let subtitle {
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(StudioTheme.secondaryText)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct StudioConnectionBadge: View {
    var title: String
    var isActive: Bool

    var body: some View {
        Label(title, systemImage: isActive ? "checkmark.circle.fill" : "circle.dashed")
            .font(.subheadline.weight(.medium))
            .foregroundStyle(isActive ? StudioTheme.text : StudioTheme.secondaryText)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(StudioTheme.raised, in: Capsule())
            .fixedSize(horizontal: false, vertical: true)
    }
}

struct StudioPrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    #if DEBUG
    var tracksCameraPress = false
    #endif

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline)
            .foregroundStyle(Color.black)
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
            .frame(minHeight: 48)
            .background(StudioTheme.accent, in: RoundedRectangle(cornerRadius: 14))
            .contentShape(RoundedRectangle(cornerRadius: 14))
            .opacity(isEnabled ? (configuration.isPressed ? 0.78 : 1) : 0.42)
            #if DEBUG
            .onChange(of: configuration.isPressed) { _, pressed in
                if tracksCameraPress {
                    CameraConnectJournal.shared.press(pressed, lastTouchSeq: CameraInputTrace.shared.lastTouchSeq)
                }
            }
            #endif
    }
}

struct StudioSecondaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(StudioTheme.text)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .frame(minHeight: 44)
            .background(StudioTheme.raised, in: RoundedRectangle(cornerRadius: 12))
            .overlay {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(StudioTheme.border, lineWidth: 0.75)
            }
            .contentShape(RoundedRectangle(cornerRadius: 12))
            .opacity(isEnabled ? (configuration.isPressed ? 0.7 : 1) : 0.42)
    }
}

struct PhotoCanvas: View {
    var image: UIImage?
    var emptyTitle = "等待画面"
    var emptyMessage = ""
    var symbol = "viewfinder"
    var aspectRatio: CGFloat = 3.0 / 2.0
    var imageAccessibilityIdentifier: String? = nil

    var body: some View {
        Group {
            if let image {
                ZStack {
                    StudioTheme.canvas
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .accessibilityLabel("照片画面")
                        .accessibilityIdentifier(imageAccessibilityIdentifier ?? "studio.photoCanvas")
                }
                .aspectRatio(aspectRatio, contentMode: .fit)
            } else {
                VStack(spacing: 14) {
                    Image(systemName: symbol)
                        .font(.system(size: 36, weight: .light))
                        .foregroundStyle(StudioTheme.secondaryText)
                        .accessibilityHidden(true)
                    Text(emptyTitle)
                        .font(.headline)
                        .foregroundStyle(StudioTheme.text)
                    if !emptyMessage.isEmpty {
                        Text(emptyMessage)
                            .font(.subheadline)
                            .foregroundStyle(StudioTheme.secondaryText)
                    }
                }
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(32)
                .frame(maxWidth: .infinity, minHeight: 230)
                .background(StudioTheme.canvas)
                .overlay {
                    ViewfinderCorners()
                        .stroke(StudioTheme.secondaryText.opacity(0.6), style: StrokeStyle(lineWidth: 1, lineCap: .round))
                        .padding(18)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: StudioTheme.cornerRadius))
        .overlay {
            RoundedRectangle(cornerRadius: StudioTheme.cornerRadius)
                .strokeBorder(StudioTheme.border, lineWidth: 0.75)
                .allowsHitTesting(false)
        }
    }
}

private struct ViewfinderCorners: Shape {
    func path(in rect: CGRect) -> Path {
        let length: CGFloat = min(24, min(rect.width, rect.height) / 4)
        var path = Path()
        for (x, y, dx, dy) in [(rect.minX, rect.minY, CGFloat(1), CGFloat(1)),
                               (rect.maxX, rect.minY, CGFloat(-1), CGFloat(1)),
                               (rect.minX, rect.maxY, CGFloat(1), CGFloat(-1)),
                               (rect.maxX, rect.maxY, CGFloat(-1), CGFloat(-1))] {
            path.move(to: CGPoint(x: x + dx * length, y: y))
            path.addLine(to: CGPoint(x: x, y: y))
            path.addLine(to: CGPoint(x: x, y: y + dy * length))
        }
        return path
    }
}

/// Supply actual rendered thumbnails; an unavailable preview is a neutral symbol.
struct StudioStyleThumbnail: View {
    var title: String
    var image: UIImage?
    var isSelected: Bool
    var action: () -> Void
    @ScaledMetric(relativeTo: .body) private var thumbnailWidth: CGFloat = 88

    init(title: String, image: UIImage?, isSelected: Bool, action: @escaping () -> Void) {
        self.title = title
        self.image = image
        self.isSelected = isSelected
        self.action = action
    }

    private var thumbnailHeight: CGFloat {
        guard let size = image?.size, size.width > 0 else { return thumbnailWidth * 0.75 }
        return thumbnailWidth * min(1, max(0.65, size.height / size.width))
    }

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 8) {
                ZStack(alignment: .topTrailing) {
                    ZStack {
                        StudioTheme.canvas
                        if let image {
                            Image(uiImage: image)
                                .resizable()
                                .scaledToFit()
                        } else {
                            Image(systemName: "camera.aperture")
                                .foregroundStyle(StudioTheme.secondaryText)
                        }
                    }
                    .frame(width: thumbnailWidth, height: thumbnailHeight)
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .overlay {
                        RoundedRectangle(cornerRadius: 12)
                            .strokeBorder(isSelected ? StudioTheme.accent : StudioTheme.border, lineWidth: isSelected ? 2 : 1)
                    }
                    if isSelected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.body)
                            .foregroundStyle(Color.black, StudioTheme.accent)
                            .padding(6)
                    }
                }
                Text(title)
                    .font(.subheadline.weight(isSelected ? .semibold : .regular))
                    .foregroundStyle(StudioTheme.text)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(width: thumbnailWidth, alignment: .leading)
            .padding(.vertical, 4)
        }
        .buttonStyle(StudioThumbnailButtonStyle())
        .accessibilityLabel(title)
        .accessibilityValue(isSelected ? "已选中" : "未选中")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private struct StudioThumbnailButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(minHeight: 44)
            .contentShape(Rectangle())
            .opacity(isEnabled ? (configuration.isPressed ? 0.72 : 1) : 0.42)
    }
}
