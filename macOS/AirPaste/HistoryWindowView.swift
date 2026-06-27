import SwiftUI
import AppKit

// MARK: - NSVisualEffectView wrapper (Liquid Glass base)

struct VisualEffectBlur: NSViewRepresentable {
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

// MARK: - Полное окно истории (Liquid Glass)

struct HistoryWindowView: View {
    @ObservedObject private var historyManager = HistoryManager.shared
    @State private var selectedItem: HistoryItem? = nil
    @State private var searchText = ""
    @State private var showClearConfirmation = false

    private var filteredItems: [HistoryItem] {
        if searchText.isEmpty { return historyManager.items }
        return historyManager.items.filter {
            $0.text.localizedCaseInsensitiveContains(searchText)
        }
    }

    var body: some View {
        ZStack {
            // Фон окна — настоящий blur через NSVisualEffectView
            VisualEffectBlur(material: .sidebar, blendingMode: .behindWindow)
                .ignoresSafeArea()

            HSplitView {
                // ─── Левая панель ──────────────────────────────────────
                leftPanel

                // ─── Правая панель: предпросмотр ───────────────────────
                rightPanel
            }
            .background(Color.clear)
        }
        .frame(minWidth: 800, minHeight: 500)
        // Диалог подтверждения очистки
        .alert("Очистить всю историю?", isPresented: $showClearConfirmation) {
            Button("Очистить", role: .destructive) {
                selectedItem = nil
                historyManager.clear()
            }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Это действие нельзя отменить. Все записи истории будут удалены.")
        }
        .onAppear {
            historyManager.cleanupMissingFiles()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            historyManager.cleanupMissingFiles()
            // Сброс выбранного элемента, если он был удален
            if let sel = selectedItem, !historyManager.items.contains(where: { $0.id == sel.id }) {
                selectedItem = nil
            }
        }
    }

    // MARK: - Левая панель

    private var leftPanel: some View {
        VStack(spacing: 0) {
            // Поиск
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundColor(.secondary)
                    .font(.system(size: 13))
                TextField("Поиск...", text: $searchText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                if !searchText.isEmpty {
                    Button { searchText = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundColor(.secondary)
                            .font(.system(size: 13))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(
                VisualEffectBlur(material: .sidebar, blendingMode: .behindWindow)
            )

            Divider()
                .opacity(0.5)

            // Список
            if filteredItems.isEmpty {
                emptyState
            } else {
                List(filteredItems, id: \.id, selection: $selectedItem) { item in
                    HistoryListRow(item: item)
                        .tag(item)
                        .listRowBackground(
                            RoundedRectangle(cornerRadius: 8)
                                .fill(selectedItem?.id == item.id
                                      ? Color.accentColor.opacity(0.18)
                                      : Color.clear)
                                .padding(.horizontal, 4)
                        )
                        .listRowSeparator(.hidden)
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .background(
                    VisualEffectBlur(material: .sidebar, blendingMode: .behindWindow)
                )
            }

            Divider()
                .opacity(0.5)

            // Нижняя панель
            bottomBar
        }
        .frame(minWidth: 240, idealWidth: 300, maxWidth: 360)
        .background(
            VisualEffectBlur(material: .sidebar, blendingMode: .behindWindow)
        )
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Spacer()
            ZStack {
                Circle()
                    .fill(.ultraThinMaterial)
                    .frame(width: 60, height: 60)
                Image(systemName: searchText.isEmpty ? "tray" : "magnifyingglass")
                    .font(.system(size: 26))
                    .foregroundColor(.secondary)
            }
            Text(searchText.isEmpty ? "История пуста" : "Ничего не найдено")
                .foregroundColor(.secondary)
                .font(.system(size: 14))
            Spacer()
        }
    }

    private var bottomBar: some View {
        HStack {
            Text("\(historyManager.items.count) объект\(historyManager.items.count == 1 ? "" : "ов")")
                .font(.system(size: 11))
                .foregroundColor(.secondary)
            Spacer()
            Button {
                showClearConfirmation = true
            } label: {
                Label("Очистить", systemImage: "trash")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.red)
            }
            .buttonStyle(.plain)
            .disabled(historyManager.items.isEmpty)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(
            VisualEffectBlur(material: .sidebar, blendingMode: .behindWindow)
        )
    }

    // MARK: - Правая панель

    private var rightPanel: some View {
        Group {
            if let item = selectedItem {
                HistoryDetailView(item: item) {
                    historyManager.remove(item)
                    if selectedItem?.id == item.id {
                        selectedItem = nil
                    }
                }
            } else {
                VStack(spacing: 16) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 20)
                            .fill(.ultraThinMaterial)
                            .frame(width: 80, height: 80)
                        Image(systemName: "clock.arrow.circlepath")
                            .font(.system(size: 36))
                            .foregroundColor(.secondary.opacity(0.6))
                    }
                    Text("Выберите запись из списка")
                        .foregroundColor(.secondary)
                        .font(.system(size: 14))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: 400, maxWidth: .infinity)
        .ignoresSafeArea(.all, edges: .top)
    }
}

// MARK: - Строка в списке

private struct HistoryListRow: View {
    let item: HistoryItem

    private var iconName: String {
        if item.typeIsImage { return "photo.fill" }
        if item.fileURL != nil { return "doc.fill" }
        return "doc.text.fill"
    }

    private var iconColor: Color {
        if item.typeIsImage { return .blue }
        if item.fileURL != nil { return .orange }
        return .gray
    }

    var body: some View {
        HStack(spacing: 10) {
            // Миниатюра или иконка
            Group {
                if item.typeIsImage,
                   let path = item.cachedImagePath ?? item.fileURL?.path,
                   let img = NSImage(contentsOfFile: path) {
                    Image(nsImage: img)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 38, height: 38)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8)
                                .stroke(Color.white.opacity(0.2), lineWidth: 0.5)
                        )
                } else {
                    ZStack {
                        RoundedRectangle(cornerRadius: 8)
                            .fill(iconColor.opacity(0.13))
                            .frame(width: 38, height: 38)
                        Image(systemName: iconName)
                            .font(.system(size: 16, weight: .medium))
                            .foregroundColor(iconColor)
                    }
                }
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(item.text)
                    .font(.system(size: 12.5))
                    .lineLimit(2)
                    .foregroundColor(.primary)

                Text(item.timestamp, style: .relative)
                    .font(.system(size: 10.5))
                    .foregroundColor(.secondary)
            }
        }
        .padding(.vertical, 3)
        .padding(.horizontal, 4)
        .contentShape(Rectangle())
    }
}

