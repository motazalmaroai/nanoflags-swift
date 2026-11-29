import Foundation

// Key endorsements and revocations (SDK bug 4). Specification: docs/design/key-endorsement.md in the NanoFlags
// monorepo; reference implementation: packages/sdk/src/endorse.ts. The semantics match it exactly.
//
// An offline ROOT key signs a statement "kid K is public key P, for bundle signing, valid A..B" (endorsement) or
// "these kids are revoked" (revocation, with a sequence number). The SDK trusts a key it learned from `GET /v1/keys`
// only through such a statement. Only PUBLIC keys are handled here.
//
//   endorsement message = "nanoflags-key-endorsement-v1\n<kid>\n<publicKey>\n<purpose>\n<notBefore>\n<notAfter | ->"
//   revocation message  = "nanoflags-key-revocation-v1\n<sequence>\n<issuedAt>\n<count>\n<kid> <revokedAt>\n…"  (no trailing newline)

/// A root public key (Ed25519) that vouches for bundle-signing keys: `id` is a hint (`primary`, `backup`), `x` the raw
/// public key, base64url without padding (43 characters).
public struct RootKey: Sendable, Hashable {
    public var id: String
    public var x: String

    public init(id: String, x: String) {
        self.id = id
        self.x = x
    }
}

let endorsementContext = "nanoflags-key-endorsement-v1"
let revocationContext = "nanoflags-key-revocation-v1"
/// Clock skew allowed at both ends of a validity window, in seconds.
let clockSkewSeconds = 300
let bundleSigningPurpose = "bundle-signing"
let maxEndorsements = 64
let maxRevoked = 1024
/// With endorsement checking on, `/v1/keys` is reloaded in the background this often while an endorsed key is in use.
let keysRevalidateInterval: TimeInterval = 3600
/// 2^53 - 1: the largest integer a JavaScript number holds exactly (the specification's range for integers).
private let maxSafeInteger = 9_007_199_254_740_991.0

struct Endorsement: Equatable {
    var kid: String
    var publicKey: String
    var purpose: String
    var notBefore: Int
    var notAfter: Int?
    var rootId: String?
    var signature: String
}

struct RevokedEntry: Equatable {
    var kid: String
    var revokedAt: Int
}

struct Revocation: Equatable {
    var sequence: Int
    var issuedAt: Int
    var revoked: [RevokedEntry]
    var rootId: String?
    var signature: String
}

/// A validity window in unix seconds; `notAfter` nil = open ended.
struct EndorsementWindow: Sendable, Equatable {
    var notBefore: Int
    var notAfter: Int?
}

private func isByte(_ b: UInt8, kid: Bool) -> Bool {
    (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) || b == 0x2D || (kid ? (b == 0x2E || b == 0x5F) : b == 0x5F)
}

/// `^[A-Za-z0-9._-]{1,64}$` on the UTF-8 bytes (any non-ASCII character fails; a trailing newline fails).
func isValidKid(_ s: String) -> Bool {
    let u = s.utf8
    return (1...64).contains(u.count) && u.allSatisfy { isByte($0, kid: true) }
}

/// `^[A-Za-z0-9_-]{n}$` on the UTF-8 bytes.
private func isBase64URL(_ s: String, length: Int) -> Bool {
    let u = s.utf8
    return u.count == length && u.allSatisfy { isByte($0, kid: false) }
}

/// A JSON number that is an integer in `0 … 2^53-1`.
private func uint(_ v: JSValue) -> Int? {
    guard case .number(let n) = v, n.isFinite, n == n.rounded(.towardZero), n >= 0, n <= maxSafeInteger else { return nil }
    return Int(n)
}

/// nil = no hint; .some(nil) is never produced: an invalid hint makes the document invalid (`valid` false).
private func parseRootId(_ doc: JSValue) -> (valid: Bool, id: String?) {
    switch doc.field("rootId") {
    case .undefined, .null: return (true, nil)
    case .string(let s): return isValidKid(s) ? (true, s) : (false, nil)
    default: return (false, nil)
    }
}

private func isObject(_ v: JSValue) -> Bool { if case .object = v { return true } else { return false } }

