#!/usr/bin/env python3
"""Check that the translator shows codex a provider failure sent under HTTP 200.

Runs the whole production ResponsesTranslator and LoopbackHTTP against a stand-in provider on
loopback. No codex, model, key or network is used.
"""
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
CLOUD = ROOT / "Sentient OS macOS/Cloud"
FIXTURE = r'''
import Foundation
import Network

nonisolated func Log(_ items: Any...) {}
nonisolated func ErrorLabel(_ error: Error) -> String { String(describing: error) }

/// A stand-in provider: records the Authorization header it was sent and answers every
/// request with the canned reply.
nonisolated final class Provider: @unchecked Sendable {
    struct Reply { var status = 200; var contentType = "application/json"; var body: String }
    private let lock = NSLock()
    private var canned = Reply(body: "")
    private var seen: String?
    private let listener: NWListener

    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }
    var reply: Reply {
        get { lock.withLock { canned } }
        set { lock.withLock { canned = newValue } }
    }
    var authorization: String? { lock.withLock { seen } }

    func start() async -> UInt16 {
        listener.newConnectionHandler = { [self] connection in
            connection.start(queue: .global())
            Task.detached {
                if let request = try? await LoopbackHTTP.read(connection) {
                    let reply = self.lock.withLock {
                        self.seen = request.headers["authorization"]
                        return self.canned
                    }
                    try? await LoopbackHTTP.write(connection, LoopbackHTTP.response(
                        status: reply.status, contentType: reply.contentType, body: Data(reply.body.utf8)))
                }
                connection.cancel()
            }
        }
        await withCheckedContinuation { (ready: CheckedContinuation<Void, Never>) in
            listener.stateUpdateHandler = { if case .ready = $0 { ready.resume() } }
            listener.start(queue: .global())
        }
        return listener.port!.rawValue
    }
}

/// One request shaped like codex's: a streamed Responses call carrying the endpoint key.
func ask(_ port: UInt16, _ method: String = "POST", _ path: String = "/v1/responses") async throws -> (status: Int, body: String) {
    var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
    request.httpMethod = method
    request.setValue("Bearer fixture-key", forHTTPHeaderField: "Authorization")
    if method == "POST" {
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.httpBody = Data(#"{"model":"fixture","stream":true,"input":"ping"}"#.utf8)
    }
    let (data, response) = try await URLSession(configuration: .ephemeral).data(for: request)
    return ((response as! HTTPURLResponse).statusCode, String(decoding: data, as: UTF8.self))
}

@main struct Checks {
    static func main() async throws {
        var checks = 0
        func check(_ result: Bool, _ label: String) { precondition(result, label); checks += 1 }
        let provider = try Provider()
        let upstream = await provider.start()
        let port = ResponsesTranslator.shared.ensureRunning(upstream: "http://127.0.0.1:\(upstream)/v1")!

        // What api.z.ai sends for a rejected key: HTTP 200 and a JSON error object.
        let rejected = #"{"code":401,"msg":"token expired or incorrect","success":false}"#
        provider.reply = .init(body: rejected)
        var answer = try await ask(port)
        check(provider.authorization == "Bearer fixture-key", "the endpoint key reaches the provider")
        check(answer.status == 401, "a failure under HTTP 200 is relayed with its own error status")
        check(answer.body == rejected, "the provider's message is kept word for word")

        // A provider code that is not an HTTP status still has to reach codex as a failure.
        let missing = #"{"code":1001,"msg":"Authentication parameter not received in Header","success":false}"#
        provider.reply = .init(body: missing)
        answer = try await ask(port)
        check(answer.status == 400 && answer.body == missing, "a provider's own error code becomes 400")
        provider.reply = .init(body: #"{"error":{"message":"This model does not accept image input"}}"#)
        answer = try await ask(port)
        check(answer.status == 400, "an OpenAI-style error object under HTTP 200 becomes 400")

        // Everything that is not a hidden failure passes through as it came.
        let stream = "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}\n\n"
        provider.reply = .init(contentType: "text/event-stream", body: stream)
        answer = try await ask(port)
        check(answer.status == 200 && answer.body.contains("response.completed"), "an event stream is untouched")
        let whole = #"{"object":"response","status":"completed","output":[]}"#
        provider.reply = .init(body: whole)
        answer = try await ask(port)
        check(answer.status == 200 && answer.body == whole, "a response sent without streaming is untouched")
        provider.reply = .init(body: #"{"object":"list","data":[]}"#)
        answer = try await ask(port, "GET", "/v1/models")
        check(answer.status == 200, "other routes keep their status")
        provider.reply = .init(status: 404, body: #"{"error":{"message":"no such route"}}"#)
        answer = try await ask(port)
        check(answer.status == 404, "a real error status is untouched")
        print("PASS: \(checks) translator error checks")
    }
}
'''
with tempfile.TemporaryDirectory(prefix="sentient-translator-errors-") as directory:
    root = Path(directory)
    source = root / "fixture.swift"
    source.write_text(FIXTURE)
    binary = root / "checks"
    subprocess.run(["xcrun", "swiftc", "-swift-version", "5", "-default-isolation", "MainActor",
                    "-parse-as-library", str(source), str(CLOUD / "ResponsesTranslator.swift"),
                    str(CLOUD / "LoopbackHTTP.swift"), "-o", str(binary)], check=True, timeout=120)
    subprocess.run([str(binary)], check=True, timeout=30)
