import PuggleDBKit
import SwiftUI

extension DatabaseKind {
    /// The database's logo in the asset catalog.
    var logoName: String {
        "Database-" + rawValue
    }
}

/// A database's logo on a white badge. The logos are drawn for white backgrounds, so the badge keeps them true in dark
/// mode too.
struct DatabaseLogo: View {
    let kind: DatabaseKind
    var size: CGFloat = 64

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.22, style: .continuous)
        Image(kind.logoName)
            .resizable()
            .interpolation(.high)
            .scaledToFit()
            // Wide logos (a wordmark) get a little more of the width than tall ones get of the height.
            .padding(.horizontal, size * 0.1)
            .padding(.vertical, size * 0.16)
            .frame(width: size, height: size)
            .background(shape.fill(Color.white))
            .overlay(shape.strokeBorder(Color.black.opacity(0.08)))
            .shadow(color: .black.opacity(0.1), radius: 2, y: 1)
            .accessibilityHidden(true)
    }
}
