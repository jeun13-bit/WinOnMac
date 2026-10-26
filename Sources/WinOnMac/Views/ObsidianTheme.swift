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
