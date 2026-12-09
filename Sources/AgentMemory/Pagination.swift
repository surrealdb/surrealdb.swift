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

/// A list response: one page of rows beside its `page` block.
protocol PagedResponse {
    var page: PageMeta { get }
}

/// Fetches pages from the first one (`cursor` nil), following `page.nextCursor`
/// until a page has none, and returns their rows in order. Throws when the
/// server hands back a cursor it gave before, since the walk could then never
/// end. `collection` names the list in that error.
func collectPages<Page: PagedResponse, Row>(
    _ collection: String,
    rows: (Page) -> [Row],
    fetch: (_ cursor: String?) async throws -> Page
) async throws -> [Row] {
    var all: [Row] = []
    var cursor: String?
    var seen: Set<String> = []
    while true {
        let response = try await fetch(cursor)
        all += rows(response)
        guard let next = response.page.nextCursor, !next.isEmpty else { return all }
        guard seen.insert(next).inserted else {
            throw AgentMemoryError(
                kind: .base,
                status: 0,
                title: "Repeated pagination cursor",
                detail: "Agent Memory returned a repeated pagination cursor while walking `\(collection)`; the page walk cannot advance."
            )
        }
        cursor = next
    }
}
