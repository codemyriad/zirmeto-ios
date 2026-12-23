import SwiftUI

/// The shared Starred filter empty state. An empty library, a search that found nothing and a library
/// that could not be opened are the Library's banners (LIB_EMPTY, LIB_NO_MATCH, LIB_UNAVAILABLE), as on Android.
struct NoStarredState: View {
    @ScaledMetric(relativeTo: .title2) private var iconSize: CGFloat = 28

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "star")
                .font(.system(size: iconSize, weight: .regular))
                .foregroundStyle(Color.ink2)
                .accessibilityHidden(true)
            Text(LibraryPhase1Copy.starredEmpty)
                .font(.system(.title2))
                .foregroundStyle(Color.ink)
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 56)
        .padding(.bottom, 22)
    }
}
