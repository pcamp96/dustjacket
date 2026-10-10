import SwiftUI
import SwiftData

@main
struct DustjacketApp: App {
    let graphQLClient: GraphQLClient
    let hardcoverService: HardcoverService

    init() {
        // Cover images are fetched with AsyncImage, which uses URLCache.shared. A larger cache keeps
        // library scrolling smooth without a third-party image library.
        URLCache.shared = URLCache(
            memoryCapacity: 50 * 1024 * 1024,
            diskCapacity: 200 * 1024 * 1024
        )

        let client = GraphQLClient(
            tokenProvider: { KeychainManager.loadToken() }
        )
        self.graphQLClient = client
        self.hardcoverService = HardcoverService(client: client)
    }

    var body: some Scene {
        WindowGroup {
            RootView(hardcoverService: hardcoverService)
        }
        .modelContainer(for: [
            CachedBook.self,
            CachedEdition.self,
            CachedListEdition.self,
            PendingMutation.self,
            PendingEditionImportRecord.self
        ])
    }
}
