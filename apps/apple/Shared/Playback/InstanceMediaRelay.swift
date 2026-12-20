import Foundation
import Network

// Native AVFoundation loads can apply system trust without consulting the
// asset delegate. For an approved private instance keep HTTPS in ServerClient.
// One loopback listener serves one lease. Its random path is independent of
// the server token, and clients cannot specify an upstream URL or headers.
@MainActor
final class InstanceMediaRelay {
    private let client: ServerClient
    private let channel: Int64
    private let token: String
    private let direct: Bool
    private let prefix = "/\(UUID().uuidString)/"
    private let listener: NWListener
    private var requests: [ObjectIdentifier: (NWConnection, Task<Void, Never>)] = [:]
    private var port: UInt16?
    private var failed = false
    private(set) var rejectedTrust = false

    init(client: ServerClient, channel: Int64, token: String, direct: Bool) throws {
        self.client = client
        self.channel = channel
        self.token = token
        self.direct = direct
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    func start() async throws -> URL {
        listener.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                guard let self else { return }
                switch state {
                case .ready: self.port = self.listener.port?.rawValue
                case .failed, .cancelled: self.failed = true
                default: break
                }
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            Task { @MainActor in
                guard let self, !self.failed, self.requests.count < 16 else {
                    connection.cancel()
                    return
                }
                self.accept(connection)
            }
        }
        listener.start(queue: .main)
        let deadline = ContinuousClock.now + .seconds(5)
        while port == nil && !failed && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let name = direct ? "source.mp4" : "index.m3u8"
        guard let port, let url = URL(string: "http://127.0.0.1:\(port)\(prefix)\(name)") else {
            throw PlaybackProblem.player
        }
        return url
    }

    func stop() {
        failed = true
        listener.cancel()
        for (connection, task) in requests.values {
            task.cancel()
            connection.cancel()
        }
        requests.removeAll()
    }

    private func accept(_ connection: NWConnection) {
        let id = ObjectIdentifier(connection)
        connection.start(queue: .main)
        let task = Task {
            defer {
                requests[id] = nil
                connection.cancel()
            }
            do {
                let timeout = Task {
                    try await Task.sleep(for: .seconds(10))
                    connection.cancel()
                }
                defer { timeout.cancel() }
                let request = try await Self.readRequest(connection)
                timeout.cancel()
                try Task.checkCancellation()
                try await respond(request, on: connection)
            } catch {
                if ServerConnectionError.isCertificateFailure(error) { rejectedTrust = true }
                // A failed upstream read terminates this connection. Never
                // redirect AVPlayer to the credential-bearing server URL.
            }
        }
        requests[id] = (connection, task)
    }

    private static func readRequest(_ connection: NWConnection) async throws -> [String] {
        var input = Data()
        while input.count < 16_384 {
            let bytes: Data = try await withCheckedThrowingContinuation { continuation in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, _ in
                    if let data, !data.isEmpty { continuation.resume(returning: data) }
                    else { continuation.resume(throwing: PlaybackProblem.invalidMedia) }
                }
            }
            input.append(bytes)
            if let request = String(data: input, encoding: .utf8), request.hasSuffix("\r\n\r\n") {
                return request.components(separatedBy: "\r\n")
            }
        }
        throw PlaybackProblem.invalidMedia
    }

    private static func send(_ data: Data, on connection: NWConnection) async throws {
        try Task.checkCancellation()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            })
        }
    }

    private func respond(_ lines: [String], on connection: NWConnection) async throws {
        let fields = lines[0].split(separator: " ")
        guard fields.count == 3, fields[0] == "GET" || fields[0] == "HEAD",
              fields[1].hasPrefix(prefix) else { throw PlaybackProblem.invalidMedia }
        let name = String(fields[1].dropFirst(prefix.count))
        let head = fields[0] == "HEAD"
        let ranges = lines.filter { $0.lowercased().hasPrefix("range:") }
        guard ranges.count <= 1 else { throw PlaybackProblem.invalidMedia }
        let range = ranges.first.map { String($0.dropFirst(6)).trimmingCharacters(in: .whitespaces) }
        let validHLS = name.wholeMatch(of: #/(index\.m3u8|stream-[0-9]\.m3u8|segment-([0-9]-)?[0-9]{9}\.ts)/#) != nil
        guard direct ? name == "source.mp4" : validHLS,
              var parts = URLComponents(url: client.origin, resolvingAgainstBaseURL: false)
        else { throw PlaybackProblem.invalidMedia }
        parts.path = "/media/\(channel)/" + (direct ? "source" : name)
        parts.queryItems = [URLQueryItem(name: "token", value: token)]
        guard let url = parts.url else { throw PlaybackProblem.invalidMedia }
        if direct {
            try await movie(url, range: range, head: head, on: connection)
            return
        }
        let (data, response) = try await client.mediaData(url)
        guard response.statusCode == 200 else { throw PlaybackProblem.invalidMedia }
        let playlist = name.hasSuffix(".m3u8")
        let payload = playlist ? try ScopedPlaylist.rewrite(data, token: token) : data
        let mime = playlist ? "application/vnd.apple.mpegurl" : "video/mp2t"
        let header = "HTTP/1.1 200 OK\r\nContent-Type: \(mime)\r\nContent-Length: \(payload.count)\r\n"
        try await Self.send(Data((header + "Cache-Control: no-store\r\nConnection: close\r\n\r\n").utf8), on: connection)
        if !head { try await Self.send(payload, on: connection) }
    }

    // AVPlayer can request the remainder of a multi-GB movie. Fetch one
    // bounded range at a time with backpressure from the local socket.
    private func movie(_ url: URL, range: String?, head: Bool, on connection: NWConnection) async throws {
        let request = try MediaRange(header: range)
        let (first, response) = try await client.mediaData(url, headers: ["Range": request.firstRequest])
        guard response.statusCode == 206, let content = response.value(forHTTPHeaderField: "Content-Range")
        else { throw PlaybackProblem.invalidMedia }
        let span = try request.resolve(contentRange: content, count: first.count)
        var header = range == nil ? "HTTP/1.1 200 OK\r\n" : "HTTP/1.1 206 Partial Content\r\n"
        if range != nil { header += "Content-Range: bytes \(span.start)-\(span.end)/\(span.total)\r\n" }
        header += "Content-Type: video/mp4\r\nContent-Length: \(span.end - span.start + 1)\r\n"
        header += "Accept-Ranges: bytes\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
        try await Self.send(Data(header.utf8), on: connection)
        if head { return }
        try await Self.send(first, on: connection)
        var start = span.firstEnd + 1
        while start <= span.end {
            try Task.checkCancellation()
            let end = start + min(span.end - start, MediaRange.chunkSize - 1)
            let (bytes, reply) = try await client.mediaData(url, headers: ["Range": "bytes=\(start)-\(end)"])
            guard reply.statusCode == 206, Int64(bytes.count) == end - start + 1,
                  reply.value(forHTTPHeaderField: "Content-Range") == "bytes \(start)-\(end)/\(span.total)"
            else { throw PlaybackProblem.invalidMedia }
            try await Self.send(bytes, on: connection)
            start = end + 1
        }
    }
}
