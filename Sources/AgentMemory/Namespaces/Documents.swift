import Foundation

public struct DocumentsNamespace: Sendable {
    let transport: AgentMemoryTransport
    let contextId: String
    let base: String

    public let keywords: KeywordsNamespace

    init(transport: AgentMemoryTransport, contextId: String) {
        self.transport = transport
        self.contextId = contextId
        self.base = "\(Paths.endUserBase(contextId))/documents"
        self.keywords = KeywordsNamespace(transport: transport, contextId: contextId)
    }

    // MARK: - Upload and reprocess

    @discardableResult
    public func upload(
        file: AgentMemoryFile,
        title: String? = nil,
        source: String? = nil,
        scope: Scope? = nil,
        onBehalfOf: String? = nil
    ) async throws -> UploadResponse {
        let (data, filename, mime) = try file.read()
        let metadata = UploadMetadata(title: title, source: source, mimeType: mime, scopes: scopeMetadata(scope))
        var form = MultipartForm()
        try appendMetadata(metadata, to: &form)
        form.appendFile("file", filename: filename, mimeType: mime, data: data)
        let body = form.finalize()
        let (respData, _) = try await transport.uploadMultipart(
            base,
            method: "POST",
            body: body,
            contentType: form.contentType,
            extraHeaders: delegationHeaders(onBehalfOf)
        )
        return try await transport.decode(UploadResponse.self, from: respData)
    }

    @discardableResult
    public func replace(
        documentId: String,
        file: AgentMemoryFile,
        title: String? = nil,
        source: String? = nil,
        scope: Scope? = nil,
        onBehalfOf: String? = nil
    ) async throws -> UploadResponse {
        let (data, filename, mime) = try file.read()
        let metadata = UploadMetadata(title: title, source: source, mimeType: mime, scopes: scopeMetadata(scope))
        var form = MultipartForm()
        try appendMetadata(metadata, to: &form)
        form.appendFile("file", filename: filename, mimeType: mime, data: data)
        let body = form.finalize()
        let path = "\(base)/\(AgentMemoryTransport.quotePath(documentId))"
        let (respData, _) = try await transport.uploadMultipart(
            path,
            method: "PUT",
            body: body,
            contentType: form.contentType,
            extraHeaders: delegationHeaders(onBehalfOf)
        )
        return try await transport.decode(UploadResponse.self, from: respData)
    }

    /// Normalised scope clauses for the metadata part, or nil when the scope is
    /// empty so the field is omitted.
    private func scopeMetadata(_ scope: Scope?) -> [[String]]? {
        guard let clauses = scope?.clauses, !clauses.isEmpty else { return nil }
        return clauses
    }

    private func appendMetadata(_ metadata: UploadMetadata, to form: inout MultipartForm) throws {
        guard !metadata.isEmpty else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let jsonData = try encoder.encode(metadata)
        form.appendJSONField("metadata", jsonData: jsonData)
    }

    // MARK: - Read

    public func get(_ documentId: String, onBehalfOf: String? = nil) async throws -> Document {
        try await transport.get(
            "\(base)/\(AgentMemoryTransport.quotePath(documentId))",
            extraHeaders: delegationHeaders(onBehalfOf),
            as: Document.self
        )
    }

    public func raw(_ documentId: String, onBehalfOf: String? = nil) async throws -> Data {
        try await transport.rawBytes(
            "\(base)/\(AgentMemoryTransport.quotePath(documentId))/raw",
            extraHeaders: delegationHeaders(onBehalfOf)
        )
    }

    /// Lists one page of a document's chunks, in document order. Page with
    /// `limit` and `cursor`; `page` and `pageSize` are the older offset form,
    /// which the server refuses alongside `cursor`.
    public func chunks(
        _ documentId: String,
        limit: Int? = nil,
        cursor: String? = nil,
        count: Bool? = nil,
        page: Int? = nil,
        pageSize: Int? = nil,
        onBehalfOf: String? = nil
    ) async throws -> ChunkPage {
        let q = QueryItems.from([
            ("limit", limit),
            ("cursor", cursor),
            ("count", count),
            ("page", page),
            ("page_size", pageSize)
        ])
        return try await transport.get(
            "\(base)/\(AgentMemoryTransport.quotePath(documentId))/chunks",
            query: q,
            extraHeaders: delegationHeaders(onBehalfOf),
            as: ChunkPage.self
        )
    }

