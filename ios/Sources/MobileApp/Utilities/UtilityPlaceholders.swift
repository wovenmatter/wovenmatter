import SwiftUI

// Stand-ins until each page lands.

struct DatabasesPage: View {
    @Bindable var model: MobileModel

    var body: some View { UtilityPlaceholder(title: "Databases") }
}

struct UsagePage: View {
    @Bindable var model: MobileModel

    var body: some View { UtilityPlaceholder(title: "Usage") }
}

private struct UtilityPlaceholder: View {
    let title: String

    var body: some View {
        Text("Coming to this device soon.")
            .font(.callout)
            .foregroundStyle(WovenPalette.mutedForeground)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
    }
}
