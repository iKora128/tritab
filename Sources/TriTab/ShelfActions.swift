import AppKit
import TriTabCore

// MARK: - 右クリックメニューと、選んだ項目への操作

extension ShelfController {
    /// 項目の右クリックメニュー。選んである項目の上なら選んだもの全部、そうでなければその項目だけが対象。
    /// view は、共有の一覧を出すときの基準にする項目
    func contextMenu(for id: UUID, from view: NSView) -> NSMenu {
        if !isSelected(id) { select(id) }
        refreshItems(selectedItems.map(\.id))
        let targets = selectedItems
        let available = targets.filter(\.isAvailable)
        let n = targets.count
        let fileCount = targets.reduce(0) { $0 + $1.files.count }

        let menu = NSMenu()
        menu.autoenablesItems = false
        // 1 つのときは、どう置いたものかを先頭に出す
        if n == 1, let item = targets.first {
            let info = NSMenuItem(title: item.summary, action: nil, keyEquivalent: "")
            info.isEnabled = false
            if let badge = item.badge {
                info.image = NSImage(systemSymbolName: badge.symbol, accessibilityDescription: nil)?
                    .withSymbolConfiguration(.init(pointSize: 12, weight: .semibold).applying(.init(paletteColors: [badge.color])))
            }
            menu.addItem(info)
            menu.addItem(.separator())
        }
        menu.addItem(action(fileCount > 1 ? L("\(fileCount) 項目を開く", "Open \(fileCount) Items") : L("開く", "Open"),
                            enabled: !available.isEmpty) { [weak self] in self?.open(available) })
        menu.addItem(action(fileCount > 1 ? L("\(fileCount) 項目を Quick Look", "Quick Look \(fileCount) Items") : "Quick Look",
                            enabled: !available.isEmpty) { [weak self] in self?.showQuickLook(available) })
        menu.addItem(action(L("Finder で表示", "Show in Finder"), enabled: !available.isEmpty) { [weak self] in
            self?.reveal(available)
        })
        // 送る。AirDrop は送り先を選ぶ画面をすぐに出す。「共有」からは、メッセージやメールなども選べる
        menu.addItem(.separator())
        let airDropItem = action(fileCount > 1 ? L("\(fileCount) 項目を AirDrop で送る", "AirDrop \(fileCount) Items")
                                               : L("AirDrop で送る", "AirDrop"),
                                 enabled: !available.isEmpty) { [weak self] in self?.airDrop(available) }
        airDropItem.image = NSSharingService(named: .sendViaAirDrop)?.image
        menu.addItem(airDropItem)
        let shareItem = action(L("共有…", "Share…"), enabled: !available.isEmpty) { [weak self, weak view] in
            if let view { self?.share(available, from: view) }
        }
        shareItem.image = NSImage(systemSymbolName: "square.and.arrow.up", accessibilityDescription: nil)
        menu.addItem(shareItem)
        let references = targets.filter { $0.kind == .reference }
        if !references.isEmpty {
            menu.addItem(.separator())
            let copyable = references.filter(\.isAvailable).map(\.id)
            let title = references.count > 1 ? L("コピーに切り替える（\(references.count) 項目）", "Make Copies of \(references.count) Items on the Shelf")
                                             : L("コピーに切り替える", "Make a Copy on the Shelf")
            let make = action(title, enabled: !copyable.isEmpty) { [weak self] in self?.makeCopies(copyable) }
            make.toolTip = L("複製を作って、コピーとして置き直します。元のファイルはそのままで、このあと外へドラッグすると複製のほうが移動します",
                             "The original stays where it is. Dragging out then moves the shelf’s copy instead of the original.")
            menu.addItem(make)
        }
        let groups = targets.filter(\.isGroup).map(\.id)
        if !groups.isEmpty {
            menu.addItem(.separator())
            let ungroup = action(L("1 つずつに分ける", "Ungroup"), enabled: groups.contains { !isCopying($0) }) { [weak self] in
                self?.ungroup(groups)
            }
            ungroup.toolTip = L("まとめて置いたファイルを、1 つずつの項目に分けます",
                                "Splits the stack into separate items on the shelf.")
            menu.addItem(ungroup)
        }
        menu.addItem(.separator())
        let ids = targets.map(\.id)
        let remove = action(n > 1 ? L("\(n) 項目をトレイから削除", "Remove \(n) Items from Shelf") : L("トレイから削除", "Remove from Shelf")) {
            [weak self] in self?.remove(ids)
        }
        var notes: [String] = []
        if targets.contains(where: { $0.kind != .reference }) {
            notes.append(L("コピーとメモはゴミ箱に入れます。", "Copies and notes are moved to the Trash."))
        }
        if targets.contains(where: { $0.kind == .reference }) {
            notes.append(L("参照で置いたものは、元のファイルを削除しません。", "For references, the original files are kept."))
        }
        remove.toolTip = notes.joined(separator: L("", " "))
        menu.addItem(remove)
        return menu
    }

