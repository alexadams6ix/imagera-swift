import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// A client for the Imagera API: pictures, video, voice, music and 3D from one key.
///
///     let imagera = ImageraClient(apiKey: key)
///     let result = try await imagera.run("seedream-5-5", input: ["prompt": "a paper boat"])
///     print(result.allFiles[0].url)
public struct ImageraClient: Sendable {
    public static let defaultBaseURL = URL(string: "https://api.imagera.ai")!

    private let baseURL: URL
    private let headers: [String: String]
    private let session: URLSession

    /// - Parameter apiKey: A key from https://platform.imagera.ai/keys. Use it on a server, in a command line tool or in
    ///   an app only you run. A key inside an app that you give to others can be read out of it: use `init(proxy:)` there.
    public init(apiKey: String, session: URLSession = .shared) {
        self.init(baseURL: Self.defaultBaseURL, headers: ["Authorization": "Bearer \(apiKey)"], session: session)
    }

    /// For apps: talks to a server of yours, which adds the key and passes the call on to https://api.imagera.ai.
    /// - Parameter headers: What your server needs to know who is calling, such as a session token.
    public init(proxy: URL, headers: [String: String] = [:], session: URLSession = .shared) {
        self.init(baseURL: proxy, headers: headers, session: session)
    }

    private init(baseURL: URL, headers: [String: String], session: URLSession) {
        self.baseURL = baseURL
        self.headers = headers
        self.session = session
    }

    // MARK: Models and prices

    /// The catalog, without input schemas.
    /// - Parameter outputType: `image`, `video`, `audio` or `model3d`.
    public func models(outputType: String? = nil) async throws -> [Model] {
        struct Page: Decodable { let data: [Model] }
        let query = outputType.map { [URLQueryItem(name: "output_type", value: $0)] } ?? []
        let page: Page = try await send("GET", "v1/models", query: query)
        return page.data
    }

    /// One model with the JSON Schema of its input.
    public func model(_ id: String) async throws -> Model {
        try await send("GET", "v1/models/\(try segment(id))")
    }

    /// The price of a run, and the most it can cost. Send the same input as to `run`. Nothing runs and nothing is charged.
    public func estimate(_ model: String, input: ModelInput) async throws -> Estimate {
        try await send("POST", "v1/estimate/\(try segment(model))", body: input)
    }

    // MARK: Runs

    /// Starts a run and waits for its files.
    /// - Parameters:
    ///   - timeout: Seconds to wait. Afterwards `ImageraError.timedOut` carries the request id, and the run goes on.
    ///   - idempotencyKey: See `submit`. Pass one of your own and keep it, if you want to call again after an error without
    ///     paying twice.
    public func run(
        _ model: String, input: ModelInput, timeout: TimeInterval = 900, idempotencyKey: String = UUID().uuidString
    ) async throws -> Generation {
        let started = Date()
        var generation = try await submitAgainIfLost(model, input: input, idempotencyKey: idempotencyKey)
        var pause = 1.0
        while true {
            switch generation.status {
            case .completed:
                do {
                    return try await result(generation.requestId)
                } catch where Self.mayPass(error) {
                    break  // The run is done and paid. Its files are asked for again.
                }
            case .failed, .cancelled: throw ImageraError.notCompleted(generation)
            case .queued, .running: break
            }
            if Date().timeIntervalSince(started) + pause > timeout {
                throw ImageraError.timedOut(requestId: generation.requestId)
            }
            try await Task.sleep(nanoseconds: UInt64(pause * 1_000_000_000))
            pause = min(pause * 1.5, 8)
            do {
                generation = try await status(generation.requestId)
            } catch where Self.mayPass(error) {
                continue  // One lost answer must not lose a run that is being paid for.
            }
        }
    }

    /// The idempotency key stays the same, so a repeat finds the run that already started.
    private func submitAgainIfLost(
        _ model: String, input: ModelInput, idempotencyKey: String
    ) async throws -> Generation {
        for pause in [1, 3] as [UInt64] {
            do {
                return try await submit(model, input: input, idempotencyKey: idempotencyKey)
            } catch where Self.mayPass(error) {
                try await Task.sleep(nanoseconds: pause * 1_000_000_000)
            }
        }
        return try await submit(model, input: input, idempotencyKey: idempotencyKey)
    }

