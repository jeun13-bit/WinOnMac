import SwiftUI

enum ObsidianTheme {
    // Core Surfaces
    static let bgCanvas = Color(red: 0.043, green: 0.059, blue: 0.090)       // #0B0F17
    static let bgSidebar = Color(red: 0.059, green: 0.078, blue: 0.118)      // #0F141E
    static let cardSurface = Color(red: 0.082, green: 0.110, blue: 0.161)    // #151C29
    static let cardElevated = Color(red: 0.106, green: 0.141, blue: 0.204)   // #1B2434
    
    // Signature Prism Accents (Matches Icon)
    static let cyanAccent = Color(red: 0.220, green: 0.741, blue: 0.973)     // #38BDF8
    static let indigoAccent = Color(red: 0.388, green: 0.400, blue: 0.945)   // #6366F1
    static let emeraldStatus = Color(red: 0.063, green: 0.725, blue: 0.506)  // #10B981
    static let amberStatus = Color(red: 0.961, green: 0.620, blue: 0.043)    // #F59E0B
    static let roseDanger = Color(red: 0.957, green: 0.247, blue: 0.369)     // #F43F5E
    
    // Borders & Glows
    static let glassBorder = Color.white.opacity(0.08)
    static let glassHighlight = Color.white.opacity(0.14)
    
    static var prismGradient: LinearGradient {
        LinearGradient(
            colors: [cyanAccent, indigoAccent],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }
    
    static var subtleHeroGlow: LinearGradient {
        LinearGradient(
            colors: [
                cyanAccent.opacity(0.16),
                indigoAccent.opacity(0.10),
                cardSurface.opacity(0.95)
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }
}

// Custom Prism Emblem View (Used in Sidebar & Hero so Logo and UI are 100% unified)
struct PrismEmblemView: View {
    var size: CGFloat = 32
    var isActive: Bool = true
    
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
                .fill(ObsidianTheme.cardElevated)
                .overlay(
                    RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
                        .strokeBorder(
                            isActive ? AnyShapeStyle(ObsidianTheme.prismGradient) : AnyShapeStyle(ObsidianTheme.glassBorder),
                            lineWidth: 1.2
                        )
                )
            
            // 4 Geometric Prism Panes
            let paneSize = size * 0.24
            let gap = size * 0.05
            VStack(spacing: gap) {
                HStack(spacing: gap) {
                    RoundedRectangle(cornerRadius: paneSize * 0.25, style: .continuous)
                        .fill(isActive ? ObsidianTheme.cyanAccent : Color.white.opacity(0.35))
                        .frame(width: paneSize, height: paneSize)
                    RoundedRectangle(cornerRadius: paneSize * 0.25, style: .continuous)
                        .fill(isActive ? ObsidianTheme.cyanAccent.opacity(0.75) : Color.white.opacity(0.22))
                        .frame(width: paneSize, height: paneSize)
                }
                HStack(spacing: gap) {
                    RoundedRectangle(cornerRadius: paneSize * 0.25, style: .continuous)
                        .fill(isActive ? ObsidianTheme.indigoAccent.opacity(0.85) : Color.white.opacity(0.22))
                        .frame(width: paneSize, height: paneSize)
                    RoundedRectangle(cornerRadius: paneSize * 0.25, style: .continuous)
                        .fill(isActive ? ObsidianTheme.indigoAccent : Color.white.opacity(0.35))
                        .frame(width: paneSize, height: paneSize)
                }
            }
            .shadow(color: isActive ? ObsidianTheme.cyanAccent.opacity(0.45) : .clear, radius: 4)
        }
        .frame(width: size, height: size)
    }
}
