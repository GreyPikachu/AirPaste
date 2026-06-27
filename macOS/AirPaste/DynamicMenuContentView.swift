import SwiftUI
import AppKit

/// Единый реактивный вид для динамической части меню.
/// Обновляется автоматически через @ObservedObject, не требуя пересборки NSMenu.
struct DynamicMenuContentView: View {
    @ObservedObject var historyManager = HistoryManager.shared
    @ObservedObject var transferManager = FileTransferManager.shared
    var onHeightChanged: ((CGFloat) -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {

            // ── Активные передачи ──────────────────────────────────────
            if !transferManager.activeTransfers.isEmpty {
                ActiveTransfersView()
                    .padding(.bottom, 4)
                Divider()
            }

            // ── Заголовок истории ──────────────────────────────────────
            Text("menu_recent_syncs".localized)
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.top, 6)
                .padding(.bottom, 2)

            // ── Элементы истории ───────────────────────────────────────
            if historyManager.items.isEmpty {
                Text("menu_no_history".localized)
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
            } else {
                ForEach(historyManager.items) { item in
                    HistoryItemView(item: item) {
                        ClipboardManager.shared.copyText(item.text)
                    }
                }
            }

        }
        .padding(.bottom, 4)
        .frame(width: 320, alignment: .leading)
        .background(
            GeometryReader { geo in
                Color.clear
                    .onAppear {
                        onHeightChanged?(geo.size.height)
                    }
                    .onChange(of: geo.size.height) { newHeight in
                        onHeightChanged?(newHeight)
                    }
            }
        )
    }
}
