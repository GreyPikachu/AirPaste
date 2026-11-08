import SwiftUI
import AppKit
import CoreImage.CIFilterBuiltins

struct PairingView: View {
    let base64Key: String
    let ipAddress: String
    let port: UInt16
    let deviceName: String
    var closeAction: () -> Void
    
    @State private var qrImage: NSImage? = nil
    @State private var isCopied: Bool = false
    @State private var sessionUUID = UUID()
    
    private static let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private static let urlComponentAllowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_.~"))
    
    var qrCodeData: String {
        let cleanKey = base64Key.addingPercentEncoding(withAllowedCharacters: Self.urlComponentAllowed) ?? base64Key
        let cleanName = deviceName.addingPercentEncoding(withAllowedCharacters: Self.urlComponentAllowed) ?? deviceName
        var uri = "airpaste3://pair?k=\(cleanKey)&s=\(sessionUUID.uuidString)&ip=\(ipAddress)&port=\(port)&name=\(cleanName)"
        let relay = CustomServerRelay.shared
        if relay.isEnabled && !relay.serverUrl.isEmpty {
            let cleanRelay = relay.serverUrl.addingPercentEncoding(withAllowedCharacters: Self.urlComponentAllowed) ?? ""
            uri += "&relay=\(cleanRelay)"
        }
        return uri
    }
    
    var body: some View {
        VStack(spacing: 18) {
            // 1. Header (Icon + Title + Subtitle)
            VStack(spacing: 8) {
                Image(systemName: "qrcode.viewfinder")
                    .font(.system(size: 32, weight: .semibold))
                    .foregroundStyle(
                        LinearGradient(
                            colors: [Color.blue, Color.cyan],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                
                Text("pair_window_title".localized)
                    .font(.system(size: 16, weight: .bold))
                
                Text("pair_instruction".localized)
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 12)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, 4)
            
            // 2. Crisp QR Code Container
            VStack {
                if let qrImage = qrImage {
                    Image(nsImage: qrImage)
                        .resizable()
                        .interpolation(.none)
                        .scaledToFit()
                        .frame(width: 200, height: 200)
                } else {
                    ProgressView()
                        .frame(width: 200, height: 200)
                }
            }
            .padding(14)
            .background(Color.white)
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(Color.black.opacity(0.08), lineWidth: 1)
            )
            .shadow(color: Color.black.opacity(0.12), radius: 10, x: 0, y: 4)
            
            // 3. Network & Security Info Card (Liquid Glass)
            VStack(spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "laptopcomputer")
                        .foregroundColor(.secondary)
                        .font(.system(size: 12))
                    Text(deviceName)
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1)
                    
                    Spacer()
                    
                    Image(systemName: "network")
                        .foregroundColor(.secondary)
                        .font(.system(size: 12))
                    Text("\(ipAddress):\(String(port))")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(.secondary)
                }
                
                Divider().opacity(0.4)
                
                HStack(spacing: 6) {
                    Image(systemName: "lock.shield.fill")
                        .foregroundColor(.green)
                        .font(.system(size: 11))
                    Text("pair_security".localized)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(.secondary)
                    Spacer()
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor).opacity(0.5))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: [Color.white.opacity(0.35), Color.white.opacity(0.08)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 1
                    )
            )
            .padding(.horizontal, 16)
            
            // 4. Action Buttons
            HStack(spacing: 12) {
                Button(action: copyPairingCode) {
                    HStack(spacing: 6) {
                        Image(systemName: isCopied ? "checkmark" : "doc.on.doc")
                            .foregroundColor(isCopied ? .green : .primary)
                        Text(isCopied ? "pair_copied".localized : "pair_copy_code".localized)
                            .foregroundColor(isCopied ? .green : .primary)
                    }
                    .font(.system(size: 12, weight: .medium))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 4)
                }
                .buttonStyle(.bordered)
                
                Button(action: closeAction) {
                    Text("pair_done".localized)
                        .font(.system(size: 12, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 4)
        }
        .padding(.vertical, 20)
        .frame(width: 360, height: 530)
        .background(.ultraThinMaterial)
        .onAppear {
            if qrImage == nil {
                qrImage = Self.generateQRCode(from: qrCodeData)
            }
        }
    }
    
    private func copyPairingCode() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(qrCodeData, forType: .string)
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .default)
        
        withAnimation(.easeInOut(duration: 0.15)) {
            isCopied = true
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            withAnimation(.easeInOut(duration: 0.15)) {
                isCopied = false
            }
        }
    }
    
    private static func generateQRCode(from string: String) -> NSImage? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(string.utf8), forKey: "inputMessage")
        filter.setValue("H", forKey: "inputCorrectionLevel")
        
        guard let outputImage = filter.outputImage else { return nil }
        // Scale to 10x for crisp sharpness on Retina displays
        let transform = CGAffineTransform(scaleX: 10, y: 10)
        let scaledImage = outputImage.transformed(by: transform)
        
        guard let cgImage = ciContext.createCGImage(scaledImage, from: scaledImage.extent) else {
            return nil
        }
        return NSImage(cgImage: cgImage, size: NSSize(width: 200, height: 200))
    }
}
