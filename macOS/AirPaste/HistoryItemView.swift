import SwiftUI
import AppKit

struct HistoryItemView: View {
    let item: HistoryItem
    let copyAction: () -> Void
    @State private var isHovered = false

    private var isFile: Bool { item.fileURL != nil }



    var body: some View {
        HStack(spacing: 6) {
            // Иконка типа
            Image(systemName: isFile ? "doc.fill" : "doc.on.clipboard")
                .font(.system(size: 11))
                .foregroundColor(isHovered ? .white.opacity(0.8) : .secondary)
                .frame(width: 10, alignment: .center)

            // Текст
            Text(item.text)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
                .foregroundColor(isHovered ? .white : .primary)


            // Кнопка «Показать в Finder» для файлов
            if let fileURL = item.fileURL {
                Button(action: {
                    NSWorkspace.shared.activateFileViewerSelecting([fileURL])
                    NotificationCenter.default.post(name: NSNotification.Name("DismissMenu"), object: nil)
                }) {
                    Image(systemName: "folder")
                        .font(.system(size: 11))
                        .foregroundColor(isHovered ? .white : .secondary)
                }
                .buttonStyle(PlainButtonStyle())
                .help("Показать в Finder")
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(
            (isHovered ? Color.accentColor : Color.clear)
                .cornerRadius(4)
        )
        .onHover { hovering in isHovered = hovering }
        .onTapGesture {
            copyAction()
            NotificationCenter.default.post(name: NSNotification.Name("DismissMenu"), object: nil)
        }
    }
}
