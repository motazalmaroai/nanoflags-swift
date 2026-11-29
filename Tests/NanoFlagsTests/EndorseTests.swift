import Foundation
import XCTest
@testable import NanoFlags

/// Key endorsement (SDK bug 4): statement formats, canonical messages and trust rules, against the cross-language vectors.
///
/// `Resources/key-endorsement-v1.json` is a verbatim copy of `packages/sdk/test/vectors/key-endorsement-v1.json` of the
/// NanoFlags monorepo (generated there by `packages/sdk/scripts/gen-endorsement-vectors.mjs`; test keys only). Do not
/// edit it here: regenerate it in the monorepo and copy it, so every SDK agrees byte for byte.
final class EndorseTests: XCTestCase {
    private func loadVectors() throws -> JSValue {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "key-endorsement-v1", withExtension: "json", subdirectory: "Resources"))
        return try JSValue.parse(Data(contentsOf: url))
    }

    private struct Case {
        let name: String
        let doc: JSValue
        let message: String
        let form: Bool
        let rootVerified: Bool
        let current: Bool?
    }

    private func cases(_ v: JSValue, _ key: String) throws -> [Case] {
        try XCTUnwrap(v.field(key).arrayValue).map { c in
            Case(name: try XCTUnwrap(c.field("name").stringValue), doc: c.field("doc"), message: try XCTUnwrap(c.field("message").stringValue),
                 form: try XCTUnwrap(c.field("expect").field("form").boolValue), rootVerified: try XCTUnwrap(c.field("expect").field("rootVerified").boolValue),
                 current: c.field("expect").field("current").boolValue)
        }
    }

    private func roots(_ v: JSValue, _ ids: [String]) throws -> [ImportedKey] {
        importRoots(try ids.map { RootKey(id: $0, x: try XCTUnwrap(v.field("roots").field($0).stringValue)) })
    }

    func testTheEmbeddedRootsAreTheRealPrimaryAndBackup() {
        // Public keys only. Rotating a root means a new SDK release and an update of this test.
        XCTAssertEqual(NanoFlags.rootPublicKeys.map(\.id), ["primary", "backup"])
        XCTAssertEqual(NanoFlags.rootPublicKeys.map(\.x), ["2jtTNnUyjrrS52Q5vpwuGsehWMJivIm9cG0qjKlXDCU", "3bsw7jg15wNm8tSxayC0vpqPlDkB3fc6lpKp4JUsjTo"])
        XCTAssertTrue(NanoFlags.rootKeysEmbedded)
    }

    func testVectorFileIsTheExpectedOne() throws {
        let v = try loadVectors()
        XCTAssertTrue(v.field("spec").isString("nanoflags-key-endorsement-v1"))
        XCTAssertEqual(v.field("clockSkewSeconds").numberValue, Double(clockSkewSeconds))
        XCTAssertEqual(try cases(v, "endorsements").count, 22)
        XCTAssertEqual(try cases(v, "revocations").count, 10)
        XCTAssertEqual(try XCTUnwrap(v.field("scenarios").arrayValue).count, 12)
    }

    func testEveryEndorsementCase() throws {
        let v = try loadVectors()
        let now = Int(try XCTUnwrap(v.field("now").numberValue))
        let rs = try roots(v, ["primary", "backup"])
        XCTAssertEqual(rs.count, 2)
        var n = 0
        for c in try cases(v, "endorsements") {
            let parsed = parseEndorsement(c.doc)
            XCTAssertEqual(parsed != nil, c.form, "\(c.name): form")
            if c.rootVerified { XCTAssertEqual(parsed.map(endorsementMessage), c.message, "\(c.name): message") }
            let verified = verifyEndorsement(c.doc, roots: rs)
            XCTAssertEqual(verified != nil, c.rootVerified, "\(c.name): rootVerified")
            if let e = verified { XCTAssertEqual(inWindow(EndorsementWindow(notBefore: e.notBefore, notAfter: e.notAfter), now: now), c.current, "\(c.name): current") }
            n += 1
        }
        XCTAssertEqual(n, 22)
    }

    func testEveryRevocationCase() throws {
        let v = try loadVectors()
        let rs = try roots(v, ["primary", "backup"])
        var n = 0
        for c in try cases(v, "revocations") {
            let parsed = parseRevocation(c.doc)
            XCTAssertEqual(parsed != nil, c.form, "\(c.name): form")
            if c.rootVerified { XCTAssertEqual(parsed.map(revocationMessage), c.message, "\(c.name): message") }
            XCTAssertEqual(verifyRevocation(c.doc, roots: rs) != nil, c.rootVerified, "\(c.name): rootVerified")
            n += 1
        }
        XCTAssertEqual(n, 10)
    }

    func testEveryScenario() throws {
        let v = try loadVectors()
        let endorsements = try cases(v, "endorsements"), revocations = try cases(v, "revocations")
        var n = 0
        for sc in try XCTUnwrap(v.field("scenarios").arrayValue) {
            let name = try XCTUnwrap(sc.field("name").stringValue)
            let ids = try XCTUnwrap(sc.field("roots").arrayValue).compactMap(\.stringValue)
            let rs = try roots(v, ids)
            let docs = try XCTUnwrap(sc.field("endorsements").arrayValue).compactMap(\.stringValue).map { n in try XCTUnwrap(endorsements.first { $0.name == n }).doc }
            let keys = endorsedKeys(docs, roots: rs)
            var state: RevocationState?
            for rn in try XCTUnwrap(sc.field("revocations").arrayValue).compactMap(\.stringValue) {
                let doc = try XCTUnwrap(revocations.first { $0.name == rn }).doc
                if let r = verifyRevocation(doc, roots: rs) { state = applyRevocation(state, r, doc: revocationDoc(r)) }
            }
            let at = Int(try XCTUnwrap(sc.field("now").numberValue))
            var trusted: [String: String] = [:]
            for k in keys {
                let kid = try XCTUnwrap(k.kid)
                if state?.kids.contains(kid) == true { continue }
                guard (k.windows ?? []).contains(where: { inWindow($0, now: at) }) else { continue }
                trusted[kid] = b64urlOf(k.raw)
            }
            var want: [String: String] = [:]
            for (k, val) in try XCTUnwrap(sc.field("expectTrusted").objectValue).entries { want[k] = val.stringValue }
            XCTAssertEqual(trusted, want, name)
            n += 1
        }
        XCTAssertEqual(n, 12)
    }

    private func b64urlOf(_ d: Data) -> String {
        d.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    func testFormChecks() throws {
        let v = try loadVectors()
        let good = try XCTUnwrap(try cases(v, "endorsements").first { $0.name == "valid-primary" }).doc
        XCTAssertNotNil(parseEndorsement(good))
        func with(_ k: String, _ val: JSValue?) -> JSValue {
            var b = JSObjectBuilder()
            for (key, x) in good.objectValue!.entries where key != k { b.set(key, x) }
            if let val { b.set(k, val) }
            return .object(b.build())
        }
        XCTAssertNotNil(parseEndorsement(with("extra", .number(1))), "unknown members are ignored")
        let bad: [(String, JSValue?)] = [
            ("kid", .number(5)), ("publicKey", .null), ("purpose", nil), ("notBefore", .string("1")), ("notBefore", .number(1.5)), ("notBefore", .number(-1)),
            ("notAfter", .string("x")), ("signature", .string("short")), ("rootId", .number(7)), ("notBefore", .number(9_007_199_254_740_992)),
            ("notAfter", nil),
        ]
        for (k, val) in bad { XCTAssertNil(parseEndorsement(with(k, val)), "\(k)=\(String(describing: val))") }
        XCTAssertNotNil(parseEndorsement(with("notAfter", .null)))
        XCTAssertNotNil(parseEndorsement(with("rootId", .null)))
        XCTAssertNil(parseEndorsement(.null))
        XCTAssertNil(parseEndorsement(.array([good])))
        XCTAssertNil(parseEndorsement(.string("{}")))

        let rev = try XCTUnwrap(try cases(v, "revocations").first { $0.name == "revokes-k1-k2-seq3" }).doc
        XCTAssertNotNil(parseRevocation(rev))
        func revWith(_ k: String, _ val: JSValue) -> JSValue {
            var b = JSObjectBuilder()
            for (key, x) in rev.objectValue!.entries where key != k { b.set(key, x) }
            b.set(k, val)
            return .object(b.build())
        }
        let entries = try XCTUnwrap(rev.field("revoked").arrayValue)
        XCTAssertNil(parseRevocation(revWith("revoked", .array(entries.reversed()))))
        XCTAssertNil(parseRevocation(revWith("revoked", .string("k1"))))
        var o = JSObjectBuilder()
        o.set("kid", .string("k"))
        o.set("revokedAt", .number(1))
        XCTAssertNil(parseRevocation(revWith("revoked", .array(Array(repeating: .object(o.build()), count: 1025)))))
        XCTAssertNil(parseRevocation(revWith("sequence", .number(0))))
    }

    func testOnlyTheFirst64EndorsementsAreLookedAt() throws {
        let v = try loadVectors()
        let rs = try roots(v, ["primary"])
        let valid = try XCTUnwrap(try cases(v, "endorsements").first { $0.name == "valid-primary" }).doc
        let junk = [JSValue](repeating: .null, count: 64)
        XCTAssertTrue(endorsedKeys(junk + [valid], roots: rs).isEmpty)
        XCTAssertEqual(endorsedKeys(Array(junk.prefix(63)) + [valid], roots: rs).count, 1)
    }

    func testRevocationStateOlderSequenceChangesNothingKidsAreNeverUnrevoked() {
        func mk(_ seq: Int, _ kids: [String]) -> Revocation {
            Revocation(sequence: seq, issuedAt: 1, revoked: kids.map { RevokedEntry(kid: $0, revokedAt: 1) }, rootId: nil, signature: "")
        }
        let s1 = applyRevocation(nil, mk(5, ["a", "b"]), doc: .string("d5"))
        let stale = applyRevocation(s1, mk(2, ["a"]), doc: .string("d2"))
        XCTAssertEqual(stale.sequence, 5)
        XCTAssertEqual(stale.doc.stringValue, "d5")
        let equal = applyRevocation(s1, mk(5, ["c"]), doc: .string("d5b"))
        XCTAssertEqual(equal.sequence, 5)
        XCTAssertEqual(equal.kids, ["a", "b", "c"])
        let newer = applyRevocation(equal, mk(7, []), doc: .string("d7"))
        XCTAssertEqual(newer.sequence, 7)
        XCTAssertEqual(newer.kids, ["a", "b", "c"])
        XCTAssertEqual(newer.doc.stringValue, "d7")
    }
}
