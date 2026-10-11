import Foundation

/// Links from widgets into the app. `dustjacket://book/<id>` opens that book's detail screen.
/// Compiled into the app and the widget extension, so it must not depend on app-only types.
enum DustjacketDeepLink {
    static let scheme = "dustjacket"
    static let bookHost = "book"

    static func bookURL(id: Int) -> URL {
        URL(string: "\(scheme)://\(bookHost)/\(id)")!
    }

    /// The book id in a `dustjacket://book/<id>` URL, or nil for any other URL.
    static func bookID(from url: URL) -> Int? {
        guard url.scheme == scheme, url.host == bookHost else { return nil }
        return Int(url.lastPathComponent)
    }
}
