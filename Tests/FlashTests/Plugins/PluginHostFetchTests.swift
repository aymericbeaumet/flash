import Foundation
import XCTest
import os

@testable import flash

private final class FetchFixtureProtocol: URLProtocol {
  private final class HandlerBox: @unchecked Sendable {
    var fn: ((FetchFixtureProtocol) -> Void)?
  }
  private static let box = OSAllocatedUnfairLock(initialState: HandlerBox())

  static func setHandler(_ handler: ((FetchFixtureProtocol) -> Void)?) {
    box.withLock { $0.fn = handler }
  }

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    Self.box.withLock { $0.fn }?(self)
  }

  override func stopLoading() {}

  func respond(headers: [String: String] = [:], chunks: [Data], finish: Bool = true) {
    let response = HTTPURLResponse(
      url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    for chunk in chunks { client?.urlProtocol(self, didLoad: chunk) }
    if finish { client?.urlProtocolDidFinishLoading(self) }
  }

  func redirect(to url: URL) {
    let response = HTTPURLResponse(
      url: request.url!, statusCode: 302, httpVersion: "HTTP/1.1",
      headerFields: ["Location": url.absoluteString])!
    client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: url), redirectResponse: response)
  }
}

final class PluginHostFetchTests: XCTestCase {
  private func fetch(
    _ url: String = "https://allowed.test/api/start",
    limits: PluginFetchLimits = .standard,
    handler: @escaping (FetchFixtureProtocol) -> Void
  ) throws -> Result<PluginHostFetch.Payload, PluginHostFetch.Failure> {
    FetchFixtureProtocol.setHandler(handler)
    defer { FetchFixtureProtocol.setHandler(nil) }
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [FetchFixtureProtocol.self]
    let reply = expectation(description: "fetch settles")
    reply.assertForOverFulfill = true
    let received = OSAllocatedUnfairLock<Result<PluginHostFetch.Payload, PluginHostFetch.Failure>?>(
      initialState: nil)
    let task = PluginHostFetch.start(
      request: URLRequest(url: try XCTUnwrap(URL(string: url))),
      allowlist: ["https://allowed.test/api"], limits: limits, configuration: configuration
    ) { result in
      XCTAssertFalse(Thread.isMainThread, "host fetch must never run its callback on main")
      received.withLock { $0 = result }
      reply.fulfill()
    }
    defer { task.cancel() }
    wait(for: [reply], timeout: 2)
    return try XCTUnwrap(received.withLock { $0 })
  }

  func testRejectsRedirectBeforeContactingAnUnallowlistedDestination() throws {
    let destinations = OSAllocatedUnfairLock<[String]>(initialState: [])
    let result = try fetch { fixture in
      let host = fixture.request.url!.host!
      destinations.withLock { $0.append(host) }
      if fixture.request.url?.host == "allowed.test" {
        fixture.redirect(to: URL(string: "https://private.test/internal")!)
      } else {
        fixture.respond(chunks: [Data("private response".utf8)])
      }
    }
    guard case .failure(.disallowedRedirect) = result else {
      return XCTFail("redirect escaped allowlist: \(result)")
    }
    XCTAssertEqual(destinations.withLock { $0 }, ["allowed.test"])
  }

  func testAllowsRedirectOnlyWithinTheApprovedPrefix() throws {
    let result = try fetch { fixture in
      if fixture.request.url?.path == "/api/start" {
        fixture.redirect(to: URL(string: "https://allowed.test/api/final")!)
      } else {
        fixture.respond(chunks: [Data("allowed".utf8)])
      }
    }
    guard case .success(let payload) = result else { return XCTFail("\(result)") }
    XCTAssertEqual(payload.data, Data("allowed".utf8))
    XCTAssertEqual(payload.status, 200)
  }

  func testOversizedStreamSettlesBeforeTheServerFinishes() throws {
    let result = try fetch { fixture in
      fixture.respond(
        chunks: [Data(repeating: 120, count: PluginProtocol.maxFetchResponseBytes + 1)],
        finish: false)
    }
    guard case .failure(.oversized) = result else { return XCTFail("\(result)") }
  }

  func testOversizedContentLengthIsRejectedWithoutWaitingForTheBody() throws {
    let result = try fetch { fixture in
      // CFNetwork batches mock headers with an initial input buffer. Flush
      // that buffer, then withhold the rest of the declared oversized body.
      fixture.respond(
        headers: ["Content-Length": String(PluginProtocol.maxFetchResponseBytes + 1)],
        chunks: [Data(repeating: 120, count: 64 * 1024)], finish: false)
    }
    guard case .failure(.oversized) = result else { return XCTFail("\(result)") }
  }

  func testAcceptsStreamingBodyExactlyAtTheByteLimit() throws {
    let first = Data(repeating: 120, count: PluginProtocol.maxFetchResponseBytes - 3)
    let result = try fetch { fixture in
      fixture.respond(chunks: [first, Data("end".utf8)])
    }
    guard case .success(let payload) = result else { return XCTFail("\(result)") }
    XCTAssertEqual(payload.data.count, PluginProtocol.maxFetchResponseBytes)
    XCTAssertEqual(payload.data.suffix(3), Data("end".utf8))
  }

