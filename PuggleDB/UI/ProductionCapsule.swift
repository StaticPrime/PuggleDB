import SwiftUI

/// “Production”, white on red: the connection is a production one, so PuggleDB confirms changes there first. A window says
/// it once, in the header of each tab on that connection (and the sheets that change it say it too), in the same red in
/// both appearances (`Theme.productionFill`, 5.8:1 with white).
struct ProductionCapsule: View {
    /// What it says: “Production”, or “Prod” in a bar short of room.
    var text = "Production"
    /// What PuggleDB asks first on the connection, for the help tag.
    var help = "A production connection: PuggleDB asks before every change."

    var body: some View {
        Text(text)
            .font(.db(10.5, .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(Theme.productionFill))
            .fixedSize()
            .help(help)
            .accessibilityLabel("Production connection")
    }
}
