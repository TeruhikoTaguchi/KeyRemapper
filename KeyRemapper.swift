import Cocoa
import Carbon

extension KeyRemapper {
    // 現在の入力ソースが日本語入力（IME）かどうかをチェック
    static func isJapaneseInputSourceActive() -> Bool {
        guard let inputSource = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() else {
            return false
        }
        
        // 入力ソースのIDを取得
        guard let inputSourceID = TISGetInputSourceProperty(inputSource, kTISPropertyInputSourceID) else {
            return false
        }
        
        let sourceID = Unmanaged<CFString>.fromOpaque(inputSourceID).takeUnretainedValue() as String
        
        // 日本語入力ソースのIDパターンをチェック
        // com.apple.inputmethod.Japanese, com.apple.inputmethod.Kotoeri など
        return sourceID.contains("Japanese") || 
               sourceID.contains("Kotoeri") ||
               sourceID.contains("japanese")
    }
    
    // 変換候補ウィンドウが表示されているかどうかをチェック
    static func isConversionCandidateWindowVisible() -> Bool {
        // アクセシビリティAPIを使って変換候補ウィンドウを検索
        // すべてのアプリケーションを取得
        let runningApps = NSWorkspace.shared.runningApplications
        
        // 日本語入力メソッドのプロセスを探す
        for app in runningApps {
            if let bundleIdentifier = app.bundleIdentifier,
               (bundleIdentifier.contains("Japanese") || 
                bundleIdentifier.contains("Kotoeri") ||
                bundleIdentifier.contains("japanese")) {
                // 日本語入力メソッドのウィンドウをチェック
                let pid = app.processIdentifier
                let appElement = AXUIElementCreateApplication(pid)
                
                var windows: CFTypeRef?
                if AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windows) == .success,
                   let windowsArray = windows as? [AXUIElement] {
                    for window in windowsArray {
                        // ウィンドウの子要素をチェックして、変換候補リストがあるか確認
                        var children: CFTypeRef?
                        if AXUIElementCopyAttributeValue(window, kAXChildrenAttribute as CFString, &children) == .success,
                           let childrenArray = children as? [AXUIElement] {
                            for child in childrenArray {
                                var role: CFTypeRef?
                                if AXUIElementCopyAttributeValue(child, kAXRoleAttribute as CFString, &role) == .success,
                                   let roleString = role as? String {
                                    // リストやテーブルがある場合は変換候補ウィンドウの可能性が高い
                                    if roleString == kAXListRole || roleString == kAXTableRole {
                                        return true
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        
        return false
    }
}

// 物理キーコード（JIS / US 配列で同じ位置のキー）
enum KeyCode {
    static let m: Int64 = 46
    static let returnKey: Int64 = 36
    static let semicolon: Int64 = 41   // JIS: ;   US: ;
    static let colon: Int64 = 39       // JIS: :   US: '
    static let atMark: Int64 = 33      // JIS: @   US: [
    static let slash: Int64 = 44       // JIS: /   US: /
    static let comma: Int64 = 43       // JIS: ,   US: ,
    static let left: CGKeyCode = 123
    static let right: CGKeyCode = 124
    static let down: CGKeyCode = 125
    static let up: CGKeyCode = 126
}

// HHKB の Fn レイヤーと同じ配置で、Ctrl+キー → Ctrl+矢印 に変換する
let arrowRemap: [Int64: CGKeyCode] = [
    KeyCode.semicolon: KeyCode.left,   // Ctrl+; → Ctrl+←
    KeyCode.colon: KeyCode.right,      // Ctrl+: → Ctrl+→
    KeyCode.atMark: KeyCode.up,        // Ctrl+@ → Ctrl+↑
    KeyCode.slash: KeyCode.down,       // Ctrl+/ → Ctrl+↓
]

enum RemapAction {
    case enter
    case arrow(CGKeyCode, shift: Bool)
    case jumpDisplay(forward: Bool)
}

// ===== カーソルジャンプの設定 =====
let accentColor = NSColor.systemOrange
let highlightSeconds = 1.1     // ハイライトを表示しておく時間
let borderWidth: CGFloat = 10  // 画面枠の太さ
let ringRadius: CGFloat = 50   // 中央リングの半径
let rippleCount = 3            // 広がる波の数
let rippleDuration = 0.9       // 波 1 つが広がりきるまでの時間
let rippleInterval = 0.18      // 波と波の間隔

// マウスカーソルを隣のディスプレイの中央へジャンプさせ、
// 移動先をハイライト（画面の枠＋広がる波紋＋番号ラベル）で表示する
@MainActor
final class CursorJumper {
    private var overlay: NSWindow?
    private var hideWork: DispatchWorkItem?

    /// forward: true で次のディスプレイ、false で前のディスプレイへ（端まで行ったら一周）
    func jump(forward: Bool) {
        let screens = orderedScreens()
        guard !screens.isEmpty else { return }
        let current = currentIndex(in: screens)
        let target = (current + (forward ? 1 : -1) + screens.count) % screens.count
        jump(to: screens[target], index: target, total: screens.count)
    }

    /// 左→右、X が同じなら上→下 の順に並べる
    private func orderedScreens() -> [NSScreen] {
        NSScreen.screens.sorted { a, b in
            if abs(a.frame.minX - b.frame.minX) > 1 { return a.frame.minX < b.frame.minX }
            return a.frame.maxY > b.frame.maxY
        }
    }

    private func currentIndex(in screens: [NSScreen]) -> Int {
        let p = NSEvent.mouseLocation
        if let i = screens.firstIndex(where: { NSMouseInRect(p, $0.frame, false) }) {
            return i
        }
        // 画面の端ぴったりにいる場合などは、中心が一番近い画面を採用
        func dist(_ s: NSScreen) -> CGFloat {
            hypot(s.frame.midX - p.x, s.frame.midY - p.y)
        }
        return screens.indices.min(by: { dist(screens[$0]) < dist(screens[$1]) }) ?? 0
    }

    private func jump(to screen: NSScreen, index: Int, total: Int) {
        guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            return
        }
        // CGDisplayBounds は左上原点のグローバル座標で、CGWarp と同じ座標系
        let bounds = CGDisplayBounds(CGDirectDisplayID(number.uint32Value))
        CGWarpMouseCursorPosition(CGPoint(x: bounds.midX, y: bounds.midY))
        // ワープ直後にカーソルが一瞬固まるのを防ぐ
        CGAssociateMouseAndMouseCursorPosition(1)

        showHighlight(on: screen, label: "\(index + 1) / \(total)")
    }

    // MARK: - ハイライト表示

    private func showHighlight(on screen: NSScreen, label: String) {
        hideWork?.cancel()
        overlay?.orderOut(nil)

        let window = NSWindow(contentRect: screen.frame,
                              styleMask: .borderless,
                              backing: .buffered,
                              defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.level = .screenSaver
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        window.isReleasedWhenClosed = false
        window.setFrame(screen.frame, display: false)

        let view = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
        view.wantsLayer = true
        window.contentView = view
        guard let root = view.layer else { return }
        let scale = screen.backingScaleFactor

        // 画面全体の枠
        let border = CALayer()
        border.frame = root.bounds
        border.borderColor = accentColor.cgColor
        border.borderWidth = borderWidth
        root.addSublayer(border)

        // 中央（＝カーソル位置）から外へ広がる波紋
        let center = CGPoint(x: root.bounds.midX, y: root.bounds.midY)
        func circle(_ radius: CGFloat) -> CGPath {
            CGPath(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius,
                                     width: radius * 2, height: radius * 2), transform: nil)
        }
        let maxRadius = min(root.bounds.width, root.bounds.height) / 2
        let now = CACurrentMediaTime()
        for i in 0..<rippleCount {
            let wave = CAShapeLayer()
            wave.frame = root.bounds
            wave.path = circle(maxRadius)
            wave.fillColor = nil
            wave.strokeColor = accentColor.cgColor
            wave.lineWidth = 2
            wave.opacity = 0   // アニメーション終了後は見えない状態にしておく
            wave.contentsScale = scale
            root.addSublayer(wave)

            let grow = CABasicAnimation(keyPath: "path")
            grow.fromValue = circle(ringRadius)
            grow.toValue = circle(maxRadius)
            let thin = CABasicAnimation(keyPath: "lineWidth")
            thin.fromValue = 10
            thin.toValue = 2
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0.9
            fade.toValue = 0

            let group = CAAnimationGroup()
            group.animations = [grow, thin, fade]
            group.duration = rippleDuration
            group.beginTime = now + Double(i) * rippleInterval
            group.timingFunction = CAMediaTimingFunction(name: .easeOut)
            wave.add(group, forKey: "ripple")
        }

        // 中央のリング（カーソル位置の目印として残す）
        let ring = CAShapeLayer()
        ring.bounds = CGRect(x: 0, y: 0, width: ringRadius * 2, height: ringRadius * 2)
        ring.position = CGPoint(x: root.bounds.midX, y: root.bounds.midY)
        ring.path = CGPath(ellipseIn: ring.bounds.insetBy(dx: 4, dy: 4), transform: nil)
        ring.fillColor = accentColor.withAlphaComponent(0.15).cgColor
        ring.strokeColor = accentColor.cgColor
        ring.lineWidth = 6
        ring.contentsScale = scale
        root.addSublayer(ring)

        // 番号ラベル（リングの下）
        let text = CATextLayer()
        text.string = label
        text.font = NSFont.boldSystemFont(ofSize: 28)
        text.fontSize = 28
        text.foregroundColor = NSColor.white.cgColor
        text.backgroundColor = accentColor.cgColor
        text.cornerRadius = 8
        text.alignmentMode = .center
        text.contentsScale = scale
        text.frame = CGRect(x: root.bounds.midX - 70,
                            y: root.bounds.midY - ringRadius - 60,
                            width: 140, height: 40)
        root.addSublayer(text)

        window.alphaValue = 1
        window.orderFrontRegardless()
        overlay = window

        let work = DispatchWorkItem { [weak self, weak window] in
            MainActor.assumeIsolated {
                guard let window = window else { return }
                NSAnimationContext.runAnimationGroup({ ctx in
                    ctx.duration = 0.4
                    window.animator().alphaValue = 0
                }, completionHandler: {
                    MainActor.assumeIsolated {
                        window.orderOut(nil)
                        if self?.overlay === window { self?.overlay = nil }
                    }
                })
            }
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + highlightSeconds, execute: work)
    }
}

class KeyRemapper {
    // イベントタップ（タイムアウトで無効化された際の再有効化に使用）
    nonisolated(unsafe) static var eventTap: CFMachPort?
    // keyDown 時に決めた変換を keyUp でも同じように適用するための記録（キー: 元のキーコード）
    nonisolated(unsafe) static var activeActions: [Int64: RemapAction] = [:]
    // カーソルジャンプ（イベントタップのコールバックはメインスレッドで呼ばれる）
    @MainActor static let cursorJumper = CursorJumper()

    func start() {
        // アクセシビリティ権限をチェック
        let trusted = AXIsProcessTrusted()
        if !trusted {
            print("⚠️  アクセシビリティ権限が必要です")
            print("システム設定 → プライバシーとセキュリティ → アクセシビリティ")
            print("このアプリケーションを許可してください")

            // 権限ダイアログを表示
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
            AXIsProcessTrustedWithOptions(options as CFDictionary)
            return
        }

        print("✅ キーリマッピングを開始します")
        print("  Ctrl+M → Enter（変換候補表示中は変換確定として通す）")
        print("  Ctrl+; → Ctrl+←   Ctrl+: → Ctrl+→")
        print("  Ctrl+@ → Ctrl+↑   Ctrl+/ → Ctrl+↓")
        print("  （Shift を併用すると Ctrl+Shift+矢印）")
        print("  Ctrl+, → カーソルを次のディスプレイへ（Shift 併用で前のディスプレイへ）")
        print("終了するには Ctrl+C を押してください\n")

        // イベントタップを作成
        let eventMask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue)

        guard let eventTap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: CGEventMask(eventMask),
            callback: { (proxy, type, event, refcon) -> Unmanaged<CGEvent>? in
                return KeyRemapper.handleEvent(proxy: proxy, type: type, event: event, refcon: refcon)
            },
            userInfo: nil
        ) else {
            print("❌ イベントタップの作成に失敗しました")
            return
        }

        KeyRemapper.eventTap = eventTap

        // イベントタップをランループに追加
        let runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, eventTap, 0)
        CFRunLoopAddSource(CFRunLoopGetCurrent(), runLoopSource, .commonModes)
        CGEvent.tapEnable(tap: eventTap, enable: true)

        // ハイライト表示にウィンドウを使うので NSApplication として実行する（Dock には出さない）
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.run()
    }

    // keyDown 時に、このキーをどう変換するか決める（nil = 変換しない）
    static func decideAction(keyCode: Int64, flags: CGEventFlags) -> RemapAction? {
        guard flags.contains(.maskControl) else { return nil }

        // Ctrl+M → Enter
        if keyCode == KeyCode.m {
            // 日本語IMEで変換候補ウィンドウが表示されている場合は、そのまま通す（変換確定に使用）
            if isJapaneseInputSourceActive() && isConversionCandidateWindowVisible() {
                return nil
            }
            return .enter
        }

        // Ctrl+; : @ / → Ctrl+矢印（Shift は引き継ぐ。Cmd / Option が併用されている場合は変換しない）
        if let arrow = arrowRemap[keyCode],
           flags.intersection([.maskCommand, .maskAlternate]).isEmpty {
            return .arrow(arrow, shift: flags.contains(.maskShift))
        }

        // Ctrl+, → 次のディスプレイへカーソルを移動（Shift 併用で前のディスプレイへ）
        if keyCode == KeyCode.comma,
           flags.intersection([.maskCommand, .maskAlternate]).isEmpty {
            return .jumpDisplay(forward: !flags.contains(.maskShift))
        }

        return nil
    }

    static func handleEvent(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent, refcon: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
        // 処理が遅いなどの理由でタップが無効化された場合は再度有効化する
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        guard type == .keyDown || type == .keyUp else {
            return Unmanaged.passUnretained(event)
        }

        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        let action: RemapAction?
        let isAutorepeat = type == .keyDown && event.getIntegerValueField(.keyboardEventAutorepeat) != 0

        if type == .keyDown {
            if isAutorepeat, let existing = activeActions[keyCode] {
                // キーリピート中は最初の判定を引き継ぐ
                action = existing
            } else {
                action = decideAction(keyCode: keyCode, flags: event.flags)
                activeActions[keyCode] = action
            }
        } else {
            // keyUp は keyDown 時の判定に従う（Ctrl を先に離しても対応が崩れないように）
            action = activeActions.removeValue(forKey: keyCode)
        }

        switch action {
        case nil:
            // その他のイベントはそのまま通す
            return Unmanaged.passUnretained(event)

        case .enter:
            // キーコードを Enter に書き換え、Control フラグを外す
            event.setIntegerValueField(.keyboardEventKeycode, value: KeyCode.returnKey)
            event.flags.remove(.maskControl)
            return Unmanaged.passUnretained(event)

        case .arrow(let arrowKey, let shift):
            // Mission Control のショートカットとして認識されるよう、HID レベルに Ctrl+矢印 を投入し直す。
            // 実際の矢印キーと同じく Fn / テンキーのフラグも付ける。
            let source = CGEventSource(stateID: .hidSystemState)
            if let newEvent = CGEvent(keyboardEventSource: source, virtualKey: arrowKey, keyDown: type == .keyDown) {
                var newFlags: CGEventFlags = [.maskControl, .maskSecondaryFn, .maskNumericPad]
                if shift {
                    newFlags.insert(.maskShift)
                }
                newEvent.flags = newFlags
                newEvent.post(tap: .cghidEventTap)
            }
            // 元のキー（; : @ /）は捨てる
            return nil

        case .jumpDisplay(let forward):
            // 押した瞬間に 1 回だけ移動する（キーリピートと keyUp では何もしない）
            if type == .keyDown && !isAutorepeat {
                MainActor.assumeIsolated {
                    cursorJumper.jump(forward: forward)
                }
            }
            // 元のキー（,）は捨てる
            return nil
        }
    }

    func stop() {
        if let eventTap = KeyRemapper.eventTap {
            CGEvent.tapEnable(tap: eventTap, enable: false)
            CFMachPortInvalidate(eventTap)
        }
    }
}

// メイン処理
print("=================================")
print("  Ctrl キーリマッピングツール")
print("=================================\n")

let remapper = KeyRemapper()

// シグナルハンドラを設定（Ctrl+Cで終了）
signal(SIGINT) { signal in
    print("\n\n終了します...")
    exit(0)
}

remapper.start()
