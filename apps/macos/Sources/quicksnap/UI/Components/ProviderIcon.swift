import SwiftUI

/// A provider's registry icon on a rounded tile, like an app icon in a list.
struct ProviderIconTile: View {
    let provider: AIProvider
    var size: CGFloat = 36
    var selected = false
    @ObservedObject private var icons = ProviderIcons.shared

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.27, style: .continuous)
        ZStack {
            shape.fill(selected ? AnyShapeStyle(Color.accentColor.gradient) : AnyShapeStyle(.primary.opacity(0.07)))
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
        .foregroundStyle(selected ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
        .overlay(shape.strokeBorder(.primary.opacity(selected ? 0 : 0.08)))
        .frame(width: size, height: size)
    }
}
