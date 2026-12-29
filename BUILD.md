# MinutesApp の組み立て

Apple シリコンの Mac と、Swift 6.2 以降の6系を使います。基準の環境は初期設定済みの Xcode 27.0（27A266a、Swift 6.4、macOS SDK 27.0）です。Xcode 16.2 と Swift 6.2.4 でも動作を確かめています（[手順](#xcode-16-で組み立てる)）。最低の macOS は Sonoma（14.2）です。Xcode が標準以外の場所にある場合は DEVELOPER_DIR を設定してください。ネットワークを使うのは、最初に依存を取得する `scripts/fetch_assets.py` だけです。組み立て中は何も取得しません。

## 固定した依存

```bash
scripts/fetch_assets.py
```

公開元から約6 GB を取得し、次の場所に置きます。組み立てとテストだけなら `--skip-models` で約0.7 GB に減らせます。途中で止めても、もう一度流せば続きから始めます。中身は[固定値の一覧](scripts/local_assets.json)と [Haas の一覧](scripts/haas15.json)で照合し、違えば止まります。

| 入力 | 場所と検証内容 |
| --- | --- |
| FluidAudio 0.18.0（公開版のまま） | `.deps/fluidaudio-v0.18.0/`。`Sources` の全ファイルを照合 |
| SwiftPM の定義 | `Support/FluidAudio.swift` を使い、Diarizer のみ有効。TTS、外部 CLI、外部テストの依存を除外 |
| LocalVQE 1.0.3 | `.deps/offline/LocalVQE.xcframework` の arm64 静的ライブラリ、ヘッダー、モジュール定義、Info.plist |
| Haas-ja 1.5 | `.deps/offline/haas15` の GGUF、ライセンス2件と、固定したソースから CMake で組み立てた `speech`。`speech` はビルドした環境でハッシュが変わるため、組み立てた時の値を `.deps/offline/speech.sha256` に記録し、署名前に照合 |
| llama.cpp b13030 | `.deps/offline/llama`。別の場所に置くときは `MINUTES_LLAMA_DIR` で指定 |
| 専用モデル | `.deps/models-v3`。`minutes install-models .deps/models-v3` で取り込む。補正係数は `Models/voice/` から写す |
| エコー除去のテスト | `.deps/offline/localvqe-v1.4-aec-200K-f32.gguf`（任意） |

依存を更新するときは、原本と配布条件を確かめ、固定値を見直してから検査し直してください。llama.cpp の版を上げたら、`scripts/collect_ui_licenses.py` の版も直して流し、組み込みの Web 画面のライセンス（`Support/llama-ui-LICENSES.txt`）を集め直します。

## 組み立てと検証

`scripts/verify_build.sh` は、Xcode の版と依存を照合し、テスト、Release ビルド、簡易署名、同梱ヘルパーの起動検査を行います。最低の macOS（Sonoma）で起動できない部品や、画面を出すときに落ちる型の表記が入っていれば、そこで止まります。固定署名鍵と専用モデルは要りません。最後に「検証用」と表示された `dist/local/candidate.*/` に `MinutesApp.app` と `bin/minutes` ができます。検証用の候補は配布しないでください。

開発中は `scripts/build.sh release` で再コンパイルできます。`verify_build.sh` は、基準と違う環境では注意を表示して続けます。

### Xcode 16 で組み立てる

Xcode 16 に付属する Swift は古いため、[swift.org](https://www.swift.org/install/macos/) の Swift 6.2 以降を入れ、`TOOLCHAINS` で指定します。識別子は、入れたツールチェーンの `Info.plist` で確かめます。

```bash
plutil -extract CFBundleIdentifier raw /Library/Developer/Toolchains/swift-latest.xctoolchain/Info.plist
```

表示された値を、どのスクリプトにも同じように付けます。

```bash
TOOLCHAINS=org.swift.624202602241a scripts/setup_signing.sh
```

普段使うアプリは、最初に `scripts/setup_signing.sh` で自分用の署名鍵を用意して作ります。2回目からは `MINUTES_REQUIRE_SIGNING=1 scripts/make_app.sh release` で作り直せます。前の版は `dist/local/previous.*/` に残ります。会議を処理するには、専用モデル v3（約4.9 GiB）と録音の許可も必要です。モデルは設定画面か `dist/local/bin/minutes install-models <フォルダ>` で取り込みます。

## 本人の別の Mac に入れる

Xcode のない Mac でも使える、アプリとモデル入りのディスクイメージを作ります。公証は受けないので、ほかの人には渡しません。組み立て済みの `dist/local/MinutesApp.app` をそのまま使い、外部には送信しません。約8 GB の空き容量が必要です。

```bash
/usr/bin/python3 -B scripts/package_release.py dist/local/MinutesApp.app dist/personal \
  --personal --models "$HOME/Library/Application Support/MinutesApp/Models/v3"
```

`dist/personal` に `MinutesApp-personal.dmg`、`.sha256`、`はじめに.html` ができます。渡すのは .dmg だけで足ります。入れ方は、中の `はじめに.html` にあります。出力先が既にあると止まるので、作り直すときは別の名前にします。検査の内容は下の予行演習と同じです。

## 第三者への配布

商用でも配布できる構成です。先に[第三者のソフトウェアとモデル](THIRD_PARTY_NOTICES.md)の条件を確かめてください。`scripts/package_release.py` は指定した候補を別の作業場所に複製し、常用版を書き換えません。

配布するのは、公証済みのアプリと専用モデルを入れたディスクイメージ1つです。

| 名前 | 中身 |
| --- | --- |
| `MinutesApp.app`、`Applications` | 公証済みのアプリと、ドラッグ先へのリンク |
| `Models/` | 固定ハッシュと一致する専用モデル v3 |
| `はじめに.html` | 受け取る人向けの導入手順と利用条件。元は `Support/はじめに.html` で、`本人用` と `配布用` の印の付いた所は、作るものに合う片方だけが残る |
| `ライセンス/` | [第三者のソフトウェアとモデルの一覧](THIRD_PARTY_NOTICES.md)と原文。アプリ内の `Contents/Resources/Licenses` と同じ |

### 予行演習

外部に送信しません。アプリと専用モデルの約6 GBに加えて、2 GBの空き容量が必要です。

```bash
MINUTES_VERIFY_ONLY=1 scripts/make_app.sh release
```

最後の「検証用」に表示されたフォルダを `CANDIDATE` に設定して、次を実行します。

```bash
/usr/bin/python3 -B scripts/package_release.py "$CANDIDATE/MinutesApp.app" dist/rehearsal \
  --models "$HOME/Library/Application Support/MinutesApp/Models/v3"
```

ディスクイメージを読み取り専用で開き、構成、署名、ライブラリの参照、ヘルパーの起動、モデルのハッシュを検査します。名前に REHEARSAL と付いたファイルは配布できません。`--models` を省くと、アプリだけの ZIP を作ります。

渡すための複製では、次の2つを自動で整えます。元のアプリとモデルは変えません。

- 専用モデルのフォルダにほかのファイルが残っていても、v3 の固定一覧にあるものだけを入れる
- `speech` のエラー表示用に残る、ビルド元のフォルダ名を同じ長さの文字に置き換える

次の場合は途中で止まります。

- 想定外のファイルやリンクがある
- 実行ファイルに、ビルドした Mac のホームフォルダのパスが残っている
- モデルが固定ハッシュと一致しない
- 配布用の作成時に、ライセンスの原文が足りない（予行演習では注意だけを表示）

簡易署名には Team ID がないため、予行演習の llama-server は Hardened Runtime を使いません。本署名時に検査します。

### 配布用署名と Apple の公証

署名する Mac に次の2つを用意します。

1. **Developer ID Application 証明書と秘密鍵** Apple Developer Program のアカウント所有者が、Xcode の「Settings」→「Accounts」→「Manage Certificates」で作成します。Apple Development 証明書では代用できません。
2. **公証用のキーチェーンプロファイル** ターミナルで次を実行し、画面の案内に沿って Apple Account、Team ID、App 用パスワードを入力します。

```bash
xcrun notarytool store-credentials minutes-notary
```

証明書の SHA-1 は次で確認します。

```bash
security find-identity -v -p codesigning
```

次の操作は、アプリとモデルを含むディスクイメージを Apple に送信します。

```bash
/usr/bin/python3 -B scripts/package_release.py "$CANDIDATE/MinutesApp.app" dist/notarized \
  --models "$HOME/Library/Application Support/MinutesApp/Models/v3" \
  --notarize --identity "$DEVELOPER_ID_SHA1" --profile minutes-notary
```

[Apple の署名手順](https://developer.apple.com/documentation/xcode/creating-distribution-signed-code-for-the-mac/)と[公証手順](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution/)に沿って、ライブラリ、ヘルパー、アプリの順に署名します。アプリを公証してチケットを添付した後、ディスクイメージも署名・公証します。どちらかが承認されなければ出力を作りません。配布するのは、検査を通った `MinutesApp.dmg` とその `.sha256` だけです。

配布前に、開発環境のない別の Mac で、ダウンロード、初回起動、モデルの取り込み、録音の許可、架空会議の議事録保存を順に確認してください。常用版から配布版に替えると署名が変わるため、録音の許可をもう一度求められる場合があります。

## Mac App Store 版

モデルを同梱し、サンドボックスの中で動く版を作ります。常用版（`dist/local`）は変えません。識別子や表示名などの設定は [store.json](scripts/store.json)、権限は `Support/Store/` にあります。

```bash
scripts/make_store.py
```

`dist/store/` に、手元で試す版ができます。識別子に `.trial` が付くので、設定、データ、録音の許可はほかの版と分かれます。固定署名鍵と専用モデル v3 が必要です。

### サンドボックスの確認

次の動きは、サンドボックスの中でだけ変わりうるので、提出の前に実機で確かめます。二重に録らないよう、普段使いの MinutesApp は、録音や処理がないことを確かめて終了しておきます。

- [ ] Slack などの Electron 系アプリ、Chrome、Safari の会議で、相手の声が入る
- [ ] 会議の開始と終了を自動で見つける
- [ ] 文字起こし、話者の整理、議事録の作成が最後まで進む
- [ ] アプリを開き直しても、選んだ保存先に保存できる
- [ ] 履歴から録音を聞き直せる。録音をゴミ箱へ移せる
- [ ] 「議事録を修正…」で、保存先の外にある .md も直せる
- [ ] 用語集で、読みと意味の候補が出る
- [ ] 議事録の作成中にアプリを強制終了すると、`llama-server` も終わる
- [ ] 「ログイン時に起動」を切り替えられる

拒まれた操作は、確認の前に次を流しておくと見つけられます。ほかのアプリの名前の読み取りと、子のプログラムのメモリの計測が拒まれるのは、動作に影響しません。

```bash
/usr/bin/log stream --style compact --predicate 'sender == "Sandbox" AND eventMessage CONTAINS "deny"'
```

### 提出用のパッケージ

| 用意するもの | 内容 |
| --- | --- |
| App ID | `com.gijineko`（Explicit）。Capabilities の追加は要らない |
| 証明書と秘密鍵 | Apple Distribution と Mac Installer Distribution。後者はキーチェーンに `3rd Party Mac Developer Installer` と出る |
| プロビジョニングプロファイル | 種類は Mac App Store Connect。上の App ID と Apple Distribution 証明書を選んで作る |

証明書の SHA-1 は `security find-identity -v` で確認します。

```bash
scripts/make_store.py --identity "$APP_SHA1" --installer "$INSTALLER_SHA1" --profile "$PROFILE"
```

作るのは `.pkg` までで、Apple には送信しません。作業用にアプリの2倍と 1 GB（約13 GB）の空きが必要で、足りなければ始める前に止まります。証明書の種類、プロファイルのアプリ ID と期限、同梱するファイルの一覧、権限、モデルのハッシュが合わない場合も止まります。提出用の署名では手元で起動できないので、動作は TestFlight で確かめます。

提出の画面で決めること:

- **輸出コンプライアンス**　同梱の `llama-server` に BoringSSL が入っている（通信は `127.0.0.1` の http だけ）。該当するかを確かめてから答える。答えが決まるまで `ITSAppUsesNonExemptEncryption` は `Info.plist` に書かない
- **審査用のメモ**　通信の権限（client と server）は、同梱の `llama-server` と `127.0.0.1` で話すためだけに使うことを書く
- **カテゴリ**　アプリの設定は「仕事効率化」（`public.app-category.productivity`）。App Store Connect でも同じものを選ぶ

## 声の照合用モデル

`scripts/fetch_assets.py` が [CAM++](https://huggingface.co/FluidInference/campplus-coreml/tree/f316edbc70d9023a94aaf8965538aba4330dc28e) の前処理と本体、および [WeSpeaker](https://huggingface.co/FluidInference/speaker-diarization-coreml/tree/7eab74f3463c736418d0eb10296261ae581146c9/wespeaker_v2.mlmodelc) を取得します。いずれも変換済みの Core ML 版です。ハッシュは [shared_models.json](Sources/MinutesRuntime/Resources/shared_models.json) に固定しています。アプリから外部へ接続する処理はありません。

`Models/voice/calibration.bin` には、CAM++（192次元）、WeSpeaker（256次元）の順に、平均ベクトルと正方行列を行優先・リトルエンディアンの Float32 で格納しています。補正の計算と測定条件は[声の照合の検証](eval/voice/README.md)にまとめています。