/// Strict form check of an endorsement document; nil when it is not a valid v1 endorsement. The signature is NOT checked.
func parseEndorsement(_ doc: JSValue) -> Endorsement? {
    guard isObject(doc), doc.field("v").numberValue == 1, doc.field("type").isString("key-endorsement") else { return nil }
    guard case .string(let kid) = doc.field("kid"), isValidKid(kid) else { return nil }
    guard case .string(let publicKey) = doc.field("publicKey"), isBase64URL(publicKey, length: 43) else { return nil }
    guard doc.field("purpose").isString(bundleSigningPurpose) else { return nil }
    guard let notBefore = uint(doc.field("notBefore")) else { return nil }
    var notAfter: Int?
    if doc.field("notAfter").isNull {
        notAfter = nil
    } else {
        guard let na = uint(doc.field("notAfter")), na >= notBefore else { return nil }
        notAfter = na
    }
    guard case .string(let signature) = doc.field("signature"), isBase64URL(signature, length: 86) else { return nil }
    let root = parseRootId(doc)
    guard root.valid else { return nil }
    return Endorsement(kid: kid, publicKey: publicKey, purpose: bundleSigningPurpose, notBefore: notBefore, notAfter: notAfter, rootId: root.id, signature: signature)
}

/// Strict form check of a revocation document (entries sorted by kid in byte order, unique); the signature is NOT checked.
func parseRevocation(_ doc: JSValue) -> Revocation? {
    guard isObject(doc), doc.field("v").numberValue == 1, doc.field("type").isString("key-revocation") else { return nil }
    guard let sequence = uint(doc.field("sequence")), sequence >= 1, let issuedAt = uint(doc.field("issuedAt")) else { return nil }
    guard case .array(let revoked) = doc.field("revoked"), revoked.count <= maxRevoked else { return nil }
    guard case .string(let signature) = doc.field("signature"), isBase64URL(signature, length: 86) else { return nil }
    let root = parseRootId(doc)
    guard root.valid else { return nil }
    var out: [RevokedEntry] = []
    for e in revoked {
        guard isObject(e), case .string(let kid) = e.field("kid"), isValidKid(kid), let at = uint(e.field("revokedAt")) else { return nil }
        if let last = out.last, !last.kid.utf8.lexicographicallyPrecedes(kid.utf8) { return nil } // sorted ascending, no duplicates
        out.append(RevokedEntry(kid: kid, revokedAt: at))
    }
    return Revocation(sequence: sequence, issuedAt: issuedAt, revoked: out, rootId: root.id, signature: signature)
}

func endorsementMessage(_ e: Endorsement) -> String {
    [endorsementContext, e.kid, e.publicKey, e.purpose, String(e.notBefore), e.notAfter.map(String.init) ?? "-"].joined(separator: "\n")
}

func revocationMessage(_ r: Revocation) -> String {
    ([revocationContext, String(r.sequence), String(r.issuedAt), String(r.revoked.count)] + r.revoked.map { "\($0.kid) \($0.revokedAt)" }).joined(separator: "\n")
}

/// Imports the embedded / configured root public keys. Malformed entries are skipped (an unusable root can never verify).
func importRoots(_ roots: [RootKey]) -> [ImportedKey] {
    importKeys(roots.filter { isBase64URL($0.x, length: 43) }.map { SigningKey(x: $0.x, kid: $0.id) })
}

/// True when one of `roots` (the hinted root first) verifies `signature` over `message`. Never fails.
private func signedByRoot(_ roots: [ImportedKey], rootId: String?, signature: String, message: String) -> Bool {
    guard let sig = base64URLDecode(signature), sig.count == 64 else { return false }
    let data = Data(message.utf8)
    var ordered = roots
    if let id = rootId { ordered = roots.filter { $0.kid == id } + roots.filter { $0.kid != id } }
    return ordered.contains { CryptoShim.verifyEd25519(publicKey: $0.raw, signature: sig, message: data) }
}

/// The endorsement when it is well-formed and signed by one of `roots`; the validity window is checked separately.
func verifyEndorsement(_ doc: JSValue, roots: [ImportedKey]) -> Endorsement? {
    guard let e = parseEndorsement(doc), !roots.isEmpty else { return nil }
    return signedByRoot(roots, rootId: e.rootId, signature: e.signature, message: endorsementMessage(e)) ? e : nil
}

/// The revocation when it is well-formed and signed by one of `roots`.
func verifyRevocation(_ doc: JSValue, roots: [ImportedKey]) -> Revocation? {
    guard let r = parseRevocation(doc), !roots.isEmpty else { return nil }
    return signedByRoot(roots, rootId: r.rootId, signature: r.signature, message: revocationMessage(r)) ? r : nil
}

/// True when `now` (unix seconds) is inside the window, allowing `clockSkewSeconds` at both ends.
func inWindow(_ w: EndorsementWindow, now: Int) -> Bool {
    now >= w.notBefore - clockSkewSeconds && (w.notAfter.map { now <= $0 + clockSkewSeconds } ?? true)
}

