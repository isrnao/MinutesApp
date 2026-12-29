import MinutesRuntime
import SwiftUI

/// 工程ごとの使用モデルの一覧（表示専用）。設定の「モデル」から開く。
struct WorkflowSheet: View {
    let steps: [WorkflowStep]
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("処理の流れとモデル").font(.title2.bold())
                Text("各モデルの公開日を表示しています。検証の結果は設定の「モデル」で確認できます。")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 10) {
                ForEach(Array(steps.enumerated()), id: \.element.stage) { index, step in
                    let info = step.stage.presentation
                    GridRow {
                        Text(String(format: "%02d", index + 1))
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.secondary)
                        Image(systemName: info.symbol)
                            .foregroundStyle(Color.accentColor)
                            .gridColumnAlignment(.center)
                            .accessibilityHidden(true)
                        Text(info.title).fontWeight(.medium)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text(step.model.name)
                                Text(step.model.variant).font(.caption).foregroundStyle(.secondary)
                            }
                            Text(info.detail).font(.caption).foregroundStyle(.secondary)
                        }
                        Text("\(step.model.publishedOn) 公開")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .gridColumnAlignment(.trailing)
                            .fixedSize()
                    }
                    .accessibilityElement(children: .combine)
                    if index + 1 < steps.count { Divider().gridCellUnsizedAxes(.horizontal) }
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.background, in: RoundedRectangle(cornerRadius: 10))
            HStack {
                Spacer()
                Button("閉じる") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 562)
    }
}

extension WorkflowStep.Stage {
    fileprivate var presentation: (title: String, symbol: String, detail: String) {
        switch self {
        case .echo: ("エコー除去", "speaker.wave.2", "相手の声がマイクに入ったときのみ")
        case .transcription: ("文字起こし", "waveform", "日本語・逐語")
        case .separation: ("話者分離", "person.2", "発言を話者ごとに分ける")
        case .voice: ("声の照合", "person.crop.circle", "登録した声と照合する")
        case .glossary: ("用語補正", "book", "候補があるときのみ、議事録生成と同じモデルで判定")
        case .minutes: ("議事録生成", "doc.text", "テンプレートに沿って議事録を作成")
        }
    }
}
