import SwiftUI

/// The two searches a show, a film, a season or an episode offers - let the server
/// pick, or pick a release yourself - as one row of two buttons.
///
/// The same two actions used to come in three layouts: tall rows with subtitles
/// on a show or a film, this bar on a season, and a stack in Up Next. The tall
/// rows were the longest and said the least, so every detail screen now uses the
/// season's bar. Short labels are what let the two sit side by side: "Automatic
/// Search" and "Interactive Search" hyphenated mid-word at half an iPhone's width.
struct ArrSearchButtonBar: View {
    /// "Search Series", "Search Movie", "Search Season", "Search Episode".
    let searchTitle: LocalizedStringKey
    var isSearching = false
    var isPickReleaseDisabled = false
    /// The buttons are `<prefix>-search` and `<prefix>-pick-release`.
    let identifierPrefix: String
    let onSearch: () -> Void
    let onPickRelease: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onSearch) {
                HStack(spacing: 6) {
                    if isSearching {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "magnifyingglass")
                    }
                    Text(searchTitle)
                }
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4)
            }
            .buttonStyle(.glass)
            .disabled(isSearching)
            .accessibilityIdentifier("\(identifierPrefix)-search")

            Button(action: onPickRelease) {
                Label("Pick Release", systemImage: "person.fill")
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 4)
            }
            .buttonStyle(.glass)
            .disabled(isPickReleaseDisabled)
            .accessibilityIdentifier("\(identifierPrefix)-pick-release")
        }
    }
}

/// A full-width glass search row with a subtitle: Season Details, the Radarr movie
/// search screen, and the Bazarr subtitle searches. The show, film and episode
/// pages use `ArrSearchButtonBar` instead.
///
/// These rows are stacked vertically, one per action, rather than placed side by
/// side: two of them in a single row on an iPhone left each one about 150pt wide,
/// which hyphenated their long titles mid-word and cut the subtitle off.
struct ArrSearchActionRow: View {
    let title: LocalizedStringKey
    let subtitle: LocalizedStringKey
    let systemImage: String
    var isLoading: Bool = false
    var trailingSystemImage: String = "arrow.right"
    var accentColor: Color = .purple

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: systemImage)
                .font(.headline)
                .foregroundStyle(accentColor)
                .frame(width: 22)
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)

                Text(subtitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            if isLoading {
                ProgressView()
                    .controlSize(.small)
                    .tint(.white)
                    .frame(width: 18, height: 18)
            } else {
                Image(systemName: trailingSystemImage)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .frame(width: 18, height: 18)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .contentShape(Rectangle())
        .glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: 16))
    }
}

#Preview("Search actions") {
    VStack(spacing: 12) {
        ArrSearchActionRow(
            title: "Automatic Search",
            subtitle: "Search all monitored episodes",
            systemImage: "magnifyingglass",
            isLoading: true
        )
        ArrSearchActionRow(
            title: "Interactive Search",
            subtitle: "Pick a release",
            systemImage: "person.fill",
            trailingSystemImage: "arrow.up.forward.square",
            accentColor: .orange
        )
    }
    .padding()
    .background(.black)
}
