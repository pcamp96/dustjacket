import XCTest
@testable import Dustjacket

@MainActor
final class DiscoverModelTests: XCTestCase {
    func testTrendingLoadsOnceWhileFresh() async {
        let service = TestHardcoverService()
        service.trendingResult = [HardcoverTrendingBook(book: makeBookModel(id: 5, title: "Trending"), users_count: nil)]
        let model = DiscoverModel()
        XCTAssertFalse(model.hasLoaded)

        await model.loadIfNeeded(service: service)
        XCTAssertEqual(model.trending.map(\.id), [5])
        XCTAssertTrue(model.hasLoaded)

        service.trendingResult = []
        await model.loadIfNeeded(service: service)
        XCTAssertEqual(model.trending.map(\.id), [5], "Still fresh")
        await model.loadIfNeeded(service: service, now: .now.addingTimeInterval(DiscoverModel.freshness + 1))
        XCTAssertTrue(model.trending.isEmpty)
        XCTAssertFalse(model.loadFailed)
    }

    func testAFailedLoadIsTriedAgainAndKeepsTheBooksShown() async {
        let service = TestHardcoverService()
        service.trendingError = URLError(.notConnectedToInternet)
        let model = DiscoverModel()
        await model.loadIfNeeded(service: service)
        XCTAssertTrue(model.loadFailed)

        service.trendingError = nil
        service.trendingResult = [HardcoverTrendingBook(book: makeBookModel(id: 5), users_count: nil)]
        await model.loadIfNeeded(service: service)
        XCTAssertFalse(model.loadFailed)

        service.trendingError = URLError(.notConnectedToInternet)
        await model.load(service: service)
        XCTAssertEqual(model.trending.map(\.id), [5])
    }
}
