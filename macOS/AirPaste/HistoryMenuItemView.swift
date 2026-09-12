import AppKit
import SwiftUI

/// Нативный NSView для одного элемента истории.
/// Использует enclosingMenuItem.isHighlighted для точно такого же
/// выделения, как у системных пунктов меню (Настройки, Выйти).
final class HistoryMenuItemView: NSView {

    private let item: HistoryItem
    private let copyAction: () -> Void

    // Subviews
    private let iconView    = NSImageView()
    private let textField   = NSTextField(labelWithString: "")
    private let finderButton = NSButton()
    private let saveButton  = NSButton()
    private let stackView   = NSStackView()

    // Отслеживаем highlight через KVO на enclosingMenuItem
    private var highlightObserver: NSKeyValueObservation?

    init(item: HistoryItem, copyAction: @escaping () -> Void) {
        self.item = item
        self.copyAction = copyAction
        super.init(frame: NSRect(x: 0, y: 0, width: 360, height: 22))
        autoresizingMask = [.width]   // растягиваемся вместе с меню
        setupViews()
        setupTracking()
    }

    required init?(coder: NSCoder) { fatalError() }

    // MARK: - Setup

    private var isFile: Bool { item.isFileOrImage }
    
    private var isOldUncachedImage: Bool {
        return (item.text.hasPrefix("history_photo".localized) || 
                item.text.hasPrefix("history_screenshot".localized) ||
                item.text.hasPrefix("Фотография") ||
                item.text.hasPrefix("Скриншот")) &&
               (item.cachedImagePath == nil)
    }

    private func setupViews() {
        // Иконка
        let sfName = item.typeIsImage ? "photo.fill" : (isFile ? "doc.fill" : "doc.on.clipboard")
        let config = NSImage.SymbolConfiguration(pointSize: 11, weight: .regular)
        iconView.image = NSImage(systemSymbolName: sfName, accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
        iconView.imageScaling = .scaleProportionallyDown
        iconView.contentTintColor = .secondaryLabelColor
        iconView.setContentHuggingPriority(.required, for: .horizontal)
        iconView.widthAnchor.constraint(equalToConstant: 13).isActive = true

        // Текст
        textField.stringValue = item.text
        textField.lineBreakMode = .byTruncatingMiddle
        textField.font = NSFont.menuFont(ofSize: 13)
        textField.textColor = .labelColor
        textField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        // Позволяем тексту занимать всё свободное место, выталкивая папку вправо
        textField.setContentHuggingPriority(.init(rawValue: 10), for: .horizontal)

        // Кнопка Finder
        finderButton.image = NSImage(systemSymbolName: "folder",
                                     accessibilityDescription: "Показать в Finder")
        finderButton.bezelStyle = .inline
        finderButton.isBordered = false
        finderButton.contentTintColor = .secondaryLabelColor
        finderButton.target = self
        finderButton.action = #selector(openInFinder)
        finderButton.isHidden = !isFile
        
        // Stack
        stackView.orientation = .horizontal
        stackView.alignment = .centerY
        stackView.spacing = 6
        stackView.addArrangedSubview(iconView)
        stackView.addArrangedSubview(textField)
        
        if isFile {
            stackView.addArrangedSubview(finderButton)
        } else if !isOldUncachedImage {
            // Кнопка Сохранить как файл
            saveButton.image = NSImage(systemSymbolName: "arrow.down.doc.fill", accessibilityDescription: "Сохранить как файл")
            saveButton.bezelStyle = .inline
            saveButton.isBordered = false
            saveButton.contentTintColor = .secondaryLabelColor
            saveButton.target = self
            saveButton.action = #selector(saveAsFile)
            stackView.addArrangedSubview(saveButton)
        }

        addSubview(stackView)
        stackView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            // 16pt слева — это 11pt от левого края выделения (которое на 5pt).
            stackView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            stackView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -13),
            stackView.topAnchor.constraint(equalTo: topAnchor, constant: 1),
            stackView.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -1),
        ])
    }

    private func setupTracking() {
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self, userInfo: nil)
        addTrackingArea(area)
    }

    // MARK: - Highlight

    private var highlighted: Bool = false {
        didSet {
            needsDisplay = true
            let fg: NSColor = highlighted ? .selectedMenuItemTextColor : .labelColor
            let secondary: NSColor = highlighted ? .selectedMenuItemTextColor.withAlphaComponent(0.8) : .secondaryLabelColor
            textField.textColor = fg
            iconView.contentTintColor = secondary
            finderButton.contentTintColor = secondary
            saveButton.contentTintColor = secondary
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // KVO на isHighlighted — самый надёжный способ
        highlightObserver = enclosingMenuItem?.observe(\.isHighlighted, options: [.new]) { [weak self] _, change in
            self?.highlighted = change.newValue ?? false
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        if highlighted {
            NSColor.controlAccentColor.withAlphaComponent(0.85).setFill()
            // Стандартное системное выделение macOS имеет отступы по бокам
            let highlightRect = bounds.insetBy(dx: 5, dy: 0)
            NSBezierPath(roundedRect: highlightRect, xRadius: 4, yRadius: 4).fill()
        } else {
            NSColor.clear.setFill()
            dirtyRect.fill()
        }
        super.draw(dirtyRect)
    }

    // MARK: - Mouse

    override func mouseEntered(with event: NSEvent) { highlighted = true }
    override func mouseExited(with event: NSEvent)  { highlighted = false }

    override func mouseUp(with event: NSEvent) {
        guard let menu = enclosingMenuItem?.menu else { return }
        menu.cancelTracking()
        DispatchQueue.main.async { [weak self] in
            self?.copyAction()
        }
    }

    // MARK: - Actions

    @objc private func openInFinder() {
        guard let url = item.resolvedFileURL, FileManager.default.fileExists(atPath: url.path) else {
            NSSound.beep()
            return
        }
        enclosingMenuItem?.menu?.cancelTracking()
        DispatchQueue.main.async {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    @objc private func saveAsFile() {
        enclosingMenuItem?.menu?.cancelTracking()
        
        let savedDirURL: URL
        if let bookmarkedUrl = BookmarkManager.shared.restoreBookmark() {
            savedDirURL = bookmarkedUrl
        } else {
            let defaultDir = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first!.appendingPathComponent("AirPaste")
            let dirPath = UserDefaults.standard.string(forKey: "save_directory") ?? defaultDir.path
            savedDirURL = URL(fileURLWithPath: dirPath)
        }
        
        if !FileManager.default.fileExists(atPath: savedDirURL.path) {
            try? FileManager.default.createDirectory(at: savedDirURL, withIntermediateDirectories: true)
        }
        
        if item.typeIsImage {
            if let cachePath = item.cachedImagePath {
                let ext = URL(fileURLWithPath: cachePath).pathExtension
                let formatter = DateFormatter()
                formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
                let fileName = "Image_\(formatter.string(from: Date())).\(ext)"
                let destURL = savedDirURL.appendingPathComponent(fileName)
                try? FileManager.default.copyItem(atPath: cachePath, toPath: destURL.path)
                NSWorkspace.shared.activateFileViewerSelecting([destURL])
            }
        } else {
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
            let fileName = "Text_\(formatter.string(from: Date())).txt"
            let destURL = savedDirURL.appendingPathComponent(fileName)
            try? item.text.write(to: destURL, atomically: true, encoding: .utf8)
            NSWorkspace.shared.activateFileViewerSelecting([destURL])
        }
    }
}
