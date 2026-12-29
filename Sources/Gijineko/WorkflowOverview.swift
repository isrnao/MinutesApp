import MinutesRuntime
import SwiftUI

/// 工程ごとの使用モデル（表示専用）。設定の「モデル」に、処理の順に並べる。
struct ModelListSection: View {
    let steps: [WorkflowStep]

    var body: some View {
        Section("使用するモデル") {
            ForEach(steps, id: \.stage) { step in
                LabeledContent(step.stage.title, value: step.model.name)
                    .help("\(step.model.variant)　\(step.model.publishedOn)公開")
            }
        }
    }
}

extension WorkflowStep.Stage {
    fileprivate var title: String {
        switch self {
        case .echo: "エコー除去"
        case .transcription: "文字起こし"
        case .separation: "話者の分離"
        case .voice: "声の照合"
        case .glossary: "用語の補正"
        case .minutes: "議事録の作成"
        }
    }
}