    /// Every chunk of a document, following `page.nextCursor` to the last page.
    public func allChunks(_ documentId: String, limit: Int? = nil, onBehalfOf: String? = nil) async throws -> [Chunk] {
        try await collectPages("chunks", rows: \.chunks) { cursor in
            try await chunks(documentId, limit: limit, cursor: cursor, onBehalfOf: onBehalfOf)
        }
    }

    public func keywordsFor(_ documentId: String, onBehalfOf: String? = nil) async throws -> [DocumentKeyword] {
        let path = "\(base)/\(AgentMemoryTransport.quotePath(documentId))/keywords"
        let resp = try await transport.get(path, extraHeaders: delegationHeaders(onBehalfOf), as: DocumentKeywordsResponse.self)
        return resp.keywords
    }

    /// Lists one page of documents. Page with `limit` and `cursor`; `page` and
    /// `pageSize` are the older offset form, which the server refuses
    /// alongside `cursor`.
    public func list(
        status: DocumentStatus? = nil,
        mimeType: String? = nil,
        limit: Int? = nil,
        cursor: String? = nil,
        count: Bool? = nil,
        page: Int? = nil,
        pageSize: Int? = nil,
        onBehalfOf: String? = nil
    ) async throws -> DocumentPage {
        let q = QueryItems.from([
            ("status", status?.rawValue),
            ("mime_type", mimeType),
            ("limit", limit),
            ("cursor", cursor),
            ("count", count),
            ("page", page),
            ("page_size", pageSize)
        ])
        return try await transport.get(base, query: q, extraHeaders: delegationHeaders(onBehalfOf), as: DocumentPage.self)
    }

    /// Every matching document, following `page.nextCursor` to the last page.
    public func listAll(
        status: DocumentStatus? = nil,
        mimeType: String? = nil,
        limit: Int? = nil,
        onBehalfOf: String? = nil
    ) async throws -> [Document] {
        try await collectPages("documents", rows: \.documents) { cursor in
            try await list(status: status, mimeType: mimeType, limit: limit, cursor: cursor, onBehalfOf: onBehalfOf)
        }
    }

    public func delete(_ documentId: String, onBehalfOf: String? = nil) async throws {
        try await transport.delete(
            "\(base)/\(AgentMemoryTransport.quotePath(documentId))",
            extraHeaders: delegationHeaders(onBehalfOf)
        )
    }

    // MARK: - Query

    public func query(
        _ query: String,
        mode: QueryMode? = nil,
        k: Int? = nil,
        threshold: Double? = nil,
        vectorWeight: Double? = nil,
        rrfK: Double? = nil,
        graphAlpha: Double? = nil,
        graphEdges: [GraphEdgeKind]? = nil,
        graphDepth: Int? = nil,
        expandGraph: Bool? = nil,
        decomposeQuery: Bool? = nil,
        useHyde: Bool? = nil,
        useReranker: Bool? = nil,
        filter: QueryFilter? = nil,
        location: DocGeoFilter? = nil,
        onBehalfOf: String? = nil
    ) async throws -> QueryResponse {
        var payload: [String: JSONValue] = ["query": .string(query)]
        if let mode { payload["mode"] = .string(mode.rawValue) }
        if let k { payload["k"] = .int(Int64(k)) }
        if let threshold { payload["threshold"] = .double(threshold) }
        if let vectorWeight { payload["vectorWeight"] = .double(vectorWeight) }
        if let rrfK { payload["rrfK"] = .double(rrfK) }
        if let graphAlpha { payload["graphAlpha"] = .double(graphAlpha) }
        if let graphEdges { payload["graphEdges"] = .array(graphEdges.map { .string($0.rawValue) }) }
        if let graphDepth { payload["graphDepth"] = .int(Int64(graphDepth)) }
        if let expandGraph { payload["expandGraph"] = .bool(expandGraph) }
        if let decomposeQuery { payload["decomposeQuery"] = .bool(decomposeQuery) }
        if let useHyde { payload["useHyde"] = .bool(useHyde) }
        if let useReranker { payload["useReranker"] = .bool(useReranker) }
        if let filter { payload["filter"] = try await transport.jsonValue(filter) }
        if let location { payload["location"] = try await transport.jsonValue(location) }
        let data = try JSONValue.encodeObject(payload)
        let (respData, _) = try await transport.request(
            method: "POST",
            path: "\(base)/query",
            jsonBody: data,
            extraHeaders: delegationHeaders(onBehalfOf),
            idempotent: true
        )
        return try await transport.decode(QueryResponse.self, from: respData)
    }