  /// A manifest's `fetch_limits` move the byte cap, up or down.
  func testTheByteCapIsThePluginsLimit() throws {
    let raised = PluginFetchLimits(
      maxBytes: PluginProtocol.fetchResponseBytesCeiling, timeoutMs: 8_000)
    let body = Data(repeating: 120, count: PluginProtocol.maxFetchResponseBytes + 1)
    guard
      case .success(let payload) = try fetch(
        limits: raised, handler: { $0.respond(chunks: [body]) })
    else { return XCTFail("a body under the raised cap was refused") }
    XCTAssertEqual(payload.data.count, body.count)
    let over = Data(repeating: 120, count: raised.maxBytes + 1)
    guard
      case .failure(.oversized) = try fetch(
        limits: raised, handler: { $0.respond(chunks: [over], finish: false) })
    else { return XCTFail("a body over the raised cap was accepted") }

    let lowered = PluginFetchLimits(maxBytes: 16, timeoutMs: 8_000)
    guard
      case .failure(.oversized) = try fetch(
        limits: lowered, handler: { $0.respond(chunks: [Data(repeating: 120, count: 17)]) })
    else { return XCTFail("a body over the lowered cap was accepted") }
  }

  func testRejectsRedirectOutsideApprovedPathOnTheSameHost() throws {
    let result = try fetch { fixture in
      if fixture.request.url?.path == "/api/start" {
        fixture.redirect(to: URL(string: "https://allowed.test/private")!)
      } else {
        fixture.respond(chunks: [Data("private".utf8)])
      }
    }
    guard case .failure(.disallowedRedirect) = result else { return XCTFail("\(result)") }
  }

  func testRejectsRedirectFromHTTPSIntoHTTP() throws {
    let result = try fetch { fixture in
      if fixture.request.url?.scheme == "https" {
        fixture.redirect(to: URL(string: "http://allowed.test/api/final")!)
      } else {
        fixture.respond(chunks: [Data("insecure".utf8)])
      }
    }
    guard case .failure(.disallowedRedirect) = result else { return XCTFail("\(result)") }
  }

  func testRejectsUnapprovedInitialURLBeforeStartingTheRequest() throws {
    let result = try fetch("https://private.test/internal") { _ in
      XCTFail("unapproved request reached the transport")
    }
    guard case .failure(.disallowedURL) = result else { return XCTFail("\(result)") }
  }

  func testCancellationSettlesOnceOffMain() throws {
    let started = expectation(description: "request started")
    FetchFixtureProtocol.setHandler { _ in started.fulfill() }
    defer { FetchFixtureProtocol.setHandler(nil) }
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [FetchFixtureProtocol.self]
    let replied = expectation(description: "cancellation settles")
    replied.assertForOverFulfill = true
    let task = PluginHostFetch.start(
      request: URLRequest(url: URL(string: "https://allowed.test/api")!),
      allowlist: ["https://allowed.test/api"], configuration: configuration
    ) { result in
      XCTAssertFalse(Thread.isMainThread)
      guard case .failure(.transport(let error)) = result else {
        replied.fulfill()
        return XCTFail("\(result)")
      }
      XCTAssertEqual((error as NSError).code, NSURLErrorCancelled)
      replied.fulfill()
    }
    wait(for: [started], timeout: 2)
    task.cancel()
    wait(for: [replied], timeout: 2)
  }

  func testAllowlistChecksNormalizedOriginsAndPaths() {
    XCTAssertFalse(
      PluginHostRPC.urlIsAllowed(
        "https://allowed.test/api/../private", byPrefix: "https://allowed.test/api"))
    XCTAssertFalse(
      PluginHostRPC.urlIsAllowed(
        "https://allowed.test/api/%2e%2e/private", byPrefix: "https://allowed.test/api"))
    XCTAssertFalse(
      PluginHostRPC.urlIsAllowed(
        "https://user:secret@allowed.test/api", byPrefix: "https://user:secret@allowed.test/api"))
    XCTAssertTrue(
      PluginHostRPC.urlIsAllowed(
        "https://ALLOWED.test:443/api/value", byPrefix: "https://allowed.test/api"))
    XCTAssertFalse(
      PluginHostRPC.urlIsAllowed(
        "https://allowed.test:8443/api/value", byPrefix: "https://allowed.test/api"))
    // Loopback/private IP targets are always refused even if listed as an allowlist prefix.
    XCTAssertFalse(
      PluginHostRPC.urlIsAllowed("https://127.0.0.1/api", byPrefix: "https://127.0.0.1/"))
    XCTAssertFalse(
      PluginHostRPC.urlIsAllowed("https://127.0.0.1/api", byPrefix: "https://allowed.test/api"))
  }
}
