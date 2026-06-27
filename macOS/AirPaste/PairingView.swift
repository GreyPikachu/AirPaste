import SwiftUI
import CoreImage.CIFilterBuiltins

struct PairingView: View {
    let base64Key: String
    let ipAddress: String
    let port: UInt16
    let deviceName: String
    var closeAction: () -> Void
    
    var qrCodeData: String {
        "airpaste:\(base64Key):\(ipAddress):\(port):\(deviceName)"
    }
    
    var body: some View {
        VStack(spacing: 20) {
            Text("pair_instruction".localized)
                .multilineTextAlignment(.center)
                .font(.body)
                .padding(.horizontal)
            
            if let qrImage = generateQRCode(from: qrCodeData) {
                Image(nsImage: qrImage)
                    .resizable()
                    .interpolation(.none)
                    .scaledToFit()
                    .frame(width: 200, height: 200)
                    .background(Color.white)
                    .cornerRadius(10)
                    .shadow(radius: 5)
            }
            
            Button("pair_done".localized) {
                closeAction()
            }
            .keyboardShortcut(.defaultAction)
            .padding(.top, 10)
        }
        .padding(30)
        .frame(width: 320, height: 400)
        .background(VisualEffectView(material: .popover, blendingMode: .behindWindow).edgesIgnoringSafeArea(.all))
    }
    
    private func generateQRCode(from string: String) -> NSImage? {
        let context = CIContext()
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        
        if let outputImage = filter.outputImage {
            // Scale the image up to improve quality
            let transform = CGAffineTransform(scaleX: 10, y: 10)
            let scaledImage = outputImage.transformed(by: transform)
            if let cgImage = context.createCGImage(scaledImage, from: scaledImage.extent) {
                return NSImage(cgImage: cgImage, size: NSSize(width: 200, height: 200))
            }
        }
        return nil
    }
}

struct VisualEffectView: NSViewRepresentable {
    var material: NSVisualEffectView.Material
    var blendingMode: NSVisualEffectView.BlendingMode

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = .active
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        nsView.blendingMode = blendingMode
    }
}
