import SwiftUI

struct UninstallerView: View {
    @Bindable var appState: AppState
    @State private var searchText = ""

    var body: some View {
        VStack(spacing: 16) {
            Spacer()
            Image(systemName: "shippingbox")
                .font(.system(size: 40))
                .foregroundStyle(.secondary)

            Text(String(localized: "App Uninstaller"))
                .font(.title3.weight(.semibold))

            Text(String(localized: "Select installed applications or drop an .app bundle here to inspect and move it and its leftovers to the Trash."))
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
            Spacer()
        }
        .padding()
        .searchable(text: $searchText, prompt: String(localized: "Search applications"))
        .navigationTitle(String(localized: "Uninstaller"))
    }
}