    /// 項目のないところの右クリックメニュー
    func backgroundMenu() -> NSMenu? {
        guard !items.isEmpty else { return nil }
        let menu = NSMenu()
        menu.autoenablesItems = false
        let all = action(L("すべてを選択", "Select All")) { [weak self] in self?.selectAll() }
        all.keyEquivalent = "a" // ⌘A（トレイが開いているあいだ効く）
        menu.addItem(all)
        menu.addItem(action(L("トレイを空にする", "Clear Shelf")) { [weak self] in self?.removeAll() })
        return menu
    }

    /// メニューを出す。開いているあいだはトレイを閉じない
    func popUp(_ menu: NSMenu, with event: NSEvent, for view: NSView) {
        menuOpen = true
        NSMenu.popUpContextMenu(menu, with: event, for: view)
        menuOpen = false
        scheduleSettle(after: 0.25)
    }

    func open(_ targets: [ShelfItem]) {
        let urls = current(targets).flatMap(\.files).filter(\.isAvailable).map(\.url)
        guard !urls.isEmpty else { return NSSound.beep() }
        urls.forEach { NSWorkspace.shared.open($0) }
    }

    /// Finder で表示（参照は元の場所、コピーはトレイの中の場所）
    func reveal(_ targets: [ShelfItem]) {
        let urls = current(targets).flatMap(\.files).filter(\.isAvailable).map(\.url)
        guard !urls.isEmpty else { return NSSound.beep() }
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }

    /// AirDrop で送る。送り先（近くの iPhone や Mac）を選ぶ画面をすぐに出す
    func airDrop(_ targets: [ShelfItem]) {
        let urls = ShelfRules.sharedURLs(of: current(targets))
        guard let service = NSSharingService(named: .sendViaAirDrop), !urls.isEmpty,
              service.canPerform(withItems: urls) else { return NSSound.beep() }
        rememberAppBeforeSharing()
        service.delegate = self
        service.perform(withItems: urls)
    }

    /// 上の帯のボタン: 選んだ項目を、選んでいなければトレイの中身を全部、AirDrop で送る
    func airDropSelectionOrAll() {
        airDrop(selectedItems.isEmpty ? items : selectedItems)
    }

    /// 共有の一覧（AirDrop・メッセージ・メールなど）を、項目のすぐ下に出す
    func share(_ targets: [ShelfItem], from view: NSView) {
        let urls = ShelfRules.sharedURLs(of: current(targets))
        guard !urls.isEmpty else { return NSSound.beep() }
        rememberAppBeforeSharing()
        let picker = NSSharingServicePicker(items: urls)
        picker.delegate = self
        sharePicker = picker // 一覧を出しているあいだは、トレイを閉じない（scheduleSettle）
        // 一覧は、TriTab が前面のアプリでないと出ない。前に出してから出す（閉じたら sharingEnded で元のアプリへ戻す）
        NSApp.activate(ignoringOtherApps: true)
        picker.show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
        NotificationCenter.default.addObserver(self, selector: #selector(appResignedWhileSharing),
                                               name: NSApplication.didResignActiveNotification, object: nil)
        // 前に出られなかったときは、一覧も出ていない
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            if !NSApp.isActive { self?.sharePickerClosed(picker) }
        }
    }

    /// 一覧は、ほかのアプリへ移ると閉じる。閉じた知らせ（didChoose）が来なくても、トレイが開いたままにならないようにする
    @objc private func appResignedWhileSharing() {
        if let sharePicker { sharePickerClosed(sharePicker) }
    }

    /// 共有の一覧が閉じた。トレイを、いつもどおり閉じられるようにする
    fileprivate func sharePickerClosed(_ picker: NSSharingServicePicker) {
        guard sharePicker === picker else { return }
        sharePicker = nil
        NotificationCenter.default.removeObserver(self, name: NSApplication.didResignActiveNotification, object: nil)
        scheduleSettle(after: 0.25)
    }

    /// AirDrop の送り先を選ぶ画面などは、出るときに macOS が TriTab を前面のアプリにする。
    /// 閉じたあとも TriTab が前面のままだと、キーボードで打ったものが TriTab に来てしまう（画面は前のアプリのまま見えるのに）。
    /// それで、送る前に使っていたアプリを覚えておき、閉じたらそこへ戻す
    private func rememberAppBeforeSharing() {
        let front = NSWorkspace.shared.frontmostApplication
        appBeforeSharing = front == NSRunningApplication.current ? nil : front
    }

    /// 送り終えたか、送らずに閉じた
    fileprivate func sharingEnded() {
        guard let app = appBeforeSharing else { return }
        appBeforeSharing = nil
        // メールなど、ほかのアプリが開いたときは、そのアプリのままにする
        guard NSApp.isActive, !app.isTerminated else { return }
        app.activate()
    }

    /// 場所を確かめ直した、いまの項目（元のファイルがあとから動いていても、その先を開けるように）
    private func current(_ targets: [ShelfItem]) -> [ShelfItem] {
        let ids = targets.map(\.id)
        refreshItems(ids)
        return items.filter { ids.contains($0.id) }
    }

    private func action(_ title: String, enabled: Bool = true, _ handler: @escaping () -> Void) -> NSMenuItem {
        let item = ClosureMenuItem(title: title, handler: handler)
        item.isEnabled = enabled
        return item
    }
}

