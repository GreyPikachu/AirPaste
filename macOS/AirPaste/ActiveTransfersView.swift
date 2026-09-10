import SwiftUI
import AppKit

struct ActiveTransfersView: View {
    @ObservedObject var transferManager = FileTransferManager.shared
    
    var body: some View {
        if !transferManager.activeTransfers.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Image(systemName: "arrow.down.circle.fill")
                        .foregroundColor(.accentColor)
                        .font(.caption)
                    Text("Активные передачи:")
                        .font(.caption.bold())
                        .foregroundColor(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.top, 4)
                
                ForEach(transferManager.activeTransfers) { transfer in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(transfer.filename)
                                .font(.system(size: 12, weight: .medium))
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .help(transfer.filename)
                            Spacer(minLength: 0)
                            
                            if transfer.expectedSize > 0 {
                                Text("\(ByteCountFormatter.string(fromByteCount: transfer.receivedSize, countStyle: .file)) / \(ByteCountFormatter.string(fromByteCount: transfer.expectedSize, countStyle: .file))")
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundColor(.secondary)
                            }
                        }
                        
                        HStack(spacing: 8) {
                            ProgressView(value: transfer.progress)
                                .progressViewStyle(LinearProgressViewStyle(tint: .accentColor))
                                .frame(maxWidth: .infinity)
                            
                            Text("\(Int(transfer.progress * 100))%")
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .foregroundColor(.secondary)
                                .frame(width: 35, alignment: .trailing)
                            
                            Button {
                                withAnimation {
                                    transferManager.cancelTransfer(id: transfer.id)
                                }
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundColor(.secondary.opacity(0.8))
                                    .font(.system(size: 14))
                            }
                            .buttonStyle(PlainButtonStyle())
                            .help("Отменить передачу")
                        }
                    }
                    .padding(8)
                    .background(Color(NSColor.controlBackgroundColor).opacity(0.4))
                    .cornerRadius(6)
                    .padding(.horizontal, 8)
                }
            }
            .animation(.easeInOut(duration: 0.2), value: transferManager.activeTransfers.count)
        } else {
            EmptyView()
        }
    }
}
