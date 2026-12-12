//
//  AirWireReceiverActor.swift
//  AirPaste
//
//  Created for AirWire v3 transport core.
//

import Cocoa
import CryptoKit
import UserNotifications

/// Единый потокобезопасный актор приёма и маршрутизации всех кадров AirWire v3 на macOS.
/// Полностью устраняет Атаку 02 (Silent Black-Hole File Drop): ACK отправляется ТОЛЬКО после записи чанка на диск!
public actor AirWireReceiverActor {
    public static let shared = AirWireReceiverActor()

    private var seenSingleFrameTransfers = Set<UUID>()
    private var seenOrder = [UUID]()
    private let maxCacheSize = 1024

    public init() {}

    public func processIncomingFrame(
        header: AirWireHeader,
        payload: Data,
        saveDirectory: URL,
        masterKey: SymmetricKey,
        onTextDecoded: (@MainActor @Sendable (String) -> Void)? = nil,
        onImageDecoded: (@MainActor @Sendable (Data, Bool) -> Void)? = nil
    ) async -> Data? {
        let transferId = header.transferId

        switch header.frameType {
        case StreamFrameParser.typePairHandshake, StreamFrameParser.typeClipboardText:
            if !seenSingleFrameTransfers.contains(transferId) {
                recordSeen(transferId)
                if let text = String(data: payload, encoding: .utf8) {
                    await MainActor.run {
                        onTextDecoded?(text)
                    }
                }
            }
            return StreamFrameParser.buildControlFrame(
                frameType: StreamFrameParser.typeAck,
                transferId: transferId,
                byteOffset: header.byteOffset,
                using: masterKey
            )

        case StreamFrameParser.typeMediaImage, StreamFrameParser.typeMediaScreenshot:
            if !seenSingleFrameTransfers.contains(transferId) {
                recordSeen(transferId)
                let isScreenshot = (header.frameType == StreamFrameParser.typeMediaScreenshot)
                await MainActor.run {
                    onImageDecoded?(payload, isScreenshot)
                }
            }
            return StreamFrameParser.buildControlFrame(
                frameType: StreamFrameParser.typeAck,
                transferId: transferId,
                byteOffset: header.byteOffset,
                using: masterKey
            )

        case StreamFrameParser.typeFileMeta:
            do {
                let (fileName, totalSize) = try await FileTransferResumeTracker.shared.registerTransfer(
                    header: header,
                    metaPayload: payload,
                    saveDirectory: saveDirectory
                )
                await MainActor.run {
                    FileTransferManager.shared.registerAirWireTransfer(id: transferId, filename: fileName, expectedSize: Int64(totalSize))
                }
                return StreamFrameParser.buildControlFrame(
                    frameType: StreamFrameParser.typeAck,
                    transferId: transferId,
                    byteOffset: 0,
                    using: masterKey
                )
            } catch {
                return nil
            }

        case StreamFrameParser.typeFileChunk:
            let writeResult = await FileTransferResumeTracker.shared.writeChunkAndCheckProgress(
                header: header,
                decryptedChunk: payload
            )

            switch writeResult {
            case .writtenNeedMore(let ackByteOffset):
                await MainActor.run {
                    FileTransferManager.shared.updateAirWireProgress(id: transferId, receivedSize: Int64(ackByteOffset))
                }
                return StreamFrameParser.buildControlFrame(
                    frameType: StreamFrameParser.typeAck,
                    transferId: transferId,
                    byteOffset: ackByteOffset,
                    using: masterKey
                )

            case .missingSessionOrGap(let expectedByteOffset):
                return await FileTransferResumeTracker.shared.buildNackResumeFrame(
                    for: transferId,
                    expectedByteOffset: expectedByteOffset,
                    using: masterKey
                )

            case .failed(let byteOffset, let fileName):
                await MainActor.run {
                    FileTransferManager.shared.completeAirWireTransfer(
                        id: transferId,
                        success: false,
                        finalURL: nil,
                        fileName: fileName
                    )
                }
                return StreamFrameParser.buildControlFrame(
                    frameType: StreamFrameParser.typeAckFinal,
                    transferId: transferId,
                    byteOffset: byteOffset,
                    payload: Data([0x00]),
                    using: masterKey
                )

            case .completed(let success, let finalURL, let fileName):
                await MainActor.run {
                    FileTransferManager.shared.completeAirWireTransfer(id: transferId, success: success, finalURL: finalURL, fileName: fileName)
                }
                let statusByte = Data([success ? 0x01 : 0x00])
                return StreamFrameParser.buildControlFrame(
                    frameType: StreamFrameParser.typeAckFinal,
                    transferId: transferId,
                    byteOffset: header.byteOffset + UInt64(payload.count),
                    payload: statusByte,
                    using: masterKey
                )
            }

        case StreamFrameParser.typeFileEof:
            let eofResult = await FileTransferResumeTracker.shared.verifyEofAndCommit(
                header: header,
                eofPayload: payload
            )
            await MainActor.run {
                FileTransferManager.shared.completeAirWireTransfer(
                    id: transferId,
                    success: eofResult.success,
                    finalURL: eofResult.finalURL,
                    fileName: eofResult.fileName
                )
            }
            return StreamFrameParser.buildControlFrame(
                frameType: StreamFrameParser.typeAckFinal,
                transferId: transferId,
                byteOffset: eofResult.byteOffset,
                payload: Data([eofResult.success ? 0x01 : 0x00]),
                using: masterKey
            )

        default:
            return nil
        }
    }

    private func recordSeen(_ id: UUID) {
        seenSingleFrameTransfers.insert(id)
        seenOrder.append(id)
        if seenOrder.count > maxCacheSize {
            let oldest = seenOrder.removeFirst()
            seenSingleFrameTransfers.remove(oldest)
        }
    }
}
