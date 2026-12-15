import Foundation

// MARK: - Scopes

public struct ScopesNamespace: Sendable {
    let transport: AgentMemoryTransport
    let contextId: String
    let base: String

    init(transport: AgentMemoryTransport, contextId: String) {
        self.transport = transport
        self.contextId = contextId
        self.base = "\(Paths.endUserBase(contextId))/scopes"
    }

    /// Lists one page of registered scope nodes. A page can hold fewer than
    /// `limit` nodes while more remain, because nodes the caller has no grant
    /// over are dropped after the page is bounded: follow `page.nextCursor`
    /// rather than stopping at a short page, or call `listAll`.
    public func list(limit: Int? = nil, cursor: String? = nil, onBehalfOf: String? = nil) async throws -> ScopeListResponse {
        let q = QueryItems.from([("limit", limit), ("cursor", cursor)])
        return try await transport.get(base, query: q, extraHeaders: delegationHeaders(onBehalfOf), as: ScopeListResponse.self)
    }

    /// Every registered scope node, following `page.nextCursor` to the last page.
    public func listAll(limit: Int? = nil, onBehalfOf: String? = nil) async throws -> [ScopeNode] {
        try await collectPages("scopes", rows: \.scopes) { cursor in
            try await list(limit: limit, cursor: cursor, onBehalfOf: onBehalfOf)
        }
    }

    @discardableResult
    public func register(
        path: String,
        displayName: String? = nil,
        description: String? = nil,
        onBehalfOf: String? = nil
    ) async throws -> ScopeNode {
        var payload: [String: JSONValue] = ["path": .string(path)]
        if let displayName { payload["displayName"] = .string(displayName) }
        if let description { payload["description"] = .string(description) }
        let data = try JSONValue.encodeObject(payload)
        let (respData, _) = try await transport.request(
            method: "POST",
            path: base,
            jsonBody: data,
            extraHeaders: delegationHeaders(onBehalfOf)
        )
        return try await transport.decode(ScopeNode.self, from: respData)
    }

    public func delete(path: String, onBehalfOf: String? = nil) async throws {
        let q = QueryItems.from([("path", path)])
        _ = try await transport.request(method: "DELETE", path: base, query: q, extraHeaders: delegationHeaders(onBehalfOf))
    }

    @discardableResult
    public func forget(path: String? = nil, onBehalfOf: String? = nil) async throws -> ForgetScopeResult {
        var payload: [String: JSONValue] = [:]
        if let path { payload["path"] = .string(path) }
        let data = try JSONValue.encodeObject(payload)
        let (respData, _) = try await transport.request(
            method: "POST",
            path: "\(base)/forget",
            jsonBody: data,
            extraHeaders: delegationHeaders(onBehalfOf)
        )
        return try await transport.decode(ForgetScopeResult.self, from: respData)
    }

    /// Grants verbs on scope paths to a subject. This endpoint is a server-side
    /// stub today and currently returns `501 Not Implemented`.
    public func grant(subject: String? = nil, grants: [String: [String]], onBehalfOf: String? = nil) async throws {
        var payload: [String: JSONValue] = [
            "grants": .object(grants.mapValues { .array($0.map { .string($0) }) })
        ]
        if let subject { payload["subject"] = .string(subject) }
        let data = try JSONValue.encodeObject(payload)
        let path = "\(Paths.endUserBase(contextId))/scope-grants"
        _ = try await transport.request(method: "POST", path: path, jsonBody: data, extraHeaders: delegationHeaders(onBehalfOf))
    }
}

// MARK: - Principals

public struct PrincipalsNamespace: Sendable {
    let transport: AgentMemoryTransport
    let base: String

    init(transport: AgentMemoryTransport, contextId: String) {
        self.transport = transport
        self.base = "\(Paths.endUserBase(contextId))/principals"
    }

    /// Lists one page of the context's principals. `count: true` also returns
    /// `page.totalSize`, at the cost of counting every match.
    public func list(limit: Int? = nil, cursor: String? = nil, count: Bool? = nil, onBehalfOf: String? = nil) async throws -> PrincipalListResponse {
        let q = QueryItems.from([("limit", limit), ("cursor", cursor), ("count", count)])
        return try await transport.get(base, query: q, extraHeaders: delegationHeaders(onBehalfOf), as: PrincipalListResponse.self)
    }

    /// Every principal in the context, following `page.nextCursor` to the last page.
    public func listAll(limit: Int? = nil, onBehalfOf: String? = nil) async throws -> [Principal] {
        try await collectPages("principals", rows: \.principals) { cursor in
            try await list(limit: limit, cursor: cursor, onBehalfOf: onBehalfOf)
        }
    }

    public func get(_ principalId: String, onBehalfOf: String? = nil) async throws -> Principal {
        try await transport.get("\(base)/\(AgentMemoryTransport.quotePath(principalId))", extraHeaders: delegationHeaders(onBehalfOf), as: Principal.self)
    }

    public func effective(principalId: String, path: String, asOf: String? = nil, onBehalfOf: String? = nil) async throws -> EffectiveGrants {
        let q = QueryItems.from([("path", path), ("asOf", asOf)])
        let url = "\(base)/\(AgentMemoryTransport.quotePath(principalId))/effective"
        return try await transport.get(url, query: q, extraHeaders: delegationHeaders(onBehalfOf), as: EffectiveGrants.self)
    }

    @discardableResult
    public func grant(principalId: String, path: String, verbs: [String], onBehalfOf: String? = nil) async throws -> Principal {
        try await mutateGrant(method: "POST", principalId: principalId, path: path, verbs: verbs, onBehalfOf: onBehalfOf)
    }

    @discardableResult
    public func revoke(principalId: String, path: String, verbs: [String], onBehalfOf: String? = nil) async throws -> Principal {
        try await mutateGrant(method: "DELETE", principalId: principalId, path: path, verbs: verbs, onBehalfOf: onBehalfOf)
    }

    private func mutateGrant(method: String, principalId: String, path: String, verbs: [String], onBehalfOf: String?) async throws -> Principal {
        let payload: [String: JSONValue] = [
            "path": .string(path),
            "verbs": .array(verbs.map { .string($0) })
        ]
        let data = try JSONValue.encodeObject(payload)
        let url = "\(base)/\(AgentMemoryTransport.quotePath(principalId))/grants"
        let (respData, _) = try await transport.request(method: method, path: url, jsonBody: data, extraHeaders: delegationHeaders(onBehalfOf))
        return try await transport.decode(Principal.self, from: respData)
    }
}
