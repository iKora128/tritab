import AppKit
import QuickLookUI
import Sparkle
import TriTabCore

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let settings = Settings.shared
    private let touch = MultitouchManager.shared
    private let input = InputTap.shared
    private let shelf = ShelfController.shared
    /// TRITAB_DRY_RUN=1 なら、検出だけしてキーは送らない（動作確認用）
    private let dryRun = ProcessInfo.processInfo.environment["TRITAB_DRY_RUN"] != nil
    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private var tapRetryTimer: Timer?
    /// App Nap を止めておく（しばらく操作がないと処理が後回しにされ、最初のスワイプだけ遅れるため）
    private var activity: NSObjectProtocol?
    private var appliedConfig: GestureEngine.Config?
    private var appliedFingers: Int?
    private var shelfEnabled = false
    /// 自動アップデート（Sparkle）。更新情報の場所と公開鍵は Info.plist の SUFeedURL / SUPublicEDKey
    private var updater: SPUStandardUpdaterController!
    /// 見つかったけれど、まだ見てもらっていない新しい版。メニューの先頭で控えめに知らせる
    private var pendingUpdate: String?
    /// 自動でダウンロードした更新を、使っていない隙に入れる
    private let quietInstaller = QuietUpdateInstaller()

    func applicationDidFinishLaunching(_ notification: Notification) {
        let wasOnboarded = settings.didOnboard
        Migration.runIfNeeded()
        updater = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: self, userDriverDelegate: self)
        quietInstaller.isBusy = { [weak self] in self?.isBusyForUpdate ?? true }
        // .app として起動したときだけ動かす（swift run などで直接起動すると Info.plist の設定がないため）
        if Bundle.main.bundleURL.pathExtension == "app" { updater.startUpdater() }
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
            reason: "トラックパッドのジェスチャーにすぐ反応するため")
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            button.image = MenuBarIcon.make()
        }
        menu.delegate = self
        statusItem.menu = menu
        updateIcon()

        touch.onGesture = { [weak self] event in self?.handle(event) }
        touch.log("起動: アクセシビリティ許可=\(KeySender.isTrusted) bundle=\(Bundle.main.bundleIdentifier ?? "-") dryRun=\(dryRun) "
                  + "言語=\(Lang.isJapanese ? "ja" : "en") バンドルの言語=\(Bundle.main.preferredLocalizations)")
        if !touch.start() {
            showAlert(title: L("トラックパッドを読み取れませんでした", "Couldn’t Read the Trackpad"),
                      message: L("MultitouchSupport.framework を読み込めませんでした。macOS のバージョンを確認してください。",
                                 "MultitouchSupport.framework couldn’t be loaded. Please check your macOS version."))
        }

        input.decideClick = { [weak self] in self?.decideClick() ?? .passThrough }
        input.shouldSuppressScroll = { [weak self] in self?.touch.shouldSuppressScroll ?? false }
        input.onKeyDown = { [weak self] event in self?.shelf.handleKeyDown(event) ?? false }
        shelf.onDropModeChange = { [weak self] mode in self?.settings.shelfDropMode = mode } // トレイのスイッチ → 設定
        startInputTap()

        applySettings()
        NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil,
                                               queue: .main) { [weak self] _ in self?.applySettings() }
        // 設定画面から「トレイのアニメーションを試す」
        DistributedNotificationCenter.default().addObserver(forName: ShelfPreview.name, object: nil,
                                                            queue: .main) { [weak self] note in
            let style = (note.userInfo?["style"] as? String).flatMap(ShelfAnimationStyle.init(rawValue:))
            self?.shelf.preview(style)
        }
        if ProcessInfo.processInfo.environment["TRITAB_DEBUG"] != nil {
            // 動作確認用（記録モードのときだけ）: トレイにファイルを入れる / 開く / Quick Look / 閉じる
            DistributedNotificationCenter.default().addObserver(forName: Notification.Name("io.github.ikora128.TriTab.debugShelf"),
                                                                object: nil, queue: .main) { [weak self] note in
                guard let self, let cmd = note.userInfo?["cmd"] as? String else { return }
                switch cmd {
                case "add": // mode: "copy" ならコピー、それ以外は参照
                    let mode: ShelfDropMode = (note.userInfo?["mode"] as? String) == "copy" ? .copy : .reference
                    self.shelf.add((note.userInfo?["paths"] as? [String] ?? []).map(URL.init(fileURLWithPath:)), as: mode)
                case "open": self.shelf.show(.open)
                case "large": self.shelf.show(.large)
                case "close": self.shelf.show(self.shelf.items.isEmpty ? .hidden : .collapsed)
                case "quicklook": self.shelf.showQuickLook()
                case "qlclose": QLPreviewPanel.shared()?.orderOut(nil)
                case "clear": self.shelf.removeAll()
                case "selectall": self.shelf.selectAll()
                case "airdrop": self.shelf.airDropSelectionOrAll() // 上の帯の AirDrop のボタンと同じ
                default: break
                }
            }
        }
        // 設定画面（別プロセス）で変更されたら読み直す
        DistributedNotificationCenter.default().addObserver(forName: SettingsProcess.changedNotification, object: nil,
                                                            queue: .main) { [weak self] _ in
            UserDefaults.standard.synchronize()
            self?.applySettings()
        }

        if !settings.didOnboard {
            settings.didOnboard = true
            SettingsProcess.open(.onboarding)
        } else if !KeySender.isTrusted {
            // 更新で許可が外れた場合などに、もう一度許可を求める
            KeySender.requestTrust()
        }
        announceUpdateIfNeeded(wasOnboarded: wasOnboarded)
    }

    func applicationWillTerminate(_ notification: Notification) {
        // 持ち出してトレイから消えたコピーとメモのうち、ゴミ箱へ移すのを待っているものを、いま移す
        shelf.discardPendingNow()
    }

    /// 更新して起動し直したときに、新しい版になったことを短く知らせる
    private func announceUpdateIfNeeded(wasOnboarded: Bool) {
        let current = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        let last = UserDefaults.standard.string(forKey: "lastLaunchedVersion")
        guard current != last else { return }
        UserDefaults.standard.set(current, forKey: "lastLaunchedVersion")
        // 前の版を覚えていない（0.1.0 から上げた）ときは、案内を済ませていた人を「更新した人」とみなす
        guard last != nil || wasOnboarded else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            HUD.shared.show(L("TriTab \(current) に更新しました", "Updated to TriTab \(current)"))
        }
    }

    /// いま再起動すると困る状態か（自動アップデートを入れるのを待つ）
    private var isBusyForUpdate: Bool {
        let me = ProcessInfo.processInfo.processIdentifier
        let screenOpen = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
            .contains { $0.processIdentifier != me } // 設定画面・はじめての案内（別プロセス）
        // トレイの中身は保存してあり、起動し直しても戻る。開いて操作している最中だけ待つ
        let shelfInUse = shelf.draggingOut || [.peek, .open, .large].contains(shelf.state)
        return touch.currentFingerCount > 0       // トラックパッドに指が触れている
            || shelfInUse
            || MemoEditor.shared.isOpen           // メモを編集している
            || screenOpen
    }

    /// イベントタップはアクセシビリティ許可がないと作れない。許可されるまで数秒おきに試す
    private func startInputTap() {
        if input.start() {
            tapRetryTimer?.invalidate()
            tapRetryTimer = nil
            touch.log("イベントタップ開始")
            return
        }
        guard tapRetryTimer == nil else { return }
        tapRetryTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            self?.startInputTap()
        }
    }

    // MARK: - ジェスチャー → 動作

    private var n: Int { settings.fingers }

    private func handle(_ event: GestureEvent) {
        guard settings.enabled else { return }
        // ドラッグ中は、隣のデスクトップへの移動だけを受け付ける（タブは操作しない）
        if input.isDragging {
            if let toRight = dragSpaceDirection(event) {
                moveSpace(toRight: toRight)
            } else {
                touch.log("ドラッグ中なので \(event) は何もしない")
            }
            return
        }
        // はじめての案内の「試してみよう」に知らせる
        GestureBroadcast.post(event)
        // 5本指の上スワイプでのスリープはキーを送らないので、TriTab の画面（設定・案内）が前面でも動かす。
        // 設定でオンにしたあと、画面を閉じずにそのまま試せるように
        if case .swipe(.up, 5) = event, settings.fiveFingerSwipeUp != .off {
            touch.log("ジェスチャー \(event) frontmost=\(frontmostBundleID ?? "nil") → スリープ（\(settings.fiveFingerSwipeUp.rawValue)）")
            goToSleep(settings.fiveFingerSwipeUp)
            return
        }
        // TriTab 自身の画面（設定・案内）が前面のときは、ほかのジェスチャーは何もしない（⌘W で閉じてしまわないように）
        if frontmostBundleID == Bundle.main.bundleIdentifier { return }
        touch.log("ジェスチャー \(event) frontmost=\(frontmostBundleID ?? "nil")")
        switch event {
        case let .swipe(direction, fingers) where fingers == n:
            perform(settings.mapping.action(for: direction))
        case .tap(let fingers) where fingers == n && settings.tapNewTab:
            perform(.newTab)
        case .tap(let fingers) where fingers == n + 1 && settings.imeTap:
            IMESwitcher.toggle()
            feedback(IMESwitcher.currentIsASCII ? L("あ  かな", "あ  Kana") : L("A  英数", "A  Eisu"))
        case .pinchIn(3) where settings.pinchReload:
            perform(.reload)
        default:
            break
        }
    }

    /// ドラッグ中の N 本指の左右スワイプなら、移る向き（true: 右のデスクトップ）。
    /// クリックを押さえている指は数えない（holdSwipe）。その指が数に入らなかったとき（ドラッグロックなど）は swipe で来る
    private func dragSpaceDirection(_ event: GestureEvent) -> Bool? {
        guard settings.dragSpaces else { return nil }
        let direction: SwipeDirection
        switch event {
        case let .holdSwipe(d, fingers) where fingers == n: direction = d
        case let .swipe(d, fingers) where fingers == n: direction = d
        default: return nil
        }
        // 3本指のドラッグでは、ドラッグしている指そのものが動くので、3本指のスワイプと見分けられない
        if n == 3 && SystemGestureChecker.threeFingerDragEnabled { return nil }
        switch direction {
        case .left: return true // 指を左へ払うと右のデスクトップへ（macOS のスワイプと同じ向き）
        case .right: return false
        case .up, .down: return nil
        }
    }

    /// 隣のデスクトップへ移る（つかんでいるウィンドウやファイルも一緒に）
    private func moveSpace(toRight: Bool) {
        let text = toRight ? L("右のデスクトップへ  ›", "Desktop on the Right  ›") : L("‹  左のデスクトップへ", "‹  Desktop on the Left")
        guard KeySender.isTrusted else {
            hud(L("アクセシビリティを許可してください", "Please allow Accessibility access"))
            return
        }
        guard let combo = SpaceSwitcher.shortcut(toRight: toRight) else {
            touch.log("Mission Control のショートカット（\(toRight ? "右" : "左")の操作スペースに移動）がオフのため移れません")
            hud(L("Mission Control のショートカットがオフです", "The Mission Control shortcut is off"))
            return
        }
        if dryRun {
            touch.log("dry-run: \(toRight ? "右" : "左")のデスクトップへ移るはず")
            hud(L("検出: \(text)", "Detected: \(text)"))
            return
        }
        KeySender.send(combo)
        touch.log("\(toRight ? "右" : "左")のデスクトップへ移動 (keyCode=\(combo.keyCode))")
        feedback(text)
    }

    /// 押し込みクリックの瞬間に呼ばれる（イベントタップ経由）
    private func decideClick() -> InputTap.ClickDecision {
        let fingers = touch.intentionalClickFingers
        touch.noteClick()
        guard settings.enabled, !dryRun else { return .passThrough }
        if fingers == n, settings.clickCmd {
            return .addCommand
        }
        if fingers == n + 1, settings.clickReopen {
            return .replace { [weak self] in self?.perform(.reopenTab) }
        }
        return .passThrough
    }

    private var frontmostBundleID: String? { NSWorkspace.shared.frontmostApplication?.bundleIdentifier }

    private func perform(_ action: TabAction) {
        guard action != .none else { return }
        let bundleID = frontmostBundleID
        if bundleID == Bundle.main.bundleIdentifier { return } // 自分の画面では何もしない
        let profile = AppProfiles.profile(for: bundleID) ?? (settings.allApps ? AppProfile.generic : nil)
        guard let profile, let combo = profile.combo(for: action) else {
            touch.log("\(bundleID ?? "?") では \(action.rawValue) を送りません")
            hud(L("このアプリでは無効", "Disabled in this app"))
            return
        }
        guard KeySender.isTrusted else {
            touch.log("アクセシビリティ未許可のため送信できません")
            hud(L("アクセシビリティを許可してください", "Please allow Accessibility access"))
            return
        }
        if dryRun {
            touch.log("dry-run: \(action.rawValue) を送るはず")
            hud(L("検出: \(action.hudText)", "Detected: \(action.hudText)"))
            return
        }
        KeySender.send(combo)
        touch.log("\(bundleID ?? "?") に \(action.rawValue) を送信 (keyCode=\(combo.keyCode))")
        feedback(action.hudText)
    }

    /// 振動 + 画面表示
    private func feedback(_ text: String) {
        if settings.haptic {
            // 発火した瞬間に「コッ」と返す。どこで決まったかが指でわかる
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        }
        hud(text)
    }

    private func hud(_ text: String) {
        if settings.showHUD { HUD.shared.show(text) }
    }

    /// 5本指の上スワイプ: ディスプレイだけ、または Mac をスリープさせる（Apple メニューの「スリープ」と同じ）
    private func goToSleep(_ target: FiveFingerSwipeUp) {
        guard target != .off else { return }
        guard !dryRun else {
            hud(target == .mac ? L("検出: Mac をスリープ", "Detected: Sleep Mac") : L("検出: ディスプレイをスリープ", "Detected: Sleep Display"))
            return
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        p.arguments = [target == .mac ? "sleepnow" : "displaysleepnow"]
        try? p.run()
    }

    // MARK: - メニュー

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        if let pendingUpdate {
            menu.addItem(item(L("TriTab \(pendingUpdate) にアップデート…", "Update to TriTab \(pendingUpdate)…")) { [unowned self] in
                checkForUpdates()
            })
            menu.addItem(.separator())
        }

        menu.addItem(item(L("TriTab を有効にする", "Enable TriTab"), checked: settings.enabled) { [unowned self] in
            settings.enabled.toggle()
        })

        // 警告（あるときだけ）
        var warnings: [NSMenuItem] = []
        if !KeySender.isTrusted {
            warnings.append(item(L("⚠︎ アクセシビリティの許可が必要です…", "⚠︎ Accessibility Access Required…")) {
                KeySender.requestTrust()
            })
        }
        let conflicts = SystemGestureChecker.conflicts(fingers: settings.fingers)
        if !conflicts.isEmpty {
            warnings.append(item(L("⚠︎ macOS のジェスチャーと競合しています（\(conflicts.count)件）…",
                                   "⚠︎ Conflicts with macOS Gestures (\(conflicts.count))…")) { [unowned self] in
                showConflicts(conflicts)
            })
        }
        if settings.dragSpaces && !SpaceSwitcher.isAvailable {
            warnings.append(item(L("⚠︎ 「左／右の操作スペースに移動」のショートカットがオフです…",
                                   "⚠︎ “Move left/right a space” shortcuts are off…")) {
                SpaceSwitcher.openShortcutSettings()
            })
        }
        if !NSRunningApplication.runningApplications(withBundleIdentifier: "com.hegenberg.BetterTouchTool").isEmpty {
            warnings.append(disabled(L("⚠︎ BetterTouchTool が起動中です（同じジェスチャーが二重に動く可能性）",
                                       "⚠︎ BetterTouchTool is running (gestures may fire twice)")))
        }
        if touch.isLoaded && touch.deviceCount == 0 {
            warnings.append(disabled(L("⚠︎ トラックパッドが見つかりません", "⚠︎ No Trackpad Found")))
        }
        if !warnings.isEmpty {
            menu.addItem(.separator())
            warnings.forEach(menu.addItem)
        }

        menu.addItem(.separator())
        let prefs = item(L("設定…", "Settings…")) { SettingsProcess.open(.settings) }
        prefs.keyEquivalent = ","
        menu.addItem(prefs)
        menu.addItem(item(L("アップデートを確認…", "Check for Updates…")) { [unowned self] in checkForUpdates() })
        menu.addItem(.separator())
        menu.addItem(item(L("TriTab を終了", "Quit TriTab")) { NSApp.terminate(nil) })
    }

    /// 更新を確認する。新しい版がすでに見つかっていれば、その画面を前に出す
    private func checkForUpdates() {
        NSApp.activate(ignoringOtherApps: true)
        updater.checkForUpdates(nil)
    }

    /// 設定（UserDefaults）を各機能に反映する。設定画面・メニューのどちらから変えても、ここを通る
    private func applySettings() {
        updateIcon()
        updateScrollSuppression()
        let config = settings.engineConfig
        if config != appliedConfig {
            appliedConfig = config
            touch.update(config: config)
        }
        input.imeCommandEnabled = settings.imeCommandActive
        shelf.style = settings.shelfAnimation
        shelf.dropMode = settings.shelfDropMode
        shelf.afterDragOut = settings.shelfAfterDragOut
        shelf.autoRemoveAfter = settings.shelfAutoRemoveAfter // トレイを有効にする前に（起動して読み込んだときに削除できるように）
        if settings.shelf != shelfEnabled {
            shelfEnabled = settings.shelf
            shelf.setEnabled(shelfEnabled)
        }
        if settings.fingers != appliedFingers {
            let first = appliedFingers == nil
            appliedFingers = settings.fingers
            // 指の本数を変えたら、その本数で macOS と競合していないか確認する
            if !first {
                let conflicts = SystemGestureChecker.conflicts(fingers: settings.fingers)
                if !conflicts.isEmpty { DispatchQueue.main.async { self.showConflicts(conflicts) } }
            }
        }
    }

    /// N 本以上の指が触れている間はスクロールを止める（TriTab が無効なら止めない）
    private func updateScrollSuppression() {
        touch.scrollSuppressFingers = settings.enabled ? settings.fingers : 0
    }

    private func setFingers(_ count: Int) {
        settings.fingers = count // applySettings が競合を確認する
    }

    private func updateIcon() {
        statusItem.button?.appearsDisabled = !settings.enabled
    }

    // MARK: - ダイアログ

    private func showConflicts(_ conflicts: [GestureConflict]) {
        let n = settings.fingers
        let lines = conflicts.map { L("・\($0.title)\n　→ \($0.fix)", "• \($0.title)\n   → \($0.fix)") }.joined(separator: "\n\n")
        let alert = NSAlert()
        alert.messageText = L("macOS の\(n)本指ジェスチャーと競合しています", "Conflicts with macOS \(n)-Finger Gestures")
        alert.informativeText = L("""
        macOS 側のジェスチャーも同時に動いてしまうため、次の設定を変更してください。

        \(lines)

        場所：システム設定 › トラックパッド › その他のジェスチャ
        """, """
        The macOS gestures would fire at the same time as TriTab’s, so please change these settings:

        \(lines)

        Location: System Settings › Trackpad › More Gestures
        """)
        alert.addButton(withTitle: L("トラックパッド設定を開く", "Open Trackpad Settings"))
        let suggestsFour = settings.fingers == 3 && conflicts.contains { $0.suggestsFourFingerMode }
        if suggestsFour { alert.addButton(withTitle: L("4本指モードにする", "Use 4-Finger Mode")) }
        alert.addButton(withTitle: L("あとで", "Later"))

        NSApp.activate(ignoringOtherApps: true)
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            SystemGestureChecker.openTrackpadSettings()
        case .alertSecondButtonReturn where suggestsFour:
            setFingers(4)
        default:
            break
        }
    }

    private func showAlert(title: String, message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    // MARK: - メニュー項目ヘルパー

    private func item(_ title: String, checked: Bool = false, action: @escaping () -> Void) -> NSMenuItem {
        let i = ClosureMenuItem(title: title, handler: action)
        i.state = checked ? .on : .off
        return i
    }

    private func disabled(_ title: String) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        i.isEnabled = false
        return i
    }

    private func submenu(_ title: String, _ items: [NSMenuItem]) -> NSMenuItem {
        let parent = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let sub = NSMenu()
        sub.autoenablesItems = false
        items.forEach(sub.addItem)
        parent.submenu = sub
        return parent
    }
}

