import SwiftUI
import AppKit

// MARK: - Thumbnail Cache (Zero-Lag Performance)

final class HistoryThumbnailCache {
    static let shared = HistoryThumbnailCache()
    private let cache = NSCache<NSString, NSImage>()
    
    init() {
        cache.countLimit = 100
        cache.totalCostLimit = 50 * 1024 * 1024 // 50 MB
    }
    
    func image(for path: String) -> NSImage? {
        if let cached = cache.object(forKey: path as NSString) {
            return cached
        }
        guard let img = NSImage(contentsOfFile: path) else { return nil }
        cache.setObject(img, forKey: path as NSString)
        return img
    }
}

// MARK: - Фильтры категорий

enum HistoryCategory: String, CaseIterable, Identifiable {
    case all
    case text
    case images
    case files
    
    var id: String { rawValue }
    
    var localizedTitle: String {
        switch self {
        case .all: return "history_filter_all".localized
        case .text: return "history_filter_text".localized
        case .images: return "history_filter_images".localized
        case .files: return "history_filter_files".localized
        }
    }
    
    var iconName: String {
        switch self {
        case .all: return "square.stack.3d.up"
        case .text: return "doc.text"
        case .images: return "photo"
        case .files: return "folder"
        }
    }
}

// MARK: - Главное окно истории (Нативный macOS интерфейс & Liquid Glass)

struct HistoryWindowView: View {
    @ObservedObject private var historyManager = HistoryManager.shared
    @State private var selectedItem: HistoryItem? = nil
    @State private var selectedCategory: HistoryCategory = .all
    @State private var searchText = ""
    @State private var showClearConfirmation = false
    @State private var copiedItemId: UUID? = nil

    private var filteredItems: [HistoryItem] {
        historyManager.items.filter { item in
            // Фильтрация по категории
            switch selectedCategory {
            case .all:
                break
            case .text:
                if item.typeIsImage || item.fileURL != nil { return false }
            case .images:
                if !item.typeIsImage { return false }
            case .files:
                if item.fileURL == nil { return false }
            }
            
            // Фильтрация по строке поиска
            if !searchText.isEmpty {
                let matchText = item.text.localizedCaseInsensitiveContains(searchText)
                let matchFileName = item.fileURL?.lastPathComponent.localizedCaseInsensitiveContains(searchText) ?? false
                if !matchText && !matchFileName { return false }
            }
            return true
        }
    }

