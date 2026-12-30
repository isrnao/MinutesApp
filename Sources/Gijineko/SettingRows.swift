import AppKit
import SwiftUI

/// 押すと別の画面が開く行。ボタンを置かず、行全体を押せるようにする。
/// キーボードでは Tab で移り、Return かスペースで開く。
struct NavigationRow: View {
    let title: String
    var value: String?
    var needsAttention = false
    let action: () -> Void

    init(_ title: String, value: String? = nil, needsAttention: Bool = false, action: @escaping () -> Void) {
        self.title = title
        self.value = value
        self.needsAttention = needsAttention
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Text(title)
                Spacer(minLength: 12)
                if needsAttention {
                    AttentionValue(value ?? "")
                } else if let value {
                    Text(value).foregroundStyle(.secondary)
                }
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            // フォームの行の余白まで押せるようにする。
            .contentShape(Rectangle().inset(by: -8))
        }
        .buttonStyle(.plain)
        .focusable()
        .onKeyPress(keys: [.return, .space]) { _ in
            action()
            return .handled
        }
    }
}

/// 対応が必要な値。正常なときは印を付けない。色だけに頼らず、形も変える。
struct AttentionValue: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityLabel("要対応")
            Text(text).foregroundStyle(.primary)
        }
        // 短い値なので省略させない。
        .fixedSize()
        .accessibilityElement(children: .combine)
    }
}

/// 注意の行。長い日本語も省略せずに折り返す。
struct SettingNote: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// すぐに直せる問題の行。
struct SettingProblem: View {
    let text: String
    let button: String?
    let action: () -> Void

    /// アプリの外で直す問題には、その場所を開くボタンを付ける。
    init(_ text: String, button: String? = nil, action: @escaping () -> Void = {}) {
        self.text = text
        self.button = button
        self.action = action
    }

    var body: some View {
        HStack(spacing: 12) {
            Label {
                Text(text)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            if let button { Button(button, action: action).fixedSize() }
        }
    }
}

/// 開いた直後に、先頭の行へ選択の枠を付けない。Tab を押せば先頭の行から選べる。
struct NoInitialFocus: NSViewRepresentable {
    final class Probe: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            // ウインドウが最初の選択を決めた後に外す。一度きりで、待つ間に閉じても困らない。
            Task { window.makeFirstResponder(nil) }
        }
    }

    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) {}
}
