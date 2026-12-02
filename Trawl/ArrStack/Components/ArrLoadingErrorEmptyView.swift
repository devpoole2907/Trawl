import SwiftUI

struct ArrLoadingErrorEmptyView<Content: View>: View {
    let isLoading: Bool
    let error: String?
    let isEmpty: Bool
    let emptyTitle: LocalizedStringKey
    let emptyIcon: String
    let emptyDescription: LocalizedStringKey?
    let searchText: String?
    let onRetry: (() async -> Void)?
    let content: Content

    init(
        isLoading: Bool,
        error: String?,
        isEmpty: Bool,
        emptyTitle: LocalizedStringKey,
        emptyIcon: String,
        emptyDescription: LocalizedStringKey?,
        searchText: String? = nil,
        onRetry: (() async -> Void)?,
        @ViewBuilder content: () -> Content
    ) {
        self.isLoading = isLoading
        self.error = error
        self.isEmpty = isEmpty
        self.emptyTitle = emptyTitle
        self.emptyIcon = emptyIcon
        self.emptyDescription = emptyDescription
        self.searchText = searchText
        self.onRetry = onRetry
        self.content = content()
    }

    var body: some View {
        // The three states below stand in for the whole screen, so each brings its
        // own scroll view; without one the navigation bar paints a solid background.
        if isLoading && isEmpty {
            TrawlInitialLoadingView()
                .screenFillingListState()
        } else if let error, isEmpty {
            ServiceErrorView(title: "Failed to Load", message: error, onRetry: onRetry)
                .screenFillingListState()
        } else if isEmpty {
            let query = searchText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if query.isEmpty {
                ContentUnavailableView {
                    Label(emptyTitle, systemImage: emptyIcon)
                } description: {
                    if let emptyDescription {
                        Text(emptyDescription)
                    }
                }
                .scrollableUnavailableState()
            } else {
                ContentUnavailableView.search(text: query)
                    .scrollableUnavailableState()
            }
        } else {
            VStack(spacing: 0) {
                if let error {
                    ServiceErrorView(title: "Failed to Refresh", message: error, hasContent: true, onRetry: onRetry)
                }
                content
            }
        }
    }
}
