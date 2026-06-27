import SwiftUI
import AppKit

struct ActiveTransfersView: View {
    @ObservedObject var transferManager = FileTransferManager.shared
    
    var body: some View {
        if !transferManager.activeTransfers.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text("Активные загрузки:")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 12)
                    .padding(.top, 4)
                
                ForEach(transferManager.activeTransfers) { transfer in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(transfer.filename)
                                .font(.system(size: 13))
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .help(transfer.filename)
                            Spacer(minLength: 0)
                        }
                        .frame(maxWidth: 290)
                        
                        HStack(spacing: 8) {
                            ProgressView(value: transfer.progress)
                                .progressViewStyle(LinearProgressViewStyle(tint: .accentColor))
                                .frame(maxWidth: .infinity)
                            
                            Text("\(Int(transfer.progress * 100))%")
                                .font(.system(size: 11))
                                .foregroundColor(.secondary)
                                .frame(width: 35, alignment: .trailing)
                            
                            Image(systemName: "xmark.circle.fill")
                                .foregroundColor(.secondary)
                                .font(.system(size: 14))
                                .frame(width: 20, height: 20)
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    transferManager.cancelTransfer(id: transfer.id)
                                }
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 4)
                }
            }
        } else {
            EmptyView()
        }
    }
}