    var body: some View {
        NavigationSplitView {
            sidebarContent
                .navigationSplitViewColumnWidth(min: 260, ideal: 300, max: 380)
        } detail: {
            detailContent
        }
        .frame(minWidth: 760, minHeight: 480)
        .background(.ultraThinMaterial)
        .alert("history_clear_confirm_title".localized, isPresented: $showClearConfirmation) {
            Button("history_btn_delete".localized, role: .destructive) {
                selectedItem = nil
                historyManager.clear()
            }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text(String(format: "history_clear_confirm_msg".localized, historyManager.items.count))
        }
        .onAppear {
            historyManager.cleanupMissingFiles()
            if selectedItem == nil, let first = filteredItems.first {
                selectedItem = first
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            historyManager.cleanupMissingFiles()
            if let sel = selectedItem, !historyManager.items.contains(where: { $0.id == sel.id }) {
                selectedItem = filteredItems.first
            }
        }
    }

    // MARK: - Боковая панель (Sidebar)

    private var sidebarContent: some View {
        VStack(spacing: 0) {
            // Сегментированный фильтр категорий
            Picker("Категория", selection: $selectedCategory) {
                ForEach(HistoryCategory.allCases) { cat in
                    Label(cat.localizedTitle, systemImage: cat.iconName)
                        .tag(cat)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            Divider()
                .opacity(0.4)

            // Список элементов истории
            if filteredItems.isEmpty {
                emptyState
            } else {
                List(filteredItems, id: \.id, selection: $selectedItem) { item in
                    HistoryListRow(item: item)
                        .tag(item)
                        .listRowInsets(EdgeInsets(top: 4, leading: 6, bottom: 4, trailing: 6))
                        .listRowBackground(
                            RoundedRectangle(cornerRadius: 8)
                                .fill(selectedItem?.id == item.id
                                      ? Color.accentColor.opacity(0.18)
                                      : Color.clear)
                        )
                }
                .listStyle(.sidebar)
                .scrollContentBackground(.hidden)
            }

            Divider()
                .opacity(0.4)

            // Нижняя строка статуса и кнопка очистки
            sidebarBottomBar
        }
        .searchable(text: $searchText, prompt: Text("history_search_placeholder".localized))
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Spacer()
            ZStack {
                Circle()
                    .fill(Color.secondary.opacity(0.12))
                    .frame(width: 54, height: 54)
                Image(systemName: searchText.isEmpty ? selectedCategory.iconName : "magnifyingglass")
                    .font(.system(size: 22))
                    .foregroundColor(.secondary)
            }
            Text(searchText.isEmpty ? "history_empty_title".localized : "history_not_found".localized)
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(.primary)
            Text(searchText.isEmpty ? "history_empty_subtitle".localized : "")
                .font(.system(size: 11))
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 20)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var sidebarBottomBar: some View {
        HStack {
            Text(String(format: "history_items_count".localized, historyManager.items.count))
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(.secondary)
            
            Spacer()
            
            Button(role: .destructive) {
                showClearConfirmation = true
            } label: {
                Label("history_clear_all".localized, systemImage: "trash")
                    .font(.system(size: 11, weight: .medium))
            }
            .buttonStyle(.borderless)
            .disabled(historyManager.items.isEmpty)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    // MARK: - Детальная панель (Detail View)

    private var detailContent: some View {
        Group {
            if let item = selectedItem {
                HistoryDetailView(
                    item: item,
                    isCopied: copiedItemId == item.id,
                    onCopy: {
                        copyItem(item)
                    },
                    onDelete: {
                        deleteItem(item)
                    }
                )
            } else {
                VStack(spacing: 14) {
                    ZStack {
                        Circle()
                            .fill(Color.secondary.opacity(0.1))
                            .frame(width: 64, height: 64)
                        Image(systemName: "clock.arrow.circlepath")
                            .font(.system(size: 28))
                            .foregroundColor(.secondary.opacity(0.6))
                    }
                    Text("history_select_prompt".localized)
                        .foregroundColor(.secondary)
                        .font(.system(size: 13, weight: .medium))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Действия

    private func copyItem(_ item: HistoryItem) {
        NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .default)
        
        if item.typeIsImage,
           let path = item.cachedImagePath ?? item.fileURL?.path,
           let img = HistoryThumbnailCache.shared.image(for: path) ?? NSImage(contentsOfFile: path) {
            ClipboardManager.shared.copyImageWithoutHistory(img)
        } else if let url = item.fileURL {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.writeObjects([url as NSPasteboardWriting])
        } else {
            ClipboardManager.shared.copyTextWithoutHistory(item.text)
        }
        
        withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) {
            copiedItemId = item.id
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            if copiedItemId == item.id {
                withAnimation { copiedItemId = nil }
            }
        }
    }

    private func deleteItem(_ item: HistoryItem) {
        historyManager.remove(item)
        if selectedItem?.id == item.id {
            selectedItem = filteredItems.first
        }
    }
}

// MARK: - Строка списка (HistoryListRow)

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
        return .accentColor
    }

    var body: some View {
        HStack(spacing: 10) {
            // Превью миниатюры или иконка
            if item.typeIsImage,
               let path = item.cachedImagePath ?? item.fileURL?.path,
               let img = HistoryThumbnailCache.shared.image(for: path) {
                Image(nsImage: img)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 36, height: 36)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(Color.white.opacity(0.2), lineWidth: 0.5)
                    )
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(iconColor.opacity(0.14))
                        .frame(width: 36, height: 36)
                    Image(systemName: iconName)
                        .font(.system(size: 16, weight: .medium))
                        .foregroundColor(iconColor)
                }
            }

            // Текст и дата
            VStack(alignment: .leading, spacing: 2) {
                Text(displayTitle)
                    .font(.system(size: 12.5, weight: .medium))
                    .lineLimit(1)
                    .foregroundColor(.primary)

                HStack(spacing: 6) {
                    Text(item.timestamp, style: .relative)
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                    
                    if let ext = item.fileURL?.pathExtension.uppercased(), !ext.isEmpty {
                        Text(ext)
                            .font(.system(size: 8.5, weight: .bold))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.secondary.opacity(0.15)))
                            .foregroundColor(.secondary)
                    }
                }
            }
            
            Spacer(minLength: 0)
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
    }

    private var displayTitle: String {
        if let filename = item.fileURL?.lastPathComponent {
            return filename
        }
        return item.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Детальный просмотр элемента (HistoryDetailView)

private struct HistoryDetailView: View {
    let item: HistoryItem
    let isCopied: Bool
    var onCopy: () -> Void
    var onDelete: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            // Верхняя плашка действий
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.timestamp, style: .date)
                        .font(.system(size: 13, weight: .semibold))
                    Text(item.timestamp, style: .time)
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                }
                
                Spacer()
                
                // Кнопки управления
                HStack(spacing: 8) {
                    // Скопировать
                    Button(action: onCopy) {
                        Label(
                            isCopied ? "history_btn_copied".localized : "history_btn_copy".localized,
                            systemImage: isCopied ? "checkmark" : "doc.on.clipboard"
                        )
                        .font(.system(size: 12, weight: .medium))
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(isCopied ? .green : .accentColor)
                    
                    // Показать в Finder (для файлов)
                    if item.fileURL != nil {
                        Button(action: openInFinder) {
                            Label("history_btn_finder".localized, systemImage: "folder")
                                .font(.system(size: 12, weight: .medium))
                        }
                        .buttonStyle(.bordered)
                    }
                    
                    // Сохранить (для картинок)
                    if item.typeIsImage, item.cachedImagePath != nil {
                        Button(action: saveImage) {
                            Label("history_btn_save".localized, systemImage: "square.and.arrow.down")
                                .font(.system(size: 12, weight: .medium))
                        }
                        .buttonStyle(.bordered)
                    }
                    
                    // Удалить
                    Button(action: onDelete) {
                        Image(systemName: "trash")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(.red)
                    }
                    .buttonStyle(.bordered)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(.bar)

            Divider()

            // Основная область контента
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if item.typeIsImage,
                       let path = item.cachedImagePath ?? item.fileURL?.path,
                       let img = HistoryThumbnailCache.shared.image(for: path) ?? NSImage(contentsOfFile: path) {
                        
                        // Изображение
                        VStack(alignment: .center, spacing: 12) {
                            Image(nsImage: img)
                                .resizable()
                                .scaledToFit()
                                .cornerRadius(12)
                                .shadow(color: .black.opacity(0.12), radius: 8, y: 4)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 12)
                                        .stroke(Color.white.opacity(0.2), lineWidth: 1)
                                )
                                .frame(maxWidth: .infinity)
                            
                            HStack(spacing: 12) {
                                Label("\(Int(img.size.width)) × \(Int(img.size.height)) px", systemImage: "aspectratio")
                                    .font(.system(size: 11))
                                    .foregroundColor(.secondary)
                            }
                        }
                        .padding(.top, 10)
                        
                    } else if let fileURL = item.fileURL {
                        
                        // Файл
                        HStack(spacing: 16) {
                            ZStack {
                                RoundedRectangle(cornerRadius: 12)
                                    .fill(Color.orange.opacity(0.15))
                                    .frame(width: 56, height: 56)
                                Image(systemName: "doc.fill")
                                    .font(.system(size: 26))
                                    .foregroundColor(.orange)
                            }
                            
                            VStack(alignment: .leading, spacing: 4) {
                                Text(fileURL.lastPathComponent)
                                    .font(.system(size: 14, weight: .semibold))
                                    .textSelection(.enabled)
                                
                                Text(fileURL.path)
                                    .font(.system(size: 11))
                                    .foregroundColor(.secondary)
                                    .lineLimit(2)
                                    .textSelection(.enabled)
                            }
                            Spacer()
                        }
                        .padding(16)
                        .background(
                            RoundedRectangle(cornerRadius: 12)
                                .fill(.ultraThinMaterial)
                        )
                        
                    } else {
                        
                        // Текстовое содержимое
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Label("\(item.text.count) символов", systemImage: "text.quote")
                                    .font(.system(size: 11))
                                    .foregroundColor(.secondary)
                                Spacer()
                            }
                            
                            Text(item.text)
                                .font(.system(size: 13, design: looksLikeCode(item.text) ? .monospaced : .default))
                                .textSelection(.enabled)
                                .padding(16)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(
                                    RoundedRectangle(cornerRadius: 12)
                                        .fill(.ultraThinMaterial)
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 12)
                                                .stroke(Color.white.opacity(0.12), lineWidth: 0.5)
                                        )
                                )
                        }
                    }
                }
                .padding(16)
            }
        }
    }

    private func looksLikeCode(_ text: String) -> Bool {
        let codeIndicators = ["func ", "class ", "import ", "let ", "var ", "{", "}", "def ", "const ", "return ", "if ", "public ", "private "]
        return codeIndicators.contains(where: { text.contains($0) })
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