private extension Settings {
    /// ⌘ 英かなは、TriTab 全体が有効なときだけ動かす
    var imeCommandActive: Bool { enabled && imeCmd }
}

// MARK: - 自動アップデートの知らせ方
//
// TriTab はメニューバーに常駐していて前面に出ないので、定期確認で新しい版が見つかっても、
// いきなり更新の画面を前に出さない。起動直後など「いま見せてよい」ときだけ Sparkle に画面を出してもらい、
// それ以外はメニューの先頭に「TriTab x.y.z にアップデート…」を出して、押されたら画面を出す。
// https://sparkle-project.org/documentation/gentle-reminders
extension AppDelegate: SPUStandardUserDriverDelegate {
    var supportsGentleScheduledUpdateReminders: Bool { true }

    func standardUserDriverShouldHandleShowingScheduledUpdate(_ update: SUAppcastItem,
                                                              andInImmediateFocus immediateFocus: Bool) -> Bool {
        immediateFocus
    }

    func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem,
                                                   state: SPUUserUpdateState) {
        if !handleShowingUpdate { pendingUpdate = update.displayVersionString }
    }

    func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) {
        pendingUpdate = nil
    }

    func standardUserDriverWillFinishUpdateSession() {
        pendingUpdate = nil
    }
}

// 「自動でダウンロードしてインストール」がオンの人の更新は、終了を待たずに、使っていない隙に入れる。
// YES を返すと Sparkle は入れどきをこちらに任せる（その前に終了されたら、Sparkle が終了時に入れる）
extension AppDelegate: SPUUpdaterDelegate {
    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
                 immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
        touch.log("更新 \(item.displayVersionString) をダウンロード済み。使っていない隙に入れる")
        quietInstaller.schedule(immediateInstallHandler)
        return true
    }
}

/// クロージャで動くメニュー項目
final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
    }

    required init(coder: NSCoder) { fatalError() }

    @objc private func run() { handler() }
}