extension ShelfController: NSSharingServicePickerDelegate {
    /// 送り方を選んだか、選ばずに閉じた
    func sharingServicePicker(_ picker: NSSharingServicePicker, didChoose service: NSSharingService?) {
        sharePickerClosed(picker)
        if service == nil { sharingEnded() }
    }

    /// 選んだ送り方（AirDrop など）が終わったら知らせてもらう
    func sharingServicePicker(_ picker: NSSharingServicePicker,
                              delegateFor sharingService: NSSharingService) -> NSSharingServiceDelegate? { self }
}

/// 送る画面を閉じると、送ったときも送らずに閉じたときも、どちらかが呼ばれる
/// （AirDrop は、キャンセルで閉じても didShareItems が来る）
extension ShelfController: NSSharingServiceDelegate {
    func sharingService(_ sharingService: NSSharingService, didShareItems items: [Any]) {
        sharingEnded()
    }

    func sharingService(_ sharingService: NSSharingService, didFailToShareItems items: [Any], error: Error) {
        sharingEnded()
    }
}

// MARK: - 項目の見せ方

extension ShelfItem {
    /// 受け口のアイコンと項目の印（同じ形にして、どちらで置いたかを覚えやすくする）
    static func symbol(for mode: ShelfDropMode) -> String {
        mode == .copy ? "doc.on.doc.fill" : "link"
    }

    static func color(for mode: ShelfDropMode) -> NSColor {
        mode == .copy ? NSColor(srgbRed: 0.2, green: 0.78, blue: 0.45, alpha: 1) // 緑（コピーの「+」と同じ系統）
                      : NSColor(srgbRed: 0.3, green: 0.6, blue: 1, alpha: 1)     // 青（リンク）
    }

    /// メモの色（付箋の黄色）
    static let noteColor = NSColor(srgbRed: 1, green: 0.8, blue: 0.26, alpha: 1)

    /// 右下の印。メモには付けない（付箋の見た目でわかる）。まとめは、見つからないファイルが 1 つでもあれば知らせる
    var badge: (symbol: String, color: NSColor)? {
        if isGroup, missingCount > 0, status != .copying { return ("exclamationmark", .systemOrange) }
        switch (kind, status) {
        case (_, .missing): return ("exclamationmark", .systemOrange)
        case (_, .trashed): return ("trash.fill", .systemOrange)
        case (.memo, _): return nil
        case (.copy, _): return (Self.symbol(for: .copy), Self.color(for: .copy))
        case (.reference, _): return (Self.symbol(for: .reference), Self.color(for: .reference))
        }
    }