    public func recomputeLinks(onBehalfOf: String? = nil) async throws -> RecomputeLinksResponse {
        let data = try JSONValue.encodeObject([:])
        let (respData, _) = try await transport.request(
            method: "POST",
            path: "\(base)/recompute-links",
            jsonBody: data,
            extraHeaders: delegationHeaders(onBehalfOf)
        )
        return try await transport.decode(RecomputeLinksResponse.self, from: respData)
    }
}

// MARK: - Keywords

public struct KeywordsNamespace: Sendable {
    let transport: AgentMemoryTransport
    let base: String

    init(transport: AgentMemoryTransport, contextId: String) {
        self.transport = transport
        self.base = "\(Paths.endUserBase(contextId))/documents/keywords"
    }

    /// Lists one page of keywords. Page with `limit` and `cursor`; `page` and
    /// `pageSize` are the older offset form, which the server refuses
    /// alongside `cursor`.
    public func list(
        q: String? = nil,
        minDocumentCount: Int? = nil,
        sort: String? = nil,
        limit: Int? = nil,
        cursor: String? = nil,
        count: Bool? = nil,
        page: Int? = nil,
        pageSize: Int? = nil,
        onBehalfOf: String? = nil
    ) async throws -> KeywordPage {
        let qi = QueryItems.from([
            ("q", q),
            ("minDocumentCount", minDocumentCount),
            ("sort", sort),
            ("limit", limit),
            ("cursor", cursor),
            ("count", count),
            ("page", page),
            ("pageSize", pageSize)
        ])
        return try await transport.get(base, query: qi, extraHeaders: delegationHeaders(onBehalfOf), as: KeywordPage.self)
    }

    /// Every matching keyword, following `page.nextCursor` to the last page.
    public func listAll(
        q: String? = nil,
        minDocumentCount: Int? = nil,
        sort: String? = nil,
        limit: Int? = nil,
        onBehalfOf: String? = nil
    ) async throws -> [Keyword] {
        try await collectPages("keywords", rows: \.keywords) { cursor in
            try await list(q: q, minDocumentCount: minDocumentCount, sort: sort, limit: limit, cursor: cursor, onBehalfOf: onBehalfOf)
        }
    }

    public func search(_ query: String, k: Int? = nil, threshold: Double? = nil, onBehalfOf: String? = nil) async throws -> KeywordSearchResponse {
        var payload: [String: JSONValue] = ["query": .string(query)]
        if let k { payload["k"] = .int(Int64(k)) }
        if let threshold { payload["threshold"] = .double(threshold) }
        let data = try JSONValue.encodeObject(payload)
        let (respData, _) = try await transport.request(
            method: "POST",
            path: "\(base)/search",
            jsonBody: data,
            extraHeaders: delegationHeaders(onBehalfOf),
            idempotent: true
        )
        return try await transport.decode(KeywordSearchResponse.self, from: respData)
    }

    public func get(_ normalised: String, onBehalfOf: String? = nil) async throws -> KeywordDetail {
        try await transport.get(
            "\(base)/\(AgentMemoryTransport.quotePath(normalised))",
            extraHeaders: delegationHeaders(onBehalfOf),
            as: KeywordDetail.self
        )
    }
}
