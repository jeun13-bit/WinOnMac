import SwiftUI
import AppKit

enum ObsidianTheme {
    // Native macOS Sequoia System Surfaces (Clean, neutral, zero neon clutter)
    static let bgCanvas = Color(nsColor: .windowBackgroundColor)
    static let bgSidebar = Color(nsColor: .underPageBackgroundColor)
    static let cardSurface = Color(nsColor: .controlBackgroundColor)
    static let cardElevated = Color.primary.opacity(0.06)
    
    // Single Unified macOS Accent & Standard Semantic Indicators
    static let cyanAccent = Color.accentColor
    static let indigoAccent = Color.accentColor
    static let emeraldStatus = Color(nsColor: .systemGreen)
    static let amberStatus = Color(nsColor: .systemOrange)
    static let roseDanger = Color(nsColor: .systemRed)
    
    // Crisp Native macOS Hairline Borders
    static let glassBorder = Color(nsColor: .separatorColor)
    static let glassHighlight = Color(nsColor: .separatorColor)
    
    static var prismGradient: LinearGradient {
        LinearGradient(
            colors: [Color.accentColor, Color.accentColor.opacity(0.88)],
            startPoint: .top,
            endPoint: .bottom
        )
    }
    
    static var subtleHeroGlow: LinearGradient {
        LinearGradient(
            colors: [
                Color(nsColor: .controlBackgroundColor),
                Color(nsColor: .controlBackgroundColor)
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }
}

// Clean macOS System-Style Emblem View (Restrained monochrome + system blue)
struct PrismEmblemView: View {
    var size: CGFloat = 32
    var isActive: Bool = true
    
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
                .fill(isActive ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.06))
                .overlay(
                    RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
                        .strokeBorder(
                            isActive ? Color.accentColor.opacity(0.35) : Color(nsColor: .separatorColor),
                            lineWidth: 1
                        )
                )
            
            let paneSize = size * 0.23
            let gap = size * 0.05
            VStack(spacing: gap) {
                HStack(spacing: gap) {
                    RoundedRectangle(cornerRadius: paneSize * 0.2, style: .continuous)
                        .fill(isActive ? Color.accentColor : Color.secondary.opacity(0.45))
                        .frame(width: paneSize, height: paneSize)
                    RoundedRectangle(cornerRadius: paneSize * 0.2, style: .continuous)
                        .fill(isActive ? Color.accentColor.opacity(0.8) : Color.secondary.opacity(0.35))
                        .frame(width: paneSize, height: paneSize)
                }
                HStack(spacing: gap) {
                    RoundedRectangle(cornerRadius: paneSize * 0.2, style: .continuous)
                        .fill(isActive ? Color.accentColor.opacity(0.8) : Color.secondary.opacity(0.35))
                        .frame(width: paneSize, height: paneSize)
                    RoundedRectangle(cornerRadius: paneSize * 0.2, style: .continuous)
                        .fill(isActive ? Color.accentColor : Color.secondary.opacity(0.45))
                        .frame(width: paneSize, height: paneSize)
                }
            }
        }
        .frame(width: size, height: size)
    }
}

// MARK: - Hero Screen Surfaces

extension ObsidianTheme {
    /// Windows 11 "Bloom" inspired blue used when the VM is live
    static let heroLive = LinearGradient(
        colors: [
            Color(red: 0.03, green: 0.16, blue: 0.42),
            Color(red: 0.07, green: 0.36, blue: 0.82),
            Color(red: 0.36, green: 0.64, blue: 0.98)
        ],
        startPoint: .bottomLeading,
        endPoint: .topTrailing
    )
    
    /// Muted slate used when the VM is powered off
    static let heroIdle = LinearGradient(
        colors: [
            Color(red: 0.09, green: 0.11, blue: 0.16),
            Color(red: 0.16, green: 0.20, blue: 0.29)
        ],
        startPoint: .bottomLeading,
        endPoint: .topTrailing
    )
}

/// Four-pane Windows-style glyph drawn with shapes (no trademarked artwork)
struct WindowsGlyph: View {
    var size: CGFloat = 18
    var color: Color = .white
    
