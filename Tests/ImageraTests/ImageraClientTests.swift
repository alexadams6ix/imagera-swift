import Foundation
import XCTest

@testable import Imagera

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// Answers every request from a list and keeps what was sent.
final class Stub: URLProtocol {
    typealias Reply = (status: Int, body: String)
    nonisolated(unsafe) static var replies: [Reply] = []
    nonisolated(unsafe) static var sent: [(request: URLRequest, body: Data)] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { body.append(contentsOf: buffer[..<count]) }
            stream.close()
        }
        Self.sent.append((request, body))
        guard !Self.replies.isEmpty else { return client!.urlProtocol(self, didFailWithError: URLError(.badServerResponse)) }
        let reply = Self.replies.removeFirst()
        if reply.status == 0 { return client!.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost)) }
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: nil, headerFields: nil)!
        client!.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client!.urlProtocol(self, didLoad: Data(reply.body.utf8))
        client!.urlProtocolDidFinishLoading(self)
    }
}

final class ImageraClientTests: XCTestCase {
    let queued = #"{"request_id":"r1","status":"IN_QUEUE","model":"happywan","cost":{"usd":0.175,"currency":"usd","status":"held"}}"#
    let completed = #"{"request_id":"r1","status":"COMPLETED","model":"happywan"}"#
    let files =
        #"{"request_id":"r1","status":"COMPLETED","videos":[{"url":"https://media.example.com/a.mp4","file_name":"a.mp4","content_type":"video/mp4"}],"extras":{"last_frame":{"url":"https://media.example.com/a.png"}},"cost":{"usd":0.175,"status":"settled"}}"#

    func client(_ replies: [Stub.Reply]) -> ImageraClient {
        Stub.replies = replies
        Stub.sent = []
        return ImageraClient(apiKey: "test-key", session: session)
    }

