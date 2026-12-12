import CryptoKit
import Foundation

@main
struct GenerateGoldenVector {
    static func main() throws {
        let master = Data((0..<32).map(UInt8.init))
        let masterKey = SymmetricKey(data: master)
        let transferId = UUID(uuidString: "00112233-4455-6677-8899-aabbccddeeff")!
        let sessionKey = AirWireHkdf.deriveSessionKey(masterKey: masterKey, transferId: transferId)
        let payload = Data("Привет AirWire v3 ✓".utf8)

        var header = Data()
        header.append(0x32) // version 3 + FLAG_FINAL_CHUNK
        header.append(StreamFrameParser.typeFileChunk)
        withUnsafeBytes(of: transferId.uuid) { header.append(contentsOf: $0) }
        var offset = UInt64(4_294_967_296).bigEndian
        withUnsafeBytes(of: &offset) { header.append(contentsOf: $0) }
        var length = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &length) { header.append(contentsOf: $0) }

        let nonce = try AES.GCM.Nonce(data: Data(0..<12))
        let sealed = try AES.GCM.seal(payload, using: sessionKey, nonce: nonce, authenticating: header)
        var frame = header
        frame.append(contentsOf: nonce)
        frame.append(sealed.ciphertext)
        frame.append(sealed.tag)

        let sessionHex = sessionKey.withUnsafeBytes { Data($0) }.map { String(format: "%02x", $0) }.joined()
        print("SESSION_KEY_HEX=\(sessionHex)")
        print("FRAME_HEX=\(frame.map { String(format: "%02x", $0) }.joined())")
        print("PAYLOAD_HEX=\(payload.map { String(format: "%02x", $0) }.joined())")
    }
}
