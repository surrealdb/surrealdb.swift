import Foundation

/// Where a page sits in a listing, returned beside the rows of every list.
///
/// `nextCursor` is the only reliable end-of-walk signal: it is absent on the
/// last page. A page can hold fewer rows than its limit while more remain.
public struct PageMeta: Sendable, Codable, Equatable {
    /// Whether a further page exists.
    public let hasMore: Bool
    /// Token for the next page; absent on the last page.
    public let nextCursor: String?
    /// Total rows matching the filters, present only when the request asked
    /// for it with `count: true`.
    public let totalSize: Int?
}
