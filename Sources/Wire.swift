import Foundation
import Network

let displayService = "_lendscreen._tcp"
let pairingService = "_lendscreen-pair._tcp"

enum Msg: UInt8 { case format = 1, frame, ping, hello, commit, offer, reveal, confirm }

func packet(_ type: Msg, _ body: Data = Data()) -> Data {
    var n = UInt32(body.count).bigEndian
    var d = Data(bytes: &n, count: 4)
    d.append(type.rawValue)
    d.append(body)
    return d
}

extension Data {
    init(be32 v: Int) { var x = UInt32(clamping: v).bigEndian; self.init(bytes: &x, count: 4) }
    func be32(_ at: Int) -> Int { (0..<4).reduce(0) { $0 << 8 | Int(self[startIndex + at + $1]) } }
    func be64(_ at: Int) -> UInt64 { (0..<8).reduce(0) { $0 << 8 | UInt64(self[startIndex + at + $1]) } }
}

/// Reads length-prefixed messages until the connection ends or the handler returns false.
func readPackets(_ c: NWConnection, limit: Int, _ handle: @escaping (Msg?, Data) -> Bool, ended: @escaping () -> Void) {
    c.receive(minimumIncompleteLength: 5, maximumLength: 5) { d, _, _, _ in
        guard let d, d.count == 5, d.be32(0) <= limit else { ended(); return }
        let n = d.be32(0), type = Msg(rawValue: d[d.startIndex + 4])
        func deliver(_ b: Data) { if handle(type, b) { readPackets(c, limit: limit, handle, ended: ended) } }
        if n == 0 { deliver(Data()); return }
        c.receive(minimumIncompleteLength: n, maximumLength: n) { b, _, _, _ in
            guard let b, b.count == n else { ended(); return }
            deliver(b)
        }
    }
}

func tcpOptions() -> NWProtocolTCP.Options {
    let t = NWProtocolTCP.Options()
    t.noDelay = true
    t.connectionTimeout = 5
    t.enableKeepalive = true
    t.keepaliveIdle = 3; t.keepaliveInterval = 2; t.keepaliveCount = 3
    return t
}

/// TLS using the key the two Macs agreed on while pairing. No other device can connect.
func secureParameters(_ pairing: Pairing) -> NWParameters {
    let tls = NWProtocolTLS.Options(), o = tls.securityProtocolOptions
    let id = Data(pairing.id.utf8)
    sec_protocol_options_add_pre_shared_key(o,
        pairing.key.withUnsafeBytes { DispatchData(bytes: $0) } as __DispatchData,
        id.withUnsafeBytes { DispatchData(bytes: $0) } as __DispatchData)
    sec_protocol_options_append_tls_ciphersuite(o, tls_ciphersuite_t(rawValue: UInt16(TLS_PSK_WITH_AES_128_GCM_SHA256))!)
    sec_protocol_options_set_max_tls_protocol_version(o, .TLSv12)
    let p = NWParameters(tls: tls, tcp: tcpOptions())
    p.serviceClass = .interactiveVideo
    return p
}