    /// 右クリックメニューの先頭に出す、どう置いたものかの一言
    var summary: String {
        if isGroup {
            let how = status == .copying ? L("コピーしています…", "copying to the shelf…")
                : kind == .copy ? L("コピー", "copies on the shelf") : L("参照", "references")
            let missing = missingCount > 0 ? L("。\(missingCount) 個が見つかりません", "; \(missingCount) not found") : ""
            return L("まとめて置いた \(files.count) 項目（\(how)\(missing)）", "Stack of \(files.count) items (\(how)\(missing))")
        }
        switch (kind, status) {
        case (.memo, _): return L("メモ", "Note")
        case (_, .copying): return L("コピーしています…", "Copying to the shelf…")
        case (.reference, .missing): return L("元のファイルが見つかりません", "Original file not found")
        case (.reference, .trashed): return L("元のファイルはゴミ箱の中です", "The original is in the Trash")
        case (.reference, _): return L("参照（元の場所：\(Self.folderName(of: url))）", "Reference (in \(Self.folderName(of: url)))")
        case (.copy, .missing): return L("コピーが見つかりません", "The copy on the shelf is missing")
        case (.copy, _):
            if let link = ShelfLibrary.linkTarget(of: url) {
                let site = link.host ?? link.absoluteString
                return L("リンク（\(site)）", "Link (\(site))")
            }
            guard let sourceURL else { return L("コピー（貼り付けやドロップで置いたもの）", "Copy (pasted or dropped)") }
            return L("コピー（元の場所：\(Self.folderName(of: sourceURL))）", "Copy on the shelf (from \(Self.folderName(of: sourceURL)))")
        }
    }

    /// ツールチップ。場所と外へドラッグしたらどうなるかに、置いた日時を添える（自動で削除する設定なら、削除されるころも）
    func tooltip(removingAfter limit: TimeInterval?) -> String {
        guard status != .copying else { return tooltip }
        let added = Self.dateFormatter.string(from: addedAt)
        guard let limit else { return tooltip + L("\n\(added) に置きました", "\nAdded \(added)") }
        let removal = Self.dateFormatter.string(from: addedAt.addingTimeInterval(limit))
        return tooltip + L("\n\(added) に置きました（\(removal) ごろ自動で削除されます）",
                           "\nAdded \(added) (it will be removed around \(removal))")
    }

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate("MMMdjmm")
        return f
    }()

    /// ツールチップ。場所と、外へドラッグしたらどうなるか
    var tooltip: String {
        if isGroup {
            let names = files.prefix(6).map(\.url.lastPathComponent).joined(separator: "\n")
            let more = files.count > 6 ? L("\nほか \(files.count - 6) 項目", "\nand \(files.count - 6) more") : ""
            let how = kind == .copy
                ? L("外へドラッグすると、複製がまとめて移動します。元のファイルはそのまま",
                    "Dragging it out moves all the shelf’s copies; the originals stay untouched.")
                : L("外へドラッグすると、まとめて元のファイルが移動します", "Dragging it out moves all the original files.")
            return "\(summary)\n\(names)\(more)\n\(how)"
        }
        let path = Self.tilde(url)
        switch (kind, status) {
        case (.memo, _):
            return L("メモ（クリックで編集。外へドラッグすると .txt を書き出し、メモはここに残ります）",
                     "Note (click to edit; dragging it out exports a .txt file and keeps the note on the shelf)")
        case (_, .copying):
            return L("コピーしています…", "Copying to the shelf…")
        case (.reference, .missing):
            return L("元のファイルが見つかりません（最後にあった場所：\(path)）", "Original file not found (last seen at \(path))")
        case (.reference, .trashed):
            return L("元のファイルはゴミ箱の中です", "The original is in the Trash")
        case (.reference, _):
            return L("参照：\(path)\n外へドラッグすると、元のファイルが移動します（⌥を押しながらなら、行き先に複製を置き、ここにも残します）",
                     "Reference: \(path)\nDragging it out moves the original (hold ⌥ to place a copy and keep it on the shelf).")
        case (.copy, .missing):
            return L("コピーが見つかりません", "The copy on the shelf is missing")
        case (.copy, _):
            if let link = ShelfLibrary.linkTarget(of: url) {
                return L("リンク：\(link.absoluteString)\nダブルクリックでブラウザで開きます。外へドラッグすると、このリンクのファイル（.webloc）が移動します",
                         "Link: \(link.absoluteString)\nDouble-click to open it in your browser. Dragging it out moves this link file (.webloc).")
            }
            let from = sourceURL.map { L("元：\(Self.tilde($0))", "from \(Self.tilde($0))") } ?? L("貼り付けやドロップで置いたもの", "pasted or dropped")
            return L("コピー（\(from)）\n外へドラッグすると、このコピーが移動します。元のファイルには触りません（⌥を押しながらなら、ここにも残します）",
                     "Copy on the shelf (\(from))\nDragging it out moves this copy; the original stays untouched (hold ⌥ to keep it on the shelf too).")
        }
    }

    private static func tilde(_ url: URL) -> String {
        (url.path as NSString).abbreviatingWithTildeInPath
    }

    /// 入っているフォルダの名前（Finder と同じ表示名。例: 書類、デスクトップ）
    private static func folderName(of url: URL) -> String {
        FileManager.default.displayName(atPath: url.deletingLastPathComponent().path)
    }
}
