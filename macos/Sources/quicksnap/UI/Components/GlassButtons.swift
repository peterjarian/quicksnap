import SwiftUI

extension View {
    /// Push buttons as Liquid Glass on macOS 26+, plain bordered before that. Applied once at
    /// a window's root so every button matches, including the default (↩) one, which would
    /// otherwise get a solid accent fill. Buttons that set their own style keep it.
    /// `Link`s pick this style up too, so links that should look like links set `.buttonStyle(.link)`.
    @ViewBuilder func glassButtons() -> some View {
        if #available(macOS 26, *) {
            self.buttonStyle(.glass)
        } else {
            self.buttonStyle(.bordered)
        }
    }
}
