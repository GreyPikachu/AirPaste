import Foundation

/// Buffers the beginning of an inbound TCP stream until the peer protocol can be
/// chosen without guessing from a partial AirWire header.
///
/// AirWire v3 frames begin with a fixed 30-byte header, but TCP may deliver only
/// part of that header in the first read. The detector keeps those bytes and
/// returns them unchanged to whichever parser owns the stream.
final class ProtocolDetector {
    enum Transport: Equatable {
        case airWire
        case legacy
    }

    enum Result: Equatable {
        case buffering
        case detected(Transport, Data)
    }

    static let airWireHeaderSize = StreamFrameParser.headerSize

    private static let legacyFileType: UInt8 = 0x04
    private static let legacyFileEncryptedType: UInt8 = 0x14

    private(set) var buffered = Data()

    var bufferedByteCount: Int { buffered.count }

    /// Adds a received fragment and reports whether the protocol is known yet.
    ///
    /// The device's legacy file receiver consumes the connection directly, so a
    /// legacy file marker is released immediately; buffering payload bytes would
    /// otherwise strand them before `FileTransferManager` starts reading.
    func receive(_ data: Data) -> Result {
        buffered.append(data)

        guard let firstByte = buffered.first else {
            return .buffering
        }

        if Self.isLegacyFileMarker(firstByte) {
            return emit(.legacy)
        }

        guard buffered.count >= Self.airWireHeaderSize else {
            return .buffering
        }

        return emit(Self.isAirWireMarker(firstByte) ? .airWire : .legacy)
    }

    /// Classifies the bytes collected before EOF. A partial AirWire header is
    /// still handed to `StreamFrameParser` so it can await the rest of the frame.
    func finishAtEOF() -> Result? {
        guard let firstByte = buffered.first else {
            return nil
        }

        return emit(Self.isAirWireMarker(firstByte) ? .airWire : .legacy)
    }

    private static func isAirWireMarker(_ byte: UInt8) -> Bool {
        (byte >> 4) == 3 || byte == 0x22 || byte == 0x23
    }

    private static func isLegacyFileMarker(_ byte: UInt8) -> Bool {
        byte == legacyFileType || byte == legacyFileEncryptedType
    }

    private func emit(_ transport: Transport) -> Result {
        let preserved = buffered
        buffered.removeAll(keepingCapacity: false)
        return .detected(transport, preserved)
    }
}