    /// A lost connection, a busy moment or a server error. A spending limit does not pass by waiting.
    /// A conflict means that the first try is still being accepted, so the run is there in a moment.
    private static func mayPass(_ error: Error) -> Bool {
        switch error {
        case ImageraError.api(_, "idempotency_conflict", _), ImageraError.api(_, "request_not_ready", _): return true
        case ImageraError.api(let status, let code, _): return status >= 500 || (status == 429 && code != "spend_limit_exceeded")
        case let error as URLError: return error.code != .cancelled
        default: return false
        }
    }

    /// Starts a run and returns at once.
    /// - Parameter idempotencyKey: Makes a repeat safe. If a call ends without an answer, send it again with the same key
    ///   and the same input: you get the run that already started, not a second one.
    public func submit(
        _ model: String, input: ModelInput, idempotencyKey: String = UUID().uuidString
    ) async throws -> Generation {
        try await send(
            "POST", "v1/queue/\(try segment(model))", body: input, extraHeaders: ["Idempotency-Key": idempotencyKey])
    }

    /// The state of a run, without its files.
    public func status(_ requestId: String) async throws -> Generation {
        try await send("GET", "v1/queue/requests/\(try segment(requestId))/status")
    }

    /// The files of a finished run.
    public func result(_ requestId: String) async throws -> Generation {
        try await send("GET", "v1/queue/requests/\(try segment(requestId))")
    }

    /// Cancels a run that is still queued. It costs nothing.
    @discardableResult
    public func cancel(_ requestId: String) async throws -> Generation {
        try await send("PUT", "v1/queue/requests/\(try segment(requestId))/cancel")
    }

    // MARK: Files

    /// Uploads a file and returns a link that a model can read, for example in `image_urls`. The link works for 7 days.
    /// A file that is already on the web needs no upload: pass its link.
    /// - Parameter contentType: Such as `image/jpeg`, `video/mp4` or `audio/mpeg`.
    public func upload(_ data: Data, contentType: String) async throws -> URL {
        struct Place: Decodable {
            let url: URL
            let uploadUrl: URL
            let method: String?
            let headers: [String: String]?
        }
        let place: Place = try await send("POST", "v1/files", body: ["content_type": .string(contentType)])
        var request = URLRequest(url: place.uploadUrl)
        request.httpMethod = place.method ?? "PUT"
        // The place has its own signature, so our key is not sent there.
        for (name, value) in place.headers ?? ["Content-Type": contentType] {
            request.setValue(value, forHTTPHeaderField: name)
        }
        request.httpBody = data
        _ = try await answer(to: request)
        return place.url
    }

    // MARK: Requests

    private func send<Answer: Decodable>(
        _ method: String, _ path: String, query: [URLQueryItem] = [], body: ModelInput? = nil,
        extraHeaders: [String: String] = [:]
    ) async throws -> Answer {
        var parts = URLComponents(url: baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)
        if !query.isEmpty { parts?.queryItems = query }
        guard let url = parts?.url else { throw ImageraError.unexpectedAnswer("no address for \(path)") }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("imagera-swift/0.1.1", forHTTPHeaderField: "User-Agent")
        for (name, value) in headers.merging(extraHeaders, uniquingKeysWith: { _, extra in extra }) {
            request.setValue(value, forHTTPHeaderField: name)
        }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(body)
        }
        let data = try await answer(to: request)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        do {
            return try decoder.decode(Answer.self, from: data)
        } catch {
            throw ImageraError.unexpectedAnswer("\(method) \(path): \(error)")
        }
    }

    private func answer(to request: URLRequest) async throws -> Data {
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        struct Problem: Decodable {
            let code: String?
            let title: String?
            let detail: String?
        }
        let problem = try? JSONDecoder().decode(Problem.self, from: data)
        // A result that is not ready yet is a problem document too, with status 202.
        guard (200..<300).contains(status), problem?.code != "request_not_ready" else {
            throw ImageraError.api(
                status: status, code: problem?.code,
                message: problem?.detail ?? problem?.title ?? "The API answered \(status).")
        }
        return data
    }

    /// Ids go into the path, so one that would change the path is refused before anything is sent.
    private func segment(_ id: String) throws -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.")
        guard !id.isEmpty, id != ".", id != "..", id.unicodeScalars.allSatisfy(allowed.contains) else {
            throw ImageraError.unexpectedAnswer("\"\(id)\" is not an id")
        }
        return id
    }
}
