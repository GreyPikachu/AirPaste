import Foundation

/// Minimal stand-ins for UI classes referenced by AirWireReceiverActor.
/// The audit harness compiles the real transport files against these stubs,
/// so no production source file is modified.
final class FileTransferManager {
    static let shared = FileTransferManager()

    func registerAirWireTransfer(id: UUID, filename: String, expectedSize: Int64) {}
    func updateAirWireProgress(id: UUID, receivedSize: Int64) {}
    func completeAirWireTransfer(id: UUID, success: Bool, finalURL: URL?, fileName: String) {}
}
