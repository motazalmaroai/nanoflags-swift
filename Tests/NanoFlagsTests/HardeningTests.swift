import Foundation
import XCTest
@testable import NanoFlags

/// Verification hardening: rollback protection, status after a rejected update, the official edge address.
final class HardeningTests: XCTestCase {
    private func client(_ edge: FakeEdge, storage: MemoryBundleStorage? = nil, _ configure: @escaping (inout NanoFlagsOptions) -> Void = { _ in }) -> NanoFlagsClient {
        NanoFlagsClient.test(edge: edge) {
            $0.transport = .polling
            if let storage { $0.storage = .custom(storage) }
            configure(&$0)
        }
    }

    func testAnOlderVerifiedRevisionIsRefusedAsRollbackAndTheClientTurnsStale() async throws {
        let edge = FakeEdge()
        edge.serve(revision: 5, flags: checkoutFlags)
        let c = client(edge)
        defer { c.close() }
        let errors = Collector<NanoFlagsError>()
        c.onError { errors.add($0) }
        await c.ready(timeout: 5)
        XCTAssertEqual(c.revision, 5)

        edge.serve(revision: 4, flags: "{}")
        await c.refresh()
        XCTAssertEqual(c.revision, 5)
        XCTAssertEqual(c.numberVariation(key: "limit", default: 0), 3, "the configuration in use stays")
        XCTAssertEqual(errors.items.map(\.code), [.rollback])
        XCTAssertEqual(c.status, .stale)

        // The edge confirms the current revision again: ready; newer revisions are adopted as usual.
        edge.serve(revision: 5, flags: checkoutFlags)
        await c.refresh()
        XCTAssertEqual(c.status, .ready)
        edge.serve(revision: 6, flags: checkoutFlags)
        await c.refresh()
        XCTAssertEqual(c.revision, 6)
    }

    func testAnOlderCopyMarkedStaleByTheEdgeIsRefusedWithoutAnError() async throws {
        let edge = FakeEdge()
        edge.serve(revision: 5, flags: checkoutFlags)
        let c = client(edge)
        defer { c.close() }
        let errors = Collector<NanoFlagsError>()
        c.onError { errors.add($0) }
        await c.ready(timeout: 5)
        edge.serve(revision: 4, flags: "{}")
        edge.stale = true
        await c.refresh()
        XCTAssertEqual(c.revision, 5)
        XCTAssertEqual(c.status, .stale)
        XCTAssertTrue(errors.items.isEmpty)
    }

    func testTheRestoredVerifiedRevisionIsTheFloorAfterARestart() async throws {
        let edge = FakeEdge()
        edge.serve(revision: 5, flags: checkoutFlags)
        let storage = MemoryBundleStorage()
        let first = client(edge, storage: storage)
        await first.ready(timeout: 5)
        await assertEventually({ storage.load(id: first.storageID) != nil })
        first.close()

        edge.serve(revision: 4, flags: "{}")
        let errors = Collector<NanoFlagsError>()
        let second = client(edge, storage: storage)
        second.onError { errors.add($0) }
        defer { second.close() }
        await second.ready(timeout: 5)
        await assertEventually({ errors.items.contains { $0.code == .rollback } })
        XCTAssertEqual(second.revision, 5)
        XCTAssertEqual(second.status, .stale)
    }

    func testAPushedOlderRevisionIsRefusedAsRollback() async throws {
        let edge = FakeEdge()
        edge.serve(revision: 5, flags: checkoutFlags)
        let c = NanoFlagsClient.test(edge: edge)
        defer { c.close() }
        let errors = Collector<NanoFlagsError>()
        c.onError { errors.add($0) }
        await c.ready(timeout: 5)
        await assertEventually({ c.transport == .live })
        edge.publish(flags: checkoutFlags) // r6, pushed
        await assertEventually({ c.revision == 6 })
        // A replay of r5, genuinely signed, on the same socket.
        edge.serve(revision: 5, flags: checkoutFlags)
        edge.pushHello()
        await assertEventually({ errors.items.contains { $0.code == .rollback } })
        XCTAssertEqual(c.revision, 6)
    }

    func testTheEdgesUnsignedMarkerIsAnErrorOnlyAndLeavesTheStatus() async throws {
        let edge = FakeEdge()
        edge.serve(revision: 1, flags: checkoutFlags)
        let c = client(edge)
        defer { c.close() }
        let errors = Collector<NanoFlagsError>()
        c.onError { errors.add($0) }
        await c.ready(timeout: 5)
        edge.serve(revision: 2, flags: checkoutFlags)
        edge.signed = false
        await c.refresh()
        XCTAssertEqual(c.status, .ready)
        XCTAssertEqual(errors.items.map(\.code), [.signature])
    }

    func testTheOfficialEdgeAddressSpellingsAreNormalised() {
        for spelling in ["https://edge.nanoflags.io", "https://edge.nanoflags.io/", "https://EDGE.nanoflags.io:443", "https://edge.nanoflags.io./", "https://edge.nanoflags.io///"] {
            XCTAssertEqual(NanoFlagsClient.normalizedBaseURL(URL(string: spelling)!), "https://edge.nanoflags.io", spelling)
        }
        for other in ["http://edge.nanoflags.io", "https://edge.nanoflags.io.example.com", "https://edge.nanoflags.io:8443", "https://edge.nanoflags.io/v1",
                      "https://user@edge.nanoflags.io", "https://edge.nanoflags.io?x=1", "https://other.test"] {
            XCTAssertNotEqual(NanoFlagsClient.normalizedBaseURL(URL(string: other)!), "https://edge.nanoflags.io", other)
        }
    }
}
