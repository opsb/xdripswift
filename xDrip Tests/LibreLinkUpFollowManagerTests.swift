//
//  LibreLinkUpFollowManagerTests.swift
//  xdripTests
//
//  Copyright © 2026 Johan Degraeve. All rights reserved.
//

import XCTest
@testable import xdrip

/// How the stub server answers one graph request.
private enum GraphReply {
    case readings
    /// 200 OK with neither a sensor nor a glucose value, as the global server answers once the
    /// account has moved to a regional server
    case empty
    case status(Int)
}

/// Serves canned LibreLinkUp responses by endpoint and records every request path.
private final class LibreLinkUpStubURLProtocol: URLProtocol {
    static var graphReplies: [GraphReply] = []
    private static let lock = NSLock()
    private static var recordedPaths: [String] = []

    static var paths: [String] {
        lock.lock(); defer { lock.unlock() }
        return recordedPaths
    }

    static func reset(graphReplies replies: [GraphReply]) {
        lock.lock(); defer { lock.unlock() }
        recordedPaths = []
        graphReplies = replies
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let (statusCode, body) = Self.respond(to: request.url!.path)
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: statusCode, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func respond(to path: String) -> (Int, String) {
        lock.lock(); defer { lock.unlock() }
        recordedPaths.append(path)

        switch path {
        case "/llu/auth/login":
            return (200, loginBody)
        case "/llu/connections":
            return (200, #"{"status":0,"data":[{"patientId":"patient-1"}]}"#)
        default:
            switch graphReplies.isEmpty ? .readings : graphReplies.removeFirst() {
            case .readings: return (200, graphBody)
            case .empty: return (200, #"{"status":0,"data":{"activeSensors":[],"graphData":[]}}"#)
            case .status(let statusCode): return (statusCode, #"{"message":"Unauthorized"}"#)
            }
        }
    }

    private static var loginBody: String {
        let expires = Date().addingTimeInterval(180 * 24 * 3_600).timeIntervalSince1970
        return #"{"status":0,"data":{"user":{"id":"user-1","country":"GB"},"authTicket":{"token":"token-1","expires":\#(expires)}}}"#
    }

    private static let graphBody = #"{"status":0,"data":{"connection":{"glucoseMeasurement":{"FactoryTimestamp":"10/25/2026 9:00:00 AM","ValueInMgPerDl":120}},"activeSensors":[],"graphData":[]}}"#
}

final class LibreLinkUpFollowManagerTests: XCTestCase {
    private static let loginPath = "/llu/auth/login"
    private static let graphPath = "/llu/connections/patient-1/graph"

    private var snapshot: LibreLinkUpDefaultsSnapshot!
    private var session: URLSession!
    private var delegate: LibreLinkUpFollowerDelegateSpy!
    private var manager: LibreLinkUpFollowManager!

    override func setUp() {
        super.setUp()
        snapshot = LibreLinkUpDefaultsSnapshot()
        givenAFollowerConfiguredForLibreLinkUp()

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LibreLinkUpStubURLProtocol.self]
        session = URLSession(configuration: configuration)
        delegate = LibreLinkUpFollowerDelegateSpy()
        manager = LibreLinkUpFollowManager(
            coreDataManager: CoreDataManager(inMemoryModelName: ConstantsCoreData.modelName),
            followerDelegate: delegate,
            backgroundKeepAliveManager: LibreLinkUpKeepAliveStub(),
            startsInitialDownload: false,
            session: session
        )
    }

    override func tearDown() {
        manager = nil
        session.invalidateAndCancel()
        snapshot.restore()
        super.tearDown()
    }

    func testRevokedTokenIsDiscardedSoTheNextDownloadLogsInAgainAndRecovers() async {
        LibreLinkUpStubURLProtocol.reset(graphReplies: [.status(401), .readings])

        await downloadUntil(requestCount: 3)
        XCTAssertEqual(LibreLinkUpStubURLProtocol.paths.last, Self.graphPath)

        await downloadUntil(requestCount: 6)
        XCTAssertEqual(Array(LibreLinkUpStubURLProtocol.paths.suffix(3)), [Self.loginPath, "/llu/connections", Self.graphPath])
        await waitUntil { self.delegate.receivedReadingCount > 0 }
        XCTAssertEqual(delegate.receivedReadingCount, 1)
    }

    func testASingleTransientGraphFailureKeepsTheExistingToken() async {
        LibreLinkUpStubURLProtocol.reset(graphReplies: [.status(500), .readings])

        await downloadUntil(requestCount: 3)
        await downloadUntil(requestCount: 4)

        XCTAssertEqual(LibreLinkUpStubURLProtocol.paths.filter { $0 == Self.loginPath }.count, 1)
    }

    func testRepeatedGraphFailuresDiscardTheTokenEvenWithoutAnAuthorizationStatus() async {
        LibreLinkUpStubURLProtocol.reset(graphReplies: [.status(500), .status(500), .status(500), .readings])

        await downloadUntil(requestCount: 3)
        await downloadUntil(requestCount: 4)
        await downloadUntil(requestCount: 5)
        await downloadUntil(requestCount: 8)

        XCTAssertEqual(LibreLinkUpStubURLProtocol.paths.filter { $0 == Self.loginPath }.count, 2)
        XCTAssertEqual(LibreLinkUpStubURLProtocol.paths.last, Self.graphPath)
    }

    func testRepeatedEmptyResponsesLogInAgainSoARegionRedirectIsPickedUp() async {
        LibreLinkUpStubURLProtocol.reset(graphReplies: [.empty, .empty, .empty, .readings])

        await downloadUntil(requestCount: 3)
        await downloadUntil(requestCount: 4)
        await downloadUntil(requestCount: 5)
        await downloadUntil(requestCount: 8)

        XCTAssertEqual(Array(LibreLinkUpStubURLProtocol.paths.suffix(3)), [Self.loginPath, "/llu/connections", Self.graphPath])
        await waitUntil { self.delegate.receivedReadingCount > 0 }
        XCTAssertEqual(delegate.receivedReadingCount, 1)
    }

    func testReadingsBetweenEmptyResponsesKeepTheExistingToken() async {
        LibreLinkUpStubURLProtocol.reset(graphReplies: [.empty, .empty, .readings, .empty, .empty])

        await downloadUntil(requestCount: 3)
        await downloadUntil(requestCount: 4)
        await downloadUntil(requestCount: 5)
        await downloadUntil(requestCount: 6)
        await downloadUntil(requestCount: 7)

        XCTAssertEqual(LibreLinkUpStubURLProtocol.paths.filter { $0 == Self.loginPath }.count, 1)
    }

    // MARK: - helpers

    /// Credentials are set first because the host app's own follower logs itself out when they
    /// change; it then ignores the source switch instead of contacting the real LibreLinkUp server.
    private func givenAFollowerConfiguredForLibreLinkUp() {
        let defaults = UserDefaults.standard
        defaults.libreLinkUpEmail = "follower@example.invalid"
        defaults.libreLinkUpPassword = "password"
        defaults.followerBackgroundKeepAliveType = .heartbeat
        defaults.isMaster = false
        defaults.followerDataSourceType = .libreLinkUp
        defaults.libreLinkUpManuallyLoggedOut = false
        defaults.libreLinkUpPreventLogin = false
    }

    /// Runs one download tick and waits for it to finish, which is signalled by the
    /// request count settling at the expected total.
    private func downloadUntil(requestCount: Int) async {
        manager.download()
        await waitUntil { LibreLinkUpStubURLProtocol.paths.count >= requestCount }
        XCTAssertEqual(LibreLinkUpStubURLProtocol.paths.count, requestCount)
        try? await Task.sleep(nanoseconds: 200_000_000)
    }

    private func waitUntil(_ condition: @escaping () -> Bool) async {
        for _ in 0..<200 {
            if condition() { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }
}

private final class LibreLinkUpFollowerDelegateSpy: FollowerDelegate {
    private(set) var receivedReadingCount = 0

    func followerInfoReceived(followGlucoseDataArray: inout [FollowerBgReading]) {
        receivedReadingCount += followGlucoseDataArray.count
    }
}

private final class LibreLinkUpKeepAliveStub: FollowerBackgroundKeepAliveManaging {
    func start(for source: FollowerBackgroundKeepAliveSource, backgroundRefresh: (() -> Void)?) {}
    func stop(for source: FollowerBackgroundKeepAliveSource) {}
}

/// Restores every standard default these tests or the manager under test may change.
private final class LibreLinkUpDefaultsSnapshot {
    private static let keys: [UserDefaults.Key] = [
        .isMaster,
        .followerDataSourceType,
        .followerBackgroundKeepAliveType,
        .libreLinkUpEmail,
        .libreLinkUpPassword,
        .libreLinkUpManuallyLoggedOut,
        .libreLinkUpPreventLogin,
        .libreLinkUpReAcceptNeeded,
        .libreLinkUpRegion,
        .libreLinkUpCountry,
        .timeStampOfLastFollowerConnection,
        .timeStampLatestNightscoutSyncRequest,
        .nightscoutSyncRequired,
        .activeSensorSerialNumber,
        .activeSensorStartDate,
        .activeSensorMaxSensorAgeInDays,
        .activeSensorDescription
    ]

    private let values: [String: Any] = Dictionary(
        uniqueKeysWithValues: keys.compactMap { key in
            UserDefaults.standard.object(forKey: key.rawValue).map { (key.rawValue, $0) }
        }
    )

    func restore() {
        Self.keys
            .map(\.rawValue)
            .forEach { key in UserDefaults.standard.set(values[key], forKey: key) }
    }
}
