import Foundation

/// The input of a model, by field name.
public typealias ModelInput = [String: JSONValue]

/// One model of the catalog.
public struct Model: Decodable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let description: String?
    /// The task family, such as `image-gen` or `video-gen`.
    public let category: String?
    /// `image`, `video`, `audio` or `model3d`.
    public let outputType: String?
    public let capabilities: [String]?
    /// The JSON Schema of the input. Only `model(_:)` fills it, the list leaves it out.
    public let inputSchema: JSONValue?
}

/// The exact price of one request. Nothing ran and nothing was charged.
public struct Estimate: Decodable, Hashable, Sendable {
    public let usd: Double
    /// What a run reserves when a backup server could complete it at a higher price. `nil` when it equals `usd`.
    public let heldUsd: Double?
}

/// A generated file. Download it if you need to keep it.
public struct MediaFile: Decodable, Hashable, Sendable {
    public let url: URL
    public let fileName: String?
    public let contentType: String?
}

/// A request in the queue, running or finished.
public struct Generation: Decodable, Hashable, Sendable {
    public enum Status: String, Decodable, Sendable {
        case queued = "IN_QUEUE"
        case running = "IN_PROGRESS"
        case completed = "COMPLETED"
        case failed = "FAILED"
        case cancelled = "CANCELLED"
    }

    public struct Failure: Decodable, Hashable, Sendable {
        public let code: String?
        public let message: String?
    }

    public struct Cost: Decodable, Hashable, Sendable {
        public let usd: Double?
        /// `held`, `settled` or `released`. A failed run is released: it costs nothing.
        public let status: String?
    }

    public let requestId: String
    public let status: Status
    public let model: String?
    public let images: [MediaFile]?
    public let videos: [MediaFile]?
    public let audio: [MediaFile]?
    /// Other results, such as 3D models.
    public let files: [MediaFile]?
    /// Files a run made beside its result, by name, such as `last_frame`.
    public let extras: JSONValue?
    public let cost: Cost?
    public let error: Failure?

    /// Every result file in one list.
    public var allFiles: [MediaFile] {
        [images, videos, audio, files].compactMap { $0 }.flatMap { $0 }
    }
}

public enum ImageraError: Error, Sendable {
    /// The API refused the request. `code` is stable and listed at https://api.imagera.ai/docs/errors.md.
    case api(status: Int, code: String?, message: String)
    /// The run ended without a result. It costs nothing.
    case notCompleted(Generation)
    /// `run` stopped waiting. The run goes on: ask for it again with `result(_:)`.
    case timedOut(requestId: String)
    /// The answer was not what the API documents.
    case unexpectedAnswer(String)
}

extension ImageraError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .api(let status, let code, let message):
            return "\(code ?? "HTTP \(status)"): \(message)"
        case .notCompleted(let generation):
            return generation.error?.message ?? "The run ended with the status \(generation.status.rawValue)."
        case .timedOut(let requestId):
            return "The run \(requestId) is still going. Ask for it again with result(_:)."
        case .unexpectedAnswer(let detail):
            return "Unexpected answer: \(detail)"
        }
    }
}