// MARK: - Детальный просмотр

private struct HistoryDetailView: View {
    let item: HistoryItem
    var onDelete: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 12) {
                // Компактная верхняя панель (в пустом пространстве заголовка)
                HStack(alignment: .firstTextBaseline) {
                    Text(item.timestamp, style: .date)
                        .font(.system(size: 14, weight: .semibold))
                    Text(item.timestamp, style: .time)
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.top, 24) // Сдвигаем вниз под высоту светофоров
                
                // Кнопки действий (растягиваются на всю ширину)
                HStack(spacing: 8) {
                    GlassActionButton(
                        title: "Скопировать",
                        icon: "doc.on.clipboard",
                        color: .accentColor,
                        action: copyItem
                    )

                    if item.fileURL != nil {
                        GlassActionButton(
                            title: "Finder",
                            icon: "folder",
                            color: .orange,
                            action: openInFinder
                        )
                    } else if item.typeIsImage, item.cachedImagePath != nil {
                        GlassActionButton(
                            title: "Сохранить",
                            icon: "square.and.arrow.down",
                            color: .green,
                            action: saveImage
                        )
                    }
                    
                    GlassActionButton(
                        title: "Удалить",
                        icon: "trash",
                        color: .red,
                        action: onDelete
                    )
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 14)
            }
            .background(
                Rectangle()
                    .fill(.ultraThinMaterial)
                    .shadow(color: .black.opacity(0.05), radius: 3, y: 1)
            )
            
            Divider()
            
            // Основной контент (текст или изображение)
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    // Предпросмотр изображения
                    if item.typeIsImage,
                       let path = item.cachedImagePath ?? item.fileURL?.path,
                       let img = NSImage(contentsOfFile: path) {
                        Image(nsImage: img)
                            .resizable()
                            .scaledToFit()
                            .cornerRadius(14)
                            .shadow(color: .black.opacity(0.12), radius: 10, y: 4)
                            .frame(maxWidth: .infinity)
                            .overlay(
                                RoundedRectangle(cornerRadius: 14)
                                    .stroke(Color.white.opacity(0.18), lineWidth: 1)
                            )
                    } else if !item.typeIsImage && item.fileURL == nil {
                        // Текст
                        Text(item.text)
                            .font(.system(size: 13))
                            .textSelection(.enabled)
                            .padding(16)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(
                                RoundedRectangle(cornerRadius: 14)
                                    .fill(.ultraThinMaterial)
                                    .shadow(color: .black.opacity(0.06), radius: 4, y: 2)
                            )
                    }
                }
                .padding(20)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var shortTitle: String {
        if item.typeIsImage { return "Изображение" }
        if item.fileURL != nil { return item.fileURL?.lastPathComponent ?? item.text }
        return item.text.count > 80 ? String(item.text.prefix(80)) + "…" : item.text
    }

    private func copyItem() {
        if item.typeIsImage,
           let path = item.cachedImagePath ?? item.fileURL?.path,
           let img = NSImage(contentsOfFile: path) {
            ClipboardManager.shared.copyImageWithoutHistory(img)
        } else if let url = item.fileURL {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.writeObjects([url as NSPasteboardWriting])
        } else {
            ClipboardManager.shared.copyTextWithoutHistory(item.text)
        }
    }

    private func openInFinder() {
        guard let url = item.fileURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    private func saveImage() {
        guard let cachePath = item.cachedImagePath else { return }
        let defaultDir = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)
            .first!.appendingPathComponent("AirPaste")
        try? FileManager.default.createDirectory(at: defaultDir, withIntermediateDirectories: true)
        let ext = URL(fileURLWithPath: cachePath).pathExtension
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let destURL = defaultDir.appendingPathComponent("Image_\(formatter.string(from: Date())).\(ext)")
        try? FileManager.default.copyItem(atPath: cachePath, toPath: destURL.path)
        NSWorkspace.shared.activateFileViewerSelecting([destURL])
    }
}

// MARK: - Стеклянная кнопка действия

private struct GlassActionButton: View {
    let title: String
    let icon: String
    let color: Color
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Spacer(minLength: 0)
                Image(systemName: icon)
                    .font(.system(size: 12, weight: .semibold))
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                Spacer(minLength: 0)
            }
            .foregroundColor(color)
            .padding(.vertical, 8)
            .background(
                ZStack {
                    RoundedRectangle(cornerRadius: 10)
                        .fill(.ultraThinMaterial)
                    RoundedRectangle(cornerRadius: 10)
                        .fill(color.opacity(isHovered ? 0.15 : 0.08))
                    RoundedRectangle(cornerRadius: 10)
                        .stroke(color.opacity(0.25), lineWidth: 0.5)
                }
            )
            .scaleEffect(isHovered ? 1.02 : 1.0)
            .animation(.easeOut(duration: 0.12), value: isHovered)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}