    var body: some View {
        let gap = max(1.5, size * 0.08)
        let pane = (size - gap) / 2
        VStack(spacing: gap) {
            HStack(spacing: gap) {
                RoundedRectangle(cornerRadius: size * 0.04).frame(width: pane, height: pane)
                RoundedRectangle(cornerRadius: size * 0.04).frame(width: pane, height: pane)
            }
            HStack(spacing: gap) {
                RoundedRectangle(cornerRadius: size * 0.04).frame(width: pane, height: pane)
                RoundedRectangle(cornerRadius: size * 0.04).frame(width: pane, height: pane)
            }
        }
        .foregroundStyle(color)
        .frame(width: size, height: size)
    }
}

/// Small rounded app-style tile with the Windows glyph, used in the sidebar
struct VMTileIcon: View {
    /// Glass apple artwork shipped in Contents/Resources (falls back to the drawn glyph)
    static let artwork: NSImage? = Bundle.main.url(forResource: "VMIcon", withExtension: "png").flatMap { NSImage(contentsOf: $0) }
    var isLive: Bool
    var size: CGFloat = 28
    
    var body: some View {
        Group {
            if let image = Self.artwork {
                Image(nsImage: image).resizable().interpolation(.high).aspectRatio(contentMode: .fill)
            } else {
                RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
                    .fill(isLive ? ObsidianTheme.heroLive : ObsidianTheme.heroIdle)
                    .overlay(WindowsGlyph(size: size * 0.46))
            }
        }
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: size * 0.26, style: .continuous))
            .shadow(color: .black.opacity(0.12), radius: 1, y: 0.5)
    }
}

/// Glass capsule control used on top of the hero screen
struct HeroControlButton: View {
    let title: String
    let systemImage: String
    var role: ButtonRole? = nil
    let action: () -> Void
    @State private var isHovered = false
    
    var body: some View {
        Button(role: role, action: action) {
            Label(title, systemImage: systemImage)
                .font(.system(size: 12, weight: .medium))
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .foregroundStyle(role == .destructive ? Color(red: 1, green: 0.62, blue: 0.6) : .white)
                .background(.white.opacity(isHovered ? 0.24 : 0.14), in: Capsule())
                .overlay(Capsule().strokeBorder(.white.opacity(0.18), lineWidth: 0.5))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .animation(.easeOut(duration: 0.12), value: isHovered)
    }
}

/// Clickable feature tile for the quick-action grid
struct ActionTile<Accessory: View>: View {
    let icon: String
    let tint: Color
    let title: String
    let subtitle: String
    var isEnabled: Bool = true
    let action: () -> Void
    @ViewBuilder var accessory: () -> Accessory
    @State private var isHovered = false
    
    var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 12) {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(tint.gradient)
                    .frame(width: 32, height: 32)
                    .overlay(
                        Image(systemName: icon)
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white)
                    )
                
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .multilineTextAlignment(.leading)
                }
                
                Spacer(minLength: 4)
                accessory()
            }
            .padding(14)
            .frame(maxWidth: .infinity, minHeight: 76, alignment: .topLeading)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(isHovered && isEnabled ? Color.primary.opacity(0.05) : Color.clear)
            )
            .background(ObsidianTheme.cardSurface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(ObsidianTheme.glassBorder.opacity(0.7), lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .opacity(isEnabled ? 1 : 0.5)
        .disabled(!isEnabled)
        .onHover { isHovered = $0 }
        .animation(.easeOut(duration: 0.12), value: isHovered)
    }
}

extension ActionTile where Accessory == EmptyView {
    init(icon: String, tint: Color, title: String, subtitle: String, isEnabled: Bool = true, action: @escaping () -> Void) {
        self.init(icon: icon, tint: tint, title: title, subtitle: subtitle, isEnabled: isEnabled, action: action, accessory: { EmptyView() })
    }
}

/// Compact spec tile (CPU / RAM / Disk / Display)
struct SpecTile<Footer: View>: View {
    let icon: String
    let label: String
    let value: String
    @ViewBuilder var footer: () -> Footer
    
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(label, systemImage: icon)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 15, weight: .semibold, design: .rounded))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            footer()
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(ObsidianTheme.cardSurface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(ObsidianTheme.glassBorder.opacity(0.7), lineWidth: 1)
        )
    }
}

extension SpecTile where Footer == EmptyView {
    init(icon: String, label: String, value: String) {
        self.init(icon: icon, label: label, value: value, footer: { EmptyView() })
    }
}

/// Section title used above card groups
struct SectionHeader: View {
    let title: String
    var body: some View {
        Text(title)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.primary)
            .padding(.leading, 2)
    }
}
