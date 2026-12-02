import AppKit

@MainActor
final class SavedCCXPicker: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSWindowDelegate {
    enum Choice {
        case open(SavedCCXLibrary.Entry)
        case browse
        case remove(SavedCCXLibrary.Entry)
        case cancel
    }

    private let entries: [SavedCCXLibrary.Entry]
    private let panel: NSPanel
    private let table = NSTableView()
    private let openButton = NSButton()
    private let removeButton = NSButton()
    private var choice: Choice = .cancel

    static func choose(from entries: [SavedCCXLibrary.Entry]) -> Choice {
        let picker = SavedCCXPicker(entries: entries)
        picker.panel.center()
        picker.panel.makeKeyAndOrderFront(nil)
        picker.panel.makeFirstResponder(picker.table)
        NSApp.runModal(for: picker.panel)
        picker.panel.orderOut(nil)
        return picker.choice
    }

    private init(entries: [SavedCCXLibrary.Entry]) {
        self.entries = entries
        let height = CGFloat(124 + 49 * min(max(entries.count, 1), 5))
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 490, height: max(190, height)),
                        styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        super.init()

        panel.title = "Photoshop Plug-ins"
        panel.titleVisibility = .hidden
        panel.appearance = NSApp.keyWindow?.effectiveAppearance
        panel.contentMinSize = NSSize(width: 390, height: 190)
        panel.isReleasedWhenClosed = false
        panel.delegate = self

        let title = NSTextField(labelWithString: "Plug-in Library")
        title.font = .systemFont(ofSize: 23, weight: .semibold)
        let add = NSButton(title: "Add CCX…", target: self, action: #selector(browse))
        add.image = NSImage(systemSymbolName: "plus", accessibilityDescription: nil)
        add.imagePosition = .imageLeading
        let header = NSStackView(views: [title, NSView(), add])
        header.alignment = .centerY
        header.spacing = 12

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = table
        scroll.backgroundColor = .controlBackgroundColor

        table.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("plug-in")))
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.headerView = nil
        table.style = .inset
        table.rowHeight = 46
        table.intercellSpacing = NSSize(width: 0, height: 3)
        table.backgroundColor = .controlBackgroundColor
        table.setAccessibilityLabel("Saved plug-ins")
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(openFromRow)

        removeButton.title = "Remove…"
        removeButton.bezelStyle = .rounded
        removeButton.target = self
        removeButton.action = #selector(remove)
        let cancelButton = NSButton(title: "Cancel", target: self, action: #selector(cancel))
        cancelButton.keyEquivalent = "\u{1b}"
        openButton.title = "Open"
        openButton.bezelStyle = .rounded
        openButton.target = self
        openButton.action = #selector(openSelected)
        openButton.keyEquivalent = "\r"
        openButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 88).isActive = true

        let footer = NSStackView(views: [removeButton, NSView(), cancelButton, openButton])
        footer.alignment = .centerY
        footer.spacing = 8
        let content = NSView()
        panel.contentView = content
        for view in [header, scroll, footer] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
            view.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 22).isActive = true
            view.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -22).isActive = true
        }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: content.topAnchor, constant: 14),
            scroll.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 14),
            footer.topAnchor.constraint(equalTo: scroll.bottomAnchor, constant: 14),
            footer.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -18)
        ])

        panel.initialFirstResponder = table
        table.nextKeyView = add
        add.nextKeyView = removeButton
        removeButton.nextKeyView = cancelButton
        cancelButton.nextKeyView = openButton
        openButton.nextKeyView = table
        if !entries.isEmpty { table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false) }
        updateActions()
    }

    func numberOfRows(in tableView: NSTableView) -> Int { entries.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let entry = entries[row]
        let name = NSTextField(labelWithString: entry.name)
        name.font = .systemFont(ofSize: 13, weight: .semibold)
        name.lineBreakMode = .byTruncatingTail
        name.toolTip = entry.name
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let version = NSTextField(labelWithString: entry.version)
        version.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        version.textColor = .secondaryLabelColor
        version.setAccessibilityLabel("Version \(entry.version)")
        version.lineBreakMode = .byTruncatingTail

        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: "puzzlepiece.extension", accessibilityDescription: nil)
        icon.contentTintColor = .secondaryLabelColor
        icon.setAccessibilityElement(false)

        let cell = NSTableCellView()
        cell.textField = name
        for view in [icon, name, version] {
            view.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(view)
            view.centerYAnchor.constraint(equalTo: cell.centerYAnchor).isActive = true
        }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 14),
            icon.widthAnchor.constraint(equalToConstant: 18),
            name.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 12),
            name.trailingAnchor.constraint(lessThanOrEqualTo: version.leadingAnchor, constant: -12),
            version.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -14),
            version.widthAnchor.constraint(lessThanOrEqualToConstant: 84)
        ])
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) { updateActions() }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        finish(.cancel)
        return false
    }

    private var selectedEntry: SavedCCXLibrary.Entry? {
        entries.indices.contains(table.selectedRow) ? entries[table.selectedRow] : nil
    }

    private func updateActions() {
        openButton.isEnabled = selectedEntry != nil
        removeButton.isEnabled = openButton.isEnabled
    }

    private func finish(_ choice: Choice) {
        self.choice = choice
        NSApp.stopModal()
    }

    @objc private func openFromRow() {
        if table.clickedRow >= 0 { openSelected() }
    }
    @objc private func openSelected() {
        if let selectedEntry { finish(.open(selectedEntry)) }
    }
    @objc private func remove() {
        if let selectedEntry { finish(.remove(selectedEntry)) }
    }
    @objc private func browse() { finish(.browse) }
    @objc private func cancel() { finish(.cancel) }
}
