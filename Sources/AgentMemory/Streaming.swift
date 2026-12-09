import Foundation

/// One incremental frame of a streamed chat response.
public struct ChatChunk: Sendable, Equatable {
    /// Newly generated text for this frame. Empty on the terminal frame.
    public let delta: String
    public let traceId: String?
    public let sessionId: String?
    /// `true` on the final frame of the stream.
    public let done: Bool
    /// The raw decoded frame payload, when it was JSON.
    public let raw: JSONValue?

    public init(delta: String = "", traceId: String? = nil, sessionId: String? = nil, done: Bool = false, raw: JSONValue? = nil) {
        self.delta = delta
        self.traceId = traceId
        self.sessionId = sessionId
        self.done = done
        self.raw = raw
    }
}

/// Calls `body` with each line of `bytes` as soon as its `\n` arrives, without
/// the `\n` or one `\r` before it, and with the last line when the bytes end
/// without a `\n`. Empty lines are passed on, because a blank line ends a
/// Server-Sent Events frame. Only `\n` ends a line: other line separators, such
/// as U+2028 inside a JSON string, stay part of it.
func forEachLine<Bytes: AsyncSequence>(
    of bytes: Bytes,
    _ body: (String) -> Void
) async throws where Bytes.Element == UInt8 {
    var line: [UInt8] = []
    for try await byte in bytes {
        guard byte == UInt8(ascii: "\n") else {
            line.append(byte)
            continue
        }
        if line.last == UInt8(ascii: "\r") { line.removeLast() }
        body(String(decoding: line, as: UTF8.self))
        line.removeAll(keepingCapacity: true)
    }
    if !line.isEmpty { body(String(decoding: line, as: UTF8.self)) }
}

/// Incremental Server-Sent Events parser that turns a line stream into
/// `ChatChunk` values. Mirrors the framing used by the Agent Memory chat endpoint:
/// `event:` and `data:` fields accumulate until a blank line dispatches a frame.
struct SSEParser {
    private var event: String?
    private var dataLines: [String] = []

    /// Feeds one line (without its trailing newline) and returns a chunk when a
    /// complete frame has been seen.
    mutating func consume(_ rawLine: String) -> ChatChunk? {
        let line = rawLine.hasSuffix("\r") ? String(rawLine.dropLast()) : rawLine

        if line.isEmpty {
            guard !dataLines.isEmpty else {
                event = nil
                return nil
            }
            let chunk = Self.frame(event: event, payload: dataLines.joined(separator: "\n"))
            event = nil
            dataLines = []
            return chunk
        }

        if line.hasPrefix(":") {
            return nil
        }
        if line.hasPrefix("event:") {
            event = String(line.dropFirst("event:".count)).trimmingCharacters(in: .whitespaces)
        } else if line.hasPrefix("data:") {
            var value = String(line.dropFirst("data:".count))
            if value.hasPrefix(" ") { value.removeFirst() }
            dataLines.append(value)
        }
        return nil
    }

    /// Dispatches any buffered frame at end of stream.
    mutating func flush() -> ChatChunk? {
        guard !dataLines.isEmpty else { return nil }
        let chunk = Self.frame(event: event, payload: dataLines.joined(separator: "\n"))
        event = nil
        dataLines = []
        return chunk
    }

    private static func frame(event: String?, payload: String) -> ChatChunk {
        if payload == "[DONE]" {
            return ChatChunk(done: true)
        }
        guard
            let data = payload.data(using: .utf8),
            let json = try? JSONDecoder().decode(JSONValue.self, from: data),
            case .object(let obj) = json
        else {
            return ChatChunk(delta: payload)
        }

        let traceId = obj["traceId"]?.asString ?? obj["trace_id"]?.asString
        let sessionId = obj["sessionId"]?.asString ?? obj["session_id"]?.asString
        let isDone = event == "done" || (obj["done"]?.asBool ?? false)
        if isDone {
            return ChatChunk(delta: "", traceId: traceId, sessionId: sessionId, done: true, raw: json)
        }
        // The chat stream labels its token frames `text`; `delta` and `token`
        // are the shapes other streaming endpoints use.
        let delta = obj["delta"]?.asString ?? obj["token"]?.asString ?? obj["text"]?.asString ?? ""
        return ChatChunk(delta: delta, traceId: traceId, sessionId: sessionId, done: false, raw: json)
    }
}