    var session: URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Stub.self]
        return URLSession(configuration: configuration)
    }

    func testRunSubmitsPollsAndReturnsTheFiles() async throws {
        let imagera = client([(202, queued), (200, completed), (200, files)])
        let result = try await imagera.run("happywan", input: ["prompt": "a paper boat", "duration": 3, "audio": false])

        XCTAssertEqual(result.allFiles.map(\.url.absoluteString), ["https://media.example.com/a.mp4"])
        XCTAssertEqual(result.extras?["last_frame"]?["url"]?.string, "https://media.example.com/a.png")
        XCTAssertEqual(result.cost?.usd, 0.175)
        XCTAssertEqual(
            Stub.sent.map { "\($0.request.httpMethod!) \($0.request.url!.absoluteString)" },
            [
                "POST https://api.imagera.ai/v1/queue/happywan", "GET https://api.imagera.ai/v1/queue/requests/r1/status",
                "GET https://api.imagera.ai/v1/queue/requests/r1",
            ])
        let first = Stub.sent[0]
        XCTAssertEqual(first.request.value(forHTTPHeaderField: "Authorization"), "Bearer test-key")
        XCTAssertNotNil(first.request.value(forHTTPHeaderField: "Idempotency-Key"))
        let body = try JSONDecoder().decode(JSONValue.self, from: first.body)
        XCTAssertEqual(body, ["prompt": "a paper boat", "duration": 3, "audio": false])
    }

    func testALostAnswerRepeatsWithTheSameKeyAndLosesNoRun() async throws {
        let imagera = client([(0, ""), (202, queued), (503, "{}"), (200, completed), (200, files)])
        let result = try await imagera.run("happywan", input: ["prompt": "x"])

        XCTAssertEqual(result.allFiles.count, 1)
        let keys = Stub.sent.prefix(2).map { $0.request.value(forHTTPHeaderField: "Idempotency-Key") }
        XCTAssertNotNil(keys[0])
        XCTAssertEqual(keys[0], keys[1])
    }

    func testAStartThatIsStillBeingAcceptedIsWaitedFor() async throws {
        let conflict = #"{"status":409,"code":"idempotency_conflict","detail":"A request with this key is still being accepted."}"#
        let imagera = client([(0, ""), (409, conflict), (202, queued), (200, completed), (200, files)])
        let result = try await imagera.run("happywan", input: ["prompt": "x"])

        XCTAssertEqual(result.allFiles.count, 1)
        XCTAssertEqual(Set(Stub.sent.prefix(3).map { $0.request.value(forHTTPHeaderField: "Idempotency-Key") }).count, 1)
    }

    func testAFinishedRunIsNotLostWithItsLastAnswer() async throws {
        let notReady = #"{"status":202,"code":"request_not_ready","title":"Not ready"}"#
        let imagera = client([(202, queued), (200, completed), (0, ""), (200, completed), (202, notReady), (200, completed), (200, files)])
        let result = try await imagera.run("happywan", input: ["prompt": "x"])
        XCTAssertEqual(result.allFiles.count, 1)
    }

    func testAFailedRunThrowsItsReason() async throws {
        let imagera = client([
            (202, queued),
            (200, #"{"request_id":"r1","status":"FAILED","error":{"code":"provider_error","message":"The model failed."}}"#),
        ])
        do {
            _ = try await imagera.run("happywan", input: ["prompt": "x"])
            XCTFail("a failed run must throw")
        } catch ImageraError.notCompleted(let generation) {
            XCTAssertEqual(generation.error?.message, "The model failed.")
        }
    }

    func testTheTimeoutCarriesTheRequestId() async throws {
        let imagera = client([(202, queued)])
        do {
            _ = try await imagera.run("happywan", input: ["prompt": "x"], timeout: 0)
            XCTFail("must time out")
        } catch ImageraError.timedOut(let requestId) {
            XCTAssertEqual(requestId, "r1")
        }
    }

    func testARefusedRequestIsNotRepeated() async throws {
        let refusals: [Stub.Reply] = [
            (422, #"{"status":422,"code":"invalid_request","title":"Invalid","detail":"Unknown field `seed`."}"#),
            (429, #"{"status":429,"code":"spend_limit_exceeded","detail":"This key's daily limit is reached."}"#),
        ]
        for refusal in refusals {
            let imagera = client([refusal])
            do {
                _ = try await imagera.run("seedream-5-5", input: ["prompt": "x", "seed": 1])
                XCTFail("must throw")
            } catch ImageraError.api(let status, _, _) {
                XCTAssertEqual(status, refusal.status)
            }
            XCTAssertEqual(Stub.sent.count, 1)
        }
    }

    func testModelsAndPrices() async throws {
        let model =
            #"{"id":"seedream-5-5-edit","name":"Seedream 5.5 Edit","category":"image-edit","output_type":"image","capabilities":["image-to-image"],"input_schema":{"type":"object","properties":{"image_urls":{"type":"array","maxItems":10}}}}"#
        let imagera = client([(200, #"{"data":[\#(model)],"next_cursor":null,"total":1}"#), (200, model), (200, #"{"usd":0.0448,"credits":15}"#)])

        let list = try await imagera.models(outputType: "image")
        XCTAssertEqual(list.map(\.id), ["seedream-5-5-edit"])
        XCTAssertEqual(Stub.sent[0].request.url?.query, "output_type=image")
        // Field names of a model stay as the API writes them.
        let schema = try await imagera.model("seedream-5-5-edit").inputSchema
        XCTAssertEqual(schema?["properties"]?["image_urls"]?["maxItems"]?.double, 10)
        let price = try await imagera.estimate("seedream-5-5-edit", input: ["prompt": "x", "image_urls": ["https://example.com/a.png"]])
        XCTAssertEqual(price.usd, 0.0448)
        XCTAssertNil(price.heldUsd)
    }

    func testAnUploadSendsTheBytesButNotTheKey() async throws {
        let imagera = client([
            (201, #"{"url":"https://media.example.com/in.jpg","upload_url":"https://storage.example.com/put?sig=1","method":"PUT","headers":{"Content-Type":"image/jpeg"}}"#),
            (200, ""),
        ])
        let link = try await imagera.upload(Data([1, 2, 3]), contentType: "image/jpeg")

        XCTAssertEqual(link.absoluteString, "https://media.example.com/in.jpg")
        let put = Stub.sent[1]
        XCTAssertEqual(put.request.httpMethod, "PUT")
        XCTAssertEqual(put.request.value(forHTTPHeaderField: "Content-Type"), "image/jpeg")
        XCTAssertNil(put.request.value(forHTTPHeaderField: "Authorization"))
        XCTAssertEqual(put.body, Data([1, 2, 3]))
    }

    func testAProxyGetsItsOwnHeadersAndNoKey() async throws {
        Stub.replies = [(200, #"{"usd":0.032}"#)]
        Stub.sent = []
        let imagera = ImageraClient(proxy: URL(string: "https://app.example.com/imagera")!, headers: ["X-Session": "s1"], session: session)
        _ = try await imagera.estimate("seedream-5-5", input: ["prompt": "x"])

        XCTAssertEqual(Stub.sent[0].request.url?.absoluteString, "https://app.example.com/imagera/v1/estimate/seedream-5-5")
        XCTAssertEqual(Stub.sent[0].request.value(forHTTPHeaderField: "X-Session"), "s1")
        XCTAssertNil(Stub.sent[0].request.value(forHTTPHeaderField: "Authorization"))
    }

    func testAnIdThatWouldChangeThePathIsRefused() async throws {
        let imagera = client([])
        for id in ["", "..", "a/b", "a?b=1"] {
            do {
                _ = try await imagera.status(id)
                XCTFail("\(id) must be refused")
            } catch ImageraError.unexpectedAnswer {}
        }
        XCTAssertTrue(Stub.sent.isEmpty)
    }
}