/// The keys that verified endorsements vouch for (each carries its validity `windows`). A kid named with two different
/// public keys is conflicted and dropped (fail closed). Windows are kept so that validity is evaluated again at every use.
func endorsedKeys(_ docs: [JSValue], roots: [ImportedKey]) -> [ImportedKey] {
    var order: [String] = []
    var byKid: [String: (publicKey: String, windows: [EndorsementWindow])] = [:]
    var conflicted: Set<String> = []
    for doc in docs.prefix(maxEndorsements) {
        guard let e = verifyEndorsement(doc, roots: roots) else { continue }
        if conflicted.contains(e.kid) { continue }
        let w = EndorsementWindow(notBefore: e.notBefore, notAfter: e.notAfter)
        if let have = byKid[e.kid] {
            if have.publicKey != e.publicKey {
                conflicted.insert(e.kid)
                byKid[e.kid] = nil
            } else {
                byKid[e.kid]!.windows.append(w)
            }
        } else {
            order.append(e.kid)
            byKid[e.kid] = (e.publicKey, [w])
        }
    }
    var out: [ImportedKey] = []
    for kid in order {
        guard let v = byKid[kid] else { continue }
        var imported = importKeys([SigningKey(x: v.publicKey, kid: kid)])
        guard imported.count == 1 else { continue } // not a usable Ed25519 key
        imported[0].windows = v.windows
        out.append(imported[0])
    }
    return out
}

/// What the SDK knows about revocations: the highest verified sequence, the revoked kids, and the statement to persist.
struct RevocationState {
    var sequence: Int
    var kids: Set<String>
    var doc: JSValue
}

/// The state after seeing `r`, or `held` unchanged when `r` is older than what was already seen (replay of a shorter list).
/// An equal or higher sequence is taken; the kids of earlier statements stay revoked within the session.
func applyRevocation(_ held: RevocationState?, _ r: Revocation, doc: JSValue) -> RevocationState {
    if let held, r.sequence < held.sequence { return held }
    var kids = held?.kids ?? []
    for e in r.revoked { kids.insert(e.kid) }
    return RevocationState(sequence: r.sequence, kids: kids, doc: doc)
}

/// The statement as it is persisted: only the members that are signed, plus the root hint.
func revocationDoc(_ r: Revocation) -> JSValue {
    var b = JSObjectBuilder()
    b.set("v", .number(1))
    b.set("type", .string("key-revocation"))
    b.set("sequence", .number(Double(r.sequence)))
    b.set("issuedAt", .number(Double(r.issuedAt)))
    b.set("revoked", .array(r.revoked.map { e in
        var o = JSObjectBuilder()
        o.set("kid", .string(e.kid))
        o.set("revokedAt", .number(Double(e.revokedAt)))
        return .object(o.build())
    }))
    if let id = r.rootId, !id.isEmpty { b.set("rootId", .string(id)) }
    b.set("signature", .string(r.signature))
    return .object(b.build())
}

/// The endorsement settings of one client: the configured roots (imported once) and the highest verified revocation seen.
/// Shared by the client (persistence, `/v1/keys` parsing) and its key rings (which keys are usable). Thread-safe.
final class EndorsementState: @unchecked Sendable {
    let configured: [RootKey]
    let roots: [ImportedKey]
    private let lock = NSLock()
    private var revocation: RevocationState?

    private func locked<R>(_ body: () -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    /// Checking is on when at least one root is configured (even an unusable one: then nothing can ever be trusted).
    var endorsing: Bool { !configured.isEmpty }

    init(roots: [RootKey]) {
        configured = roots
        self.roots = roots.isEmpty ? [] : importRoots(roots)
    }

    func isRevoked(_ kid: String) -> Bool { locked { revocation?.kids.contains(kid) ?? false } }

    /// The statement to persist next to the bundle, or nil.
    var persistedDoc: JSValue? { locked { revocation?.doc } }

    /// Takes a revocation statement into account when a root signed it and it is not older than the one already held.
    /// Returns true when the held state was replaced (so the caller persists it).
    @discardableResult
    func note(_ doc: JSValue) -> Bool {
        if doc.isUndefined || doc.isNull { return false }
        guard let r = verifyRevocation(doc, roots: roots) else { return false } // unsigned or malformed
        return locked {
            if let held = revocation, r.sequence < held.sequence { return false } // a replay of an older list
            revocation = applyRevocation(revocation, r, doc: revocationDoc(r))
            return true
        }
    }
}
