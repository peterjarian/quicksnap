import SwiftUI

/// A provider's registry icon on a rounded tile, like an app icon in a list.
/// Registry icons are single-color by spec, so the provider's brand color is applied here.
struct ProviderIconTile: View {
    let provider: AIProvider
    var size: CGFloat = 36
    /// Kept for call sites; selection is shown by the row, so the logo keeps its brand look.
    var selected = false
    @ObservedObject private var icons = ProviderIcons.shared

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.27, style: .continuous)
        let brand = ProviderBrand.color(provider.iconID)
        ZStack {
            shape.fill(brand.map { AnyShapeStyle($0.tint.opacity(0.16)) } ?? AnyShapeStyle(.primary.opacity(0.07)))
            if let img = icons.image(provider.iconID, remote: provider.acpAgent?.icon) {
                Image(nsImage: img)
                    .renderingMode(.template)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: size * 0.56, height: size * 0.56)
            } else {
                Text(provider.name.prefix(1).uppercased())
                    .font(.system(size: size * 0.45, weight: .semibold, design: .rounded))
            }
        }
        .foregroundStyle(brand?.style ?? AnyShapeStyle(.primary))
        .overlay(shape.strokeBorder((brand?.tint ?? .primary).opacity(brand == nil ? 0.08 : 0.22)))
        .frame(width: size, height: size)
    }
}

/// Brand colors for the logos. Only providers whose brand has a clear color are listed;
/// black-and-white brands (OpenAI, Cursor, GitHub, xAI, Block…) use the system text color.
enum ProviderBrand {
    struct Paint: Equatable {
        /// Solid color for the tile background and border.
        let tint: Color
        let colors: [Color]
        var style: AnyShapeStyle {
            colors.count > 1
                ? AnyShapeStyle(LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing))
                : AnyShapeStyle(tint)
        }
    }

    private static func hex(_ v: UInt32) -> Color {
        Color(red: Double((v >> 16) & 0xFF) / 255, green: Double((v >> 8) & 0xFF) / 255, blue: Double(v & 0xFF) / 255)
    }

    private static let table: [String: Paint] = [
        "claude-acp": Paint(tint: hex(0xD97757), colors: [hex(0xD97757)]),                    // Anthropic / Claude
        "gemini": Paint(tint: hex(0x4796E3), colors: [hex(0x4796E3), hex(0x9177C7), hex(0xCA6673)]), // Gemini sparkle
        "antigravity-acp": Paint(tint: hex(0x4285F4), colors: [hex(0x4285F4)]),               // Google
        "mistral-vibe": Paint(tint: hex(0xFA520F), colors: [hex(0xFFD800), hex(0xFA520F), hex(0xE10500)]), // Mistral
        "qwen-code": Paint(tint: hex(0x615CED), colors: [hex(0x615CED)]),                     // Qwen
        "kiro": Paint(tint: hex(0x9046FF), colors: [hex(0x9046FF)]),                          // Kiro
        "kilo": Paint(tint: hex(0xE8C400), colors: [hex(0xE8C400)]),                          // Kilo Code yellow (darkened to read on light)
        "bob": Paint(tint: hex(0x0F62FE), colors: [hex(0x0F62FE)]),                           // IBM
        "cortex-code": Paint(tint: hex(0x29B5E8), colors: [hex(0x29B5E8)]),                   // Snowflake
    ]

    static func color(_ iconID: String) -> Paint? { table[iconID] }
}
