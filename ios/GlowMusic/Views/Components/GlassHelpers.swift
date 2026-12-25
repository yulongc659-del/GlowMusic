import AVKit
import SwiftUI

/// 原生 iOS 26 Liquid Glass 与原版 Apple Music 极简图标按钮组件集合

/// 原版 Apple Music 风格简洁无圈按压缩放图标按钮（用于迷你条播放/切歌、全屏播控键、☆/`…`、底部三功能键）
struct AppleMusicCleanIconButton: View {
    let systemImage: String
    var iconFont: Font = .system(size: 20, weight: .semibold)
    var foreground: Color = .white
    var hitSize: CGFloat = 44
    var isSolidPillActive: Bool = false
    var badgeImage: String? = nil
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack(alignment: .topTrailing) {
                ZStack {
                    if isSolidPillActive {
                        Circle()
                            .fill(Color.white.opacity(0.88))
                            .frame(width: 34, height: 34)
                    }
                    Image(systemName: systemImage)
                        .font(iconFont)
                        .foregroundStyle(isSolidPillActive ? Color.black.opacity(0.82) : foreground)
                }
                .frame(width: hitSize, height: hitSize)
                .contentShape(Rectangle())

                if let badgeImage {
                    Image(systemName: badgeImage)
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 17, height: 17)
                        .background(Circle().fill(Color.white.opacity(0.28)))
                        .offset(x: -1, y: 2)
                }
            }
        }
        .buttonStyle(AppleMusicPressScaleStyle())
    }
}

struct AppleMusicPressScaleStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.84 : 1.0)
            .opacity(configuration.isPressed ? 0.72 : 1.0)
            .animation(.spring(response: 0.22, dampingFraction: 0.72), value: configuration.isPressed)
    }
}

/// 包装系统 AVRoutePickerView，呈现原版 Apple Music 干净无圈 AirPlay 图标
struct AirPlayCleanButton: View {
    var hitSize: CGFloat = 44

    var body: some View {
        ZStack {
            Image(systemName: "airplayaudio")
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(.white.opacity(0.86))
                .allowsHitTesting(false)

            NativeRoutePickerOverlay()
                .frame(width: hitSize, height: hitSize)
                .opacity(0.02)
        }
        .frame(width: hitSize, height: hitSize)
    }
}

struct GlassCircleIconButton: View {
    let systemImage: String
    var size: CGFloat = 40
    var iconFont: Font = .system(size: 17, weight: .semibold)
    var foreground: Color = .primary
    var isActive: Bool = false
    var activeTint: Color = .white.opacity(0.28)
    var glassID: String? = nil
    var namespace: Namespace.ID? = nil
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(iconFont)
                .foregroundStyle(foreground)
                .frame(width: size, height: size)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassEffect(
            isActive
                ? .regular.tint(activeTint).interactive()
                : .regular.interactive(),
            in: .circle
        )
        .modifier(OptionalGlassIDModifier(id: glassID, namespace: namespace))
    }
}

struct GlassCapsuleActionButton: View {
    let title: String
    var systemImage: String? = nil
    var tint: Color? = nil
    var foreground: Color = .primary
    var prominent: Bool = false
    var fullWidth: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.subheadline.weight(.semibold))
                }
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(prominent ? .white : foreground)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .frame(maxWidth: fullWidth ? .infinity : nil)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .glassEffect(
            {
                if let tint {
                    return .regular.tint(tint).interactive()
                }
                return .regular.interactive()
            }(),
            in: .capsule
        )
    }
}

/// 滚动列表行内轻量化圆形图标按钮（零 `.glassEffect` 离屏背景回读，避免列表滑动与底栏变形动画掉帧）
struct ListRowCircleIconButton: View {
    let systemImage: String
    var size: CGFloat = 34
    var iconFont: Font = .system(size: 13, weight: .semibold)
    var foreground: Color = .secondary
    var isActive: Bool = false
    var activeTint: Color = Color.accentColor.opacity(0.16)
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(iconFont)
                .foregroundStyle(foreground)
                .frame(width: size, height: size)
                .background(
                    Circle()
                        .fill(isActive ? activeTint : Color(.secondarySystemFill))
                )
                .contentShape(Circle())
        }
        .buttonStyle(AppleMusicPressScaleStyle())
    }
}

struct GlassFilterChip: View {
    let title: String
    let isSelected: Bool
    var activeTint: Color = .accentColor
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(isSelected ? .semibold : .medium))
                .foregroundStyle(isSelected ? .white : .primary)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(
                    Capsule()
                        .fill(isSelected ? activeTint : Color(.secondarySystemFill))
                )
                .overlay {
                    if !isSelected {
                        Capsule()
                            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.65)
                            .allowsHitTesting(false)
                    }
                }
                .contentShape(Capsule())
        }
        .buttonStyle(AppleMusicPressScaleStyle())
    }
}

private struct OptionalGlassIDModifier: ViewModifier {
    let id: String?
    let namespace: Namespace.ID?

    @ViewBuilder
    func body(content: Content) -> some View {
        if let id, let namespace {
            content.glassEffectID(id, in: namespace)
        } else {
            content
        }
    }
}

private struct NativeRoutePickerOverlay: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.backgroundColor = .clear
        view.tintColor = .clear
        view.activeTintColor = .clear
        view.prioritizesVideoDevices = false
        return view
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

func formatTimeCode(_ sec: Double) -> String {
    guard sec.isFinite, sec >= 0 else { return "0:00" }
    let total = Int(sec.rounded(.down))
    return formatWholeSeconds(total)
}

func formatWholeSeconds(_ totalSec: Int) -> String {
    let clamped = max(0, totalSec)
    let m = clamped / 60
    let s = clamped % 60
    return String(format: "%d:%02d", m, s)
}

/// 该入口只改变本机资料库。星标和平台红心由独立操作处理。
struct LocalLibraryAction: View {
    @Environment(PlayerStore.self) private var player
    let track: TrackItem
    var compact = false

    var body: some View {
        let saved = player.isTrackInLocalLibrary(track)
        let title = saved ? "从资料库移除" : "添加到资料库"
        if compact {
            ListRowCircleIconButton(
                systemImage: saved ? "checkmark" : "plus",
                size: 34,
                iconFont: .system(size: 14, weight: .semibold),
                foreground: saved ? Color.accentColor : .secondary,
                isActive: saved,
                activeTint: Color.accentColor.opacity(0.16)
            ) {
                _ = player.toggleLocalLibrary(track)
            }
            .accessibilityLabel(title)
            .accessibilityHint("只影响本机，不会更改平台喜欢")
        } else {
            Button {
                _ = player.toggleLocalLibrary(track)
            } label: {
                Label(title, systemImage: saved ? "minus.circle" : "plus.circle")
            }
        }
    }
}
