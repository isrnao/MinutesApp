/// しきい値と秒数。計測して決めた値を、根拠と一緒にここに集める。
/// 変えるときは、計測した結果を根拠として示す。
///
/// 音声の上の時刻（行・話者の区間）は秒の `Double` で扱う。モデルの出力が秒の `Double` で、
/// 計測したときと同じ計算（境目での大小の比べ方）を保つため。待ち時間と時計には `Duration` を使う。
package enum Tuning {
    /// 30秒の音声と初回の Metal 準備を含めても応答がない場合は停止する。
    package static let haasRequestTimeout: Duration = .seconds(180)
    /// エコー除去のスレッド数。自動（4）より、相手側の認識と重ねた解析が4.6〜7.1%短く、CPU 時間が25〜28%少ない。
    /// 波形は同じ。M1 Pro（8コア）で測った値。
    package static let echoThreads = 3
    /// エコー除去に先に聞かせる、相手の声の長さ（秒）。聞かせないと、始まりの数秒に相手の声が残り、自分が先に話す会議では
    /// 最後まで効かないことがあった。5 秒では後の方に残る所が増え、15・20 秒では遅れのずれ（1 秒に約 1 ms）で始まりに残った。
    package static let echoWarmUpSeconds = 10.0
    /// 先に聞かせた後に挟む無音のフレーム数（1 フレーム 16ms なので約 0.5 秒）。除去が覚えている過去の音は 256ms。
    package static let echoWarmUpFlushHops = 32
    /// Haas 1.5 の逐語認識で比較した区間上限。
    package static let asrPauseLimit = 30
    /// 用語集のヒントの強さ（Haas の `keywords_alpha`）。省いたときの上流の値は 20 語まで 2 で、語が増えると下がる。
    /// 60・100 語では、2 のほうが正しく直る所が 1 つ多く、余計な語はどちらも 0。3 では、音の近い一般の
    /// 言い回しが用語に変わり、余計な語が 8 か所に出た（架空会議 7 本と短文 84 本、speech.cpp 0.20.1）。
    package static let transcriptionHintStrength = 2.0
    /// ヒントに渡す語の数の上限。上と同じ音声で、100 語まで余計な語が出ないことを確かめた。
    package static let transcriptionHintLimit = 100

    // MARK: 会議の検知

    /// 会議を見張る間隔。
    package static let meetingPollInterval: Duration = .seconds(3)
    /// 会議の手がかりが消えてから、終わりと決めるまでの間隔。1 回の読み取りは約 9 ミリ秒（2026-12-17）。
    package static let meetingEndPollInterval: Duration = .seconds(1)
    /// 会議の手がかりがこれだけ見えなければ、終わりとみなす。
    package static let meetingEndGrace: Duration = .seconds(15)
    /// 会議アプリの音の入力と出力が両方止まっているときの、同じ待ち時間。15 秒だけのときは、相手の音が途切れてから
    /// 止まるまで 18〜20.5 秒かかった（実際の録音 3 件）。5 秒は仮の値で、一時的な途切れの長さはまだ測っていない。
    /// ログの `meeting_signal_returned` の秒数がこれに近ければ延ばす。
    package static let meetingEndQuietGrace: Duration = .seconds(5)
    /// マイクだけが止まり、相手の音が続いているときの待ち時間。ミュートでマイクを放すアプリで、聞いているだけの間に
    /// 録音が切れるのを防ぐ。短いと会議の続きを失い、長いと会議のあとの音まで録る。5 分は仮の値（2026-12-28）。
    package static let meetingMutedGrace: Duration = .seconds(300)
    /// 自動で始めた録音を、通知から取り消して破棄できる時間。過ぎてから押されたら、録音を失わないよう、止めて残す。
    package static let recordingDeclineWindow: Duration = .seconds(60)
    /// 録音を始めてからこれだけ相手の音が無ければ、許可の確認を促す。拒否されていると、失敗せずに無音が届くことがある。
    package static let meetingAudioCheckDelay: Duration = .seconds(60)

    /// 録音中のスリープを無音で埋める長さの上限（秒）。これを超えるスリープは、2 本の音から同じ長さだけ省く。
    /// 短いスリープは発言の時刻を実際の時刻に合わせて残し、ふたを閉じたまま一晩たっても録音を膨らませない。
    package static let longestFilledSleep = 600.0
    /// マイクの音がこれだけ届かなければ、止まったとみなして作り直す。ふだんは約 0.1 秒ごとに届く。
    /// Bluetooth のマイクは、つながってから音が届くまでに 1〜2 秒かかることがあるので、それより長くする。
    package static let microphoneArrivalLimit: Duration = .seconds(5)
    /// マイクの音がこれだけ届かなければ、録音中に知らせる。1 回目の作り直し（5 秒）で戻らず、次の作り直しをする時刻（5＋10 秒）。
    package static let microphoneLostAfter: Duration = .seconds(15)
    /// マイクの準備と片付けを待つ上限（秒）。macOS の中で止まって戻らないことがあり、待ち続けると録音の開始も停止もできなくなる。
    /// 準備は、過ぎても続けて、開けしだい録音に加える。
    package static let microphoneSetupLimit = 5.0
    /// 3 チャンネル以上で届くマイクの音を上げる倍率（20 倍、26 dB）。内蔵マイクの生の音は、ふつうより 26〜53 dB 小さいと
    /// 報告されている。小さくなり方がいちばん軽いときに割れない値にした。残りの差の 27 dB は文字起こしに響かない
    /// （架空の会議 2 本のマイクだけを下げた誤り率: そのまま 4.6・3.8%、30 dB 下げて 5.1・3.9%、50 dB 下げて 8.1・9.5%）。
    package static let multiChannelMicBoost: Float = 20
    /// 録音中に空き容量がこれを下回ったら知らせる。2 本の録音と仕上げのミックスで 1 時間に約 350 MB 使うので、約 3 時間分。
    package static let recordingFreeSpace: Int64 = 1_000_000_000
    /// 空き容量を見る間隔。1 分で増える録音は約 4 MB。
    package static let freeSpaceCheckInterval: Duration = .seconds(60)
    /// 相手側の音の周波数が変わったとみなさない差の割合。実機の揺れは 0.002% 以下で、よくある周波数どうしは 8% 以上離れている。
    package static let tapRateTolerance = 0.01

    // MARK: 出力の名前

    /// ファイル名に入れる会議名の長さ。日本語 40 字は 120 バイトで、日時・ID・録音の種類（約 45 バイト）を足しても収まる。
    package static let fileTitleLength = 40
    /// 保存先のロックを書き込みの側が待つ上限。相手は 1 ファイルを移す間だけ持つので、ふつうは数ミリ秒で空く。
    /// 外付けのディスクなどで長引いても、会議の結果の保存は止めない。
    package static let outputLockWait: Duration = .seconds(5)

    // MARK: 履歴と再生

    /// 一覧の読み直しをまとめる時間。会議の処理が終わると、いくつかの知らせが続けて届く。
    package static let libraryRefreshDelay: Duration = .milliseconds(300)
    /// 「10秒戻す」「10秒進む」の秒数。
    package static let playbackSkip = 10.0
    /// 再生位置のスライダーを、キーで動かす秒数。
    package static let playbackKeyStep = 1.0
    /// 再生位置の表示を直す間隔（実際の時間の秒）。秒の表示が飛ばず、負荷も小さい。
    package static let playbackProgressInterval = 0.25

    // MARK: 処理の進み具合

    /// 段階ごとの時間の初期の見込み（秒）: 固定の分と、音声 1 分あたりの分。今のモデルの架空の会議で測った値
    /// （文字起こしと話者分離は架空会議 04 の 2 本の録音、議事録は
    /// Gemma での 1.3〜4.4 分の架空会議 5 本）。長い会議では測っていないので、
    /// この Mac でかかった時間で補正する。
    package static func expectedStageSeconds(_ stage: JobStage) -> (base: Double, perAudioMinute: Double) {
        switch stage {
        case .transcribing: (3, 3.5)
        case .diarizing: (1, 1.3)
        case .generatingMinutes: (25, 6)
        }
    }
    /// 補正に使う、新しい記録の数。
    package static let progressCalibrationSamples = 5
    /// 補正に使う記録の、見込みに対する比の範囲。外れるものは、別のモデルの記録やメモリの逼迫による遅れとみなして除く
    /// （この Mac の 12-14 の記録は前のモデルで、文字起こしが見込みの 9〜27 倍だった）。
    package static let progressCalibrationRange = 0.2...5.0
    /// 処理中に、表示の残りの時間を進める間隔。
    package static let progressRefreshInterval: Duration = .seconds(2)

    // MARK: 文字起こしの行

    /// 単語と単語の間がこれを超えたら行を切る（秒）。句点の無い話者の切り替わりで、2 人の発言が 1 行になるのを防ぐ。
    package static let lineMaxGap = 0.35
    /// 1 行がこれを超えて長くならないようにする（秒）。
    package static let lineMaxDuration = 20.0
    /// 単語を全文の中で探す幅（文字数）。
    package static let wordSearchLookahead = 40
    /// ここで行を切る文字（句点）。
    package static let sentenceEnds: Set<Character> = ["。", "？", "！", "?", "!"]

    // MARK: 話者

    /// 同じ話者の続く行を 1 行にまとめる、行と行の間の上限（秒）。
    package static let mergeSameSpeakerGap = 2.0
    /// 名前を当てる距離（1−cos）の上限。補正後の CAM++ と WeSpeaker を 7 対 3 で合わせた声に使う。
    package static let speakerMatchThreshold: Float = 0.545
    /// 1 番目と 2 番目の候補の距離の差の下限。
    package static let speakerMatchMargin: Float = 0.15
    /// 1 人あたり覚えておく声の数（新しいものから）。
    package static let maxRecentVoiceSamples = 3
    /// 声の平均を更新するのに要る、その会議で話した時間（秒）。
    package static let voiceAverageMinSeconds = 3.0
    /// 名前付けの画面の候補に出す、会話で「〜さん」と呼ばれた名前の数の上限。架空の会議 7 本で呼ばれた名前は多くて 3 人
    /// （2026-12-17）。誤変換の分を足し、ラベルが 2 行に収まる数にした。
    package static let maxMentionedNames = 5
    /// 呼ばれた名前とみなす、続いた漢字の長さの上限（文字）。名字はほぼ 3 文字までで、まれに 4 文字。
    /// それより長いものは、前の語とつながった見込み（「営業部田中さん」）。
    package static let maxMentionedKanjiName = 4
    /// 同じく、続いたカタカナの長さの上限（文字）。名前の 7 文字（クリストファー）が入る長さ。
    package static let maxMentionedKatakanaName = 8

    // MARK: 2 本の録音

    /// 文字起こしに渡すのに要る最短の長さ（標本の数。16kHz で 0.1 秒）。
    package static let minimumTranscribableFrames = ModelAudio.sampleRate / 10

    /// マイク側の行を、回り込んだ相手の声とみなす条件（`EchoedLines`）。架空会議 01〜04 に、実機のスピーカーと内蔵マイクで
    /// 測った響き・遅れ・雑音を加えた 8 本（半分は同時に話す）の 223 行で決めた。
    /// 相手側からの遅れの上限（秒）。実測は 0.14〜0.19 秒で、認識の時刻の揺れの分を足した。
    package static let echoLineLag = 0.5
    /// マイク側の行の長さのうち、相手側の行と重なる割合の下限。相手の言葉を聞いた後の復唱を残す。
    package static let echoLineOverlap = 0.5
    /// 隣り合う 2 文字の組のうち、同じ時刻の相手側の行にもある割合の下限。回り込みは 0.57 以上、自分の発言は 0.42 以下だった。
    package static let echoLineSimilarity = 0.5
    /// 言葉の割合では比べず、始まりがそろうかで見る行の長さ（文字。これより短い行）。
    package static let echoShortLine = 4
    /// 行の間に、エコー除去で下がった音量の下限（dB）。20 dB は、マイクの音の 99% が相手の声だったことに当たる。
    /// 自分の発言は、相手の声と重なっても 12 dB 以下。声が回り込みより 10 dB 小さい別の 3 本では、短い返事が 16 dB まで下がった。
    package static let echoLineRemoval: Float = 20
    /// 句点の無いまま切れた行を、次の行と 1 文にまとめて判定する、行と行の間の上限（秒）。
    package static let echoSentenceGap = 1.0
    /// 1 文にまとめた判定を使う行の長さ（文字。これより短い行）。長さを限らないと、自分だけの発言が 2 行消えた。
    package static let echoFragment = 8

    // MARK: 議事録

    /// 出力の上限（トークン）。
    package static let maxOutputTokens = 16_000
    /// 何も届かない状態がこれだけ続いたら打ち切る。
    package static let llmIdleTimeout: Duration = .seconds(600)
    /// 合計でこれだけたったら打ち切る。
    package static let llmTotalTimeout: Duration = .seconds(1_800)
    /// サーバーに終了の合図（SIGTERM）を送ってから、強制終了するまで待つ時間（12-16 までの 0.1 秒 × 30 回と同じ）。
    package static let llmServerTerminateGrace: Duration = .seconds(3)
    /// 議事録サーバーの起動を試す回数の上限。ほかのプログラムが使っているポートを引いたときだけ、別のポートで起動し直す。
    /// 1 回の衝突は 49 回に 1 回（2026-12-30 の比較）だったので、3 回続くのは約 12 万回に 1 回の見込み。
    package static let llmServerStartAttempts = 3
    /// ポートの先客が答えたとき、こちらのサーバーが衝突で終わるのを待つ上限。衝突で終わるまでは普段 0.1〜0.2 秒だが、
    /// 最初の起動で 8.3 秒かかったことがある（2026-12-30）。
    package static let llmServerBindGrace: Duration = .seconds(10)
    /// サーバーが終わった後、標準エラーの残りを読み終えるのを待つ上限。書き手はもういないので、すぐ終わる。
    package static let llmServerOutputGrace: Duration = .seconds(1)
    /// 子プロセス（議事録サーバー・文字起こし）を強制終了（SIGKILL）したあと、終了の知らせを待つ上限。強制終了はすぐ効くので、
    /// 過ぎたら知らせを取りこぼしたとみなし、次の会議の処理を止めないよう待つのをやめる。
    package static let childProcessKillGrace: Duration = .seconds(5)
    /// 文字起こしの子が結果を書き終えてから終わるまでの上限。あとはモデルを手放して終わるだけなので、過ぎたら強制終了する。
    package static let asrWorkerExitGrace: Duration = .seconds(30)

    // MARK: 用語集

    /// 用語の聞き違いの候補にする、読みの違いの上限（長い方の音の数に対する割合）。
    /// 長い言葉は偶然に近くなりにくいので広めに拾い、短いほど厳しくする。漢字の語（「現場」「最後」）は
    /// それ自体で意味が通るので、カタカナの語よりさらに厳しくする。
    static func glossaryDistance(sounds: Int, katakana: Bool) -> Double {
        switch sounds {
        case 8...: 0.37
        case 5...: katakana ? 0.25 : sounds == 5 ? 0.1 : 0.17
        default: katakana ? 0.2 : 0.1
        }
    }
    /// 判定のときに見せる、候補の前後の文字数。
    package static let glossaryContext = 45
    /// 読みと一言の説明だけ。長い応答で会議の処理を待たせない。
    package static let glossaryNoteTokens = 80
    /// 日本語変換中の連続した入力ごとにモデルを起動しない。
    package static let glossaryNoteDelay: Duration = .milliseconds(800)
    /// 1 回の判定で聞く候補の数の上限。超えた分は、同じ語の判定がすべて一致したときだけ同じにする。
    static let glossaryReviewLimit = 40
    /// 用語の判定を待つ時間。過ぎたら補正なしで議事録を作る。
    package static let glossaryReviewTimeout: Duration = .seconds(180)

    // MARK: 名前付け

    /// 名前付けを待つ時間。過ぎたら照合の結果で確定する。起動したときだけでなく、時計に合わせて確定する。
    package static let namingAutoConfirmAfter: Duration = .seconds(24 * 60 * 60)
}
