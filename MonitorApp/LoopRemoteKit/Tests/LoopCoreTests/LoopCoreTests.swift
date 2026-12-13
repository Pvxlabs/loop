import Foundation
import XCTest
@testable import LoopCore

private final class MockRemoteURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

final class LoopCoreTests: XCTestCase {
    private let fixtureValue = String(repeating: "a", count: 36)

    private func makeURL(scheme: String, host: String, port: Int?) -> URL {
        var comps = URLComponents()
        comps.scheme = scheme
        comps.host = host
        comps.port = port
        return comps.url!
    }

    private func makeMockSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockRemoteURLProtocol.self]
        return URLSession(configuration: config)
    }

    func testPairingPayloadParsesURIAndJSONAndRejectsPublicHTTP() {
        let hubURL = makeURL(scheme: "https", host: "hub.local.ts.net", port: 18789)
        var comps = URLComponents()
        comps.scheme = "loop-remote"
        comps.host = "pair"
        comps.queryItems = [
            URLQueryItem(name: "endpoint", value: hubURL.absoluteString),
            URLQueryItem(name: "token", value: fixtureValue),
            URLQueryItem(name: "label", value: "Hub")
        ]
        let parsedURI = RemotePairingPayload.parse(comps.url!.absoluteString)
        XCTAssertEqual(parsedURI?.endpoint, hubURL.absoluteString)
        XCTAssertEqual(parsedURI?.token, fixtureValue)
        XCTAssertEqual(parsedURI?.label, "Hub")

        let jsonObj: [String: String] = ["endpoint": hubURL.absoluteString, "token": "Bearer " + fixtureValue]
        let jsonData = try! JSONSerialization.data(withJSONObject: jsonObj)
        let parsedJSON = RemotePairingPayload.parse(String(data: jsonData, encoding: .utf8)!)
        XCTAssertEqual(parsedJSON?.token, fixtureValue)

        let badURL = makeURL(scheme: "http", host: "public.invalid", port: 18789)
        var bad = URLComponents()
        bad.scheme = "loop-remote"
        bad.host = "pair"
        bad.queryItems = [
            URLQueryItem(name: "endpoint", value: badURL.absoluteString),
            URLQueryItem(name: "token", value: fixtureValue)
        ]
        XCTAssertNil(RemotePairingPayload.parse(bad.url!.absoluteString))
    }

    func testEndpointPolicyAllowsTailnetAndLoopbackRejectsPublicNon443() {
        XCTAssertTrue(RemoteEndpointPolicy.validates(makeURL(scheme: "https", host: "hub.local.ts.net", port: 18789)))
        XCTAssertTrue(RemoteEndpointPolicy.validates(makeURL(scheme: "http", host: "127.0.0.1", port: 18788)))
        XCTAssertFalse(RemoteEndpointPolicy.validates(makeURL(scheme: "http", host: "hub.local.ts.net", port: 18789)))
        XCTAssertFalse(RemoteEndpointPolicy.validates(makeURL(scheme: "https", host: "public.invalid", port: 18789)))
    }

    func testRemoteHubClientNodesSubmitPaneInputAndCancel() async throws {
        let hubURL = makeURL(scheme: "https", host: "hub.local.ts.net", port: 18789)
        let session = makeMockSession()
        let client = try RemoteHubClient(baseURL: hubURL, bearerToken: fixtureValue, session: session)

        MockRemoteURLProtocol.handler = { req in
            XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "Bearer " + self.fixtureValue)
            let url = req.url!
            let path = url.path

            func ok(_ body: String) -> (HTTPURLResponse, Data) {
                (
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                    Data(body.utf8)
                )
            }

            switch (req.httpMethod ?? "GET", path) {
            case ("GET", "/v1/nodes"):
                return ok("""
                {
                  "local_node": "p620",
                  "online_count": 3,
                  "offline_count": 0,
                  "total_active_count": 1,
                  "total_queued_count": 0,
                  "nodes": {
                    "p620": {"node": "p620", "host": "workstation-p620", "online": true, "active_count": 1, "queued_count": 0, "max_concurrent": 4, "active_workspaces": ["/work/dev/loop"], "providers": []},
                    "imac": {"node": "imac", "host": "imac", "online": true, "active_count": 0, "queued_count": 0, "max_concurrent": 4, "active_workspaces": [], "providers": []},
                    "air": {"node": "air", "host": "air", "online": true, "active_count": 0, "queued_count": 0, "max_concurrent": 4, "active_workspaces": [], "providers": []}
                  }
                }
                """)
            case ("POST", "/v1/tasks"):
                return ok(#"{"task_ref":"tsk_ios_1","state":"QUEUED","node":"imac"}"#)
            case ("GET", "/v1/tasks/tsk_ios_1/pane"):
                return ok(#"{"task_ref":"tsk_ios_1","alive":true,"captured":"running tests...\nPASS"}"#)
            case ("POST", "/v1/tasks/tsk_ios_1/input"):
                return ok(#"{"task_ref":"tsk_ios_1","sent":true,"state":"RUNNING"}"#)
            case ("POST", "/v1/tasks/tsk_ios_1/cancel"):
                return ok(#"{"task_ref":"tsk_ios_1","state":"CANCELLED","cancel_requested":true}"#)
            default:
                return (
                    HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                    Data(#"{"error":"NOT_FOUND"}"#.utf8)
                )
            }
        }

        let nodes = try await client.nodes()
        XCTAssertEqual(nodes.onlineCount, 3)
        XCTAssertEqual(nodes.nodes.map(\.displayName), ["p620", "imac", "air"])

        let submitted = try await client.submitTask(RemoteSubmitTaskRequest(prompt: "check", node: "imac", readOnly: true))
        XCTAssertEqual(submitted.taskRef, "tsk_ios_1")

        let pane = try await client.pane("tsk_ios_1", lines: 60)
        XCTAssertEqual(pane.alive, true)
        XCTAssertEqual(pane.captured, "running tests...\nPASS")

        let inputResp = try await client.sendInput(taskRef: "tsk_ios_1", input: "A")
        XCTAssertEqual(inputResp.sent, true)

        let cancelResp = try await client.cancelTask(taskRef: "tsk_ios_1")
        XCTAssertEqual(cancelResp.state, "CANCELLED")
        XCTAssertTrue(cancelResp.cancelRequested)
    }

    func testRemoteHubClientMapsErrorStatusCodes() async throws {
        let hubURL = makeURL(scheme: "https", host: "hub.local.ts.net", port: 18789)
        let session = makeMockSession()
        let client = try RemoteHubClient(baseURL: hubURL, bearerToken: fixtureValue, session: session)

        MockRemoteURLProtocol.handler = { req in
            (
                HTTPURLResponse(url: req.url!, statusCode: 409, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                Data(#"{"error":"TASK_NOT_WAITING"}"#.utf8)
            )
        }

        do {
            _ = try await client.sendInput(taskRef: "tsk_42", input: "1")
            XCTFail("Expected conflict error")
        } catch let err as RemoteClientError {
            XCTAssertEqual(err, .conflict("TASK_NOT_WAITING"))
        }
    }

    func testPollingPolicyCadenceAndFreshness() {
        XCTAssertEqual(MonitorPollingPolicy.interval(hasActiveTasks: true, lowPowerMode: false), 2)
        XCTAssertEqual(MonitorPollingPolicy.interval(hasActiveTasks: false, lowPowerMode: false), 15)
        XCTAssertEqual(MonitorPollingPolicy.interval(hasActiveTasks: true, lowPowerMode: true), 15)
        XCTAssertEqual(MonitorPollingPolicy.freshnessLimit(hasActiveTasks: true, lowPowerMode: false), 10)
    }
}
