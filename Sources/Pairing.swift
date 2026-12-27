import CryptoKit
import Foundation
import Network

struct Pairing: Codable { var id: String; var key: Data; var peer: String }

/// One pairing per role, in a file only the current user can read.
enum Store {
    static var folder: URL {
        #if TESTING
        if let p = ProcessInfo.processInfo.environment["LENDSCREEN_HOME"] { return URL(fileURLWithPath: p) }
        #endif
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("LendScreen")
    }
    static func load(_ role: Role) -> Pairing? {
        (try? Data(contentsOf: folder.appendingPathComponent(role.rawValue + ".json"))).flatMap { try? JSONDecoder().decode(Pairing.self, from: $0) }
    }
    static func save(_ p: Pairing, _ role: Role) throws {
        let fm = FileManager.default, url = folder.appendingPathComponent(role.rawValue + ".json")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? fm.removeItem(at: url)
        guard fm.createFile(atPath: url.path, contents: try JSONEncoder().encode(p), attributes: [.posixPermissions: 0o600])
        else { throw CocoaError(.fileWriteUnknown) }
    }
}

enum Role: String { case share, show }

/// Curve25519 key agreement checked by a person comparing a 6-digit code.
/// The sharing Mac commits to its key before it sees the other one, so an attacker in the
/// middle cannot search for keys that produce matching codes.
struct PairingMath {
    let secret = Curve25519.KeyAgreement.PrivateKey()
    let nonce = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
    var half: Data { secret.publicKey.rawRepresentation + nonce }   // 48 bytes

    static func commitment(_ half: Data) -> Data { Data(SHA256.hash(data: Data("lendscreen commit".utf8) + half)) }

    func finish(share: Data, show: Data, peer: Data) throws -> (code: String, id: String, key: Data) {
        let transcript = share + show
        let shared = try secret.sharedSecretFromKeyAgreement(with: .init(rawRepresentation: peer.prefix(32)))
        func derive(_ label: String, _ n: Int) -> Data {
            shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data(SHA256.hash(data: transcript)),
                sharedInfo: Data(label.utf8), outputByteCount: n).withUnsafeBytes { Data($0) }
        }
        let n = Data(SHA256.hash(data: Data("lendscreen code".utf8) + transcript)).be64(0) % 1_000_000
        let digits = String(format: "%06d", Int(n))
        return (digits.prefix(3) + " " + digits.suffix(3), derive("id", 8).map { String(format: "%02x", $0) }.joined(), derive("key", 32))
    }

    static func proof(_ key: Data, _ role: Role) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: Data("confirmed \(role.rawValue)".utf8), using: SymmetricKey(data: key)))
    }
}

/// Runs one pairing exchange on the main queue.
final class PairingExchange {
    private let c: NWConnection, role: Role, math = PairingMath()
    private var commit: Data?, theirName = "", result: (code: String, id: String, key: Data)?
    private var iConfirmed = false, theyConfirmed = false, done = false
    var onCode: ((String, String) -> Void)?      // code, other Mac's name
    var onDone: ((Pairing?) -> Void)?

    init(_ c: NWConnection, _ role: Role) { self.c = c; self.role = role }

    func start() {
        c.stateUpdateHandler = { [weak self] s in
            guard let self else { return }
            switch s {
            case .ready: if self.role == .share { self.send(.commit, PairingMath.commitment(self.math.half) + self.nameData) }
            case .failed: self.finish(nil)
            default: break
            }
        }
        c.start(queue: .main)
        readPackets(c, limit: 1024, { [weak self] t, b in self?.handle(t, b) ?? false }, ended: { [weak self] in self?.finish(nil) })
    }

    private var nameData: Data { Data((Host.current().localizedName ?? "Mac").utf8).prefix(200) }
    private func send(_ t: Msg, _ b: Data) { c.send(content: packet(t, b), completion: .idempotent) }
    private func cleanName(_ d: Data) -> String {
        String(String(decoding: d, as: UTF8.self).filter { !$0.isNewline }.prefix(60))
    }

    private func handle(_ t: Msg?, _ b: Data) -> Bool {
        guard !done else { return false }
        do {
            switch (t, role) {
            case (.commit, .show) where commit == nil && b.count >= 32:
                commit = Data(b.prefix(32)); theirName = cleanName(b.dropFirst(32))
                send(.offer, math.half + nameData)
            case (.offer, .share) where result == nil && b.count >= 48:
                let theirs = Data(b.prefix(48)); theirName = cleanName(b.dropFirst(48))
                result = try math.finish(share: math.half, show: theirs, peer: theirs)
                send(.reveal, math.half)
                onCode?(result!.code, theirName)
            case (.reveal, .show) where result == nil && b.count == 48:
                guard let commit, PairingMath.commitment(b) == commit else { finish(nil); return false }
                result = try math.finish(share: Data(b), show: math.half, peer: Data(b))
                onCode?(result!.code, theirName)
            case (.confirm, _):
                guard let key = result?.key, b == PairingMath.proof(key, role == .share ? .show : .share) else { finish(nil); return false }
                theyConfirmed = true; check()
            default: finish(nil); return false
            }
        } catch { finish(nil); return false }
        return true
    }

    func confirm() {
        guard let key = result?.key, !iConfirmed else { return }
        iConfirmed = true
        send(.confirm, PairingMath.proof(key, role)); check()
    }

    private func check() {
        guard iConfirmed, theyConfirmed, let r = result else { return }
        finish(Pairing(id: r.id, key: r.key, peer: theirName))
    }

    func cancel() { finish(nil) }

    private func finish(_ p: Pairing?) {
        guard !done else { return }
        done = true
        // Give the last confirmation time to leave before closing.
        DispatchQueue.main.asyncAfter(deadline: .now() + (p == nil ? 0 : 1)) { [c] in c.cancel() }
        onDone?(p)
    }
}
