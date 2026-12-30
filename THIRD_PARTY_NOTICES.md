# 第三者のソフトウェアとモデル

Gijineko のソースコードは [MIT License](LICENSE) です。配布物には `Gijineko-LICENSE.txt` として同梱します。

| 置き場所 | 含まれるもの |
| --- | --- |
| このリポジトリ | meeting-transcriber を元にしたコード、`Models/voice/calibration.bin`（声の補正係数）、ライセンスの原文 |
| `scripts/fetch_assets.py` が公開元から取得するもの | 下の表のソフトウェアとモデルのうち、リポジトリに含まれていないもの |
| 配布用ディスクイメージ | アプリ、専用モデル v3、ライセンスと出典の一覧 |

専用モデル v3 には、商用利用を禁じる条件のあるモデルを採用していません。再配布する場合は、下記の著作権表示、出典、変更内容、ライセンスの原文を配布物に含めてください。

ライセンスの原文は、組み立てたアプリではこのファイルと同じフォルダに、リポジトリでは `Support/` にあります。FluidAudio・fastcluster・VBx・speech.cpp・ggml の原文は、取得したソースと一緒に `.deps/` に入ります。

紹介ページ（`website/`）に置いた Mac App Store のバッジ（`website/assets/mac-app-store.svg`）は、Apple Inc. の商標と著作物です。MIT License の対象ではありません。[Apple のガイドライン](https://developer.apple.com/app-store/marketing/guidelines/)に従い、変更せずに使っています。配布物には入りません。

## ソフトウェア

| 名前 | 使い方と変更点 | ライセンス | 原文 |
| --- | --- | --- | --- |
| [meeting-transcriber](https://github.com/pasrom/meeting-transcriber) | 録音と処理の流れの元にしたアプリ。Swift のコードを書き直して使用し、一部に元のコードの構成が残る | MIT、Copyright (c) 2025 pasrom | `meeting-transcriber-LICENSE.txt` |
| [FluidAudio](https://github.com/FluidInference/FluidAudio) 0.18.0 | 話者分離。ソースは変えず、ビルド対象だけを限定 | Apache-2.0 | `FluidAudio-LICENSE` |
| [fastcluster](https://github.com/fastcluster/fastcluster) | FluidAudio に含まれるクラスタリング | BSD-2-Clause | `fastcluster-LICENSE.md` |
| [VBx](https://github.com/BUTSpeechFIT/VBx) | FluidAudio に含まれる話者のクラスタリングの元 | Apache-2.0 | `vbx-LICENSE.md` |
| [NVIDIA NeMo](https://github.com/NVIDIA/NeMo) | FluidAudio の Sortformer・Nemotron 3 の処理の移植元 | Apache-2.0 | `FluidAudio-LICENSE` と同じ本文 |
| [LocalVQE](https://github.com/localai-org/LocalVQE) 1.0.3 | エコー除去。macOS 用のライブラリは [pasrom/localvqe-xcframework](https://github.com/pasrom/localvqe-xcframework) | Apache-2.0、Copyright 2024-2026 Richard Sherwood Palethorpe | `LocalVQE-LICENSE.txt` |
| [llama.cpp](https://github.com/ggml-org/llama.cpp) b13030 と [ggml](https://github.com/ggml-org/ggml) | 議事録の生成。ggml は LocalVQE にも含まれる | MIT、Copyright (c) 2023-2026 The ggml authors | `llama.cpp-LICENSE` |
| [speech.cpp](https://github.com/nyosegawa/speech.cpp/tree/780b1c32a06b094d4085ed9bee25951651f50a84) | 音声認識ワーカー | MIT | `speech-LICENSE.txt` |
| [ggml](https://github.com/nyosegawa/ggml/tree/2e0321200c448d94b3528ff69e432125967a8430) | Metal 推論 | MIT | `ggml-LICENSE.txt` |
| [cpp-httplib](https://github.com/yhirose/cpp-httplib) | llama.cpp に含まれる通信の部品 | MIT | `cpp-httplib-LICENSE.txt` |
| [JSON for Modern C++](https://github.com/nlohmann/json) | llama.cpp に含まれる JSON の部品 | MIT | `nlohmann-json-LICENSE.txt` |
| [BoringSSL](https://boringssl.googlesource.com/boringssl) 0.20261105.0 | llama.cpp に含まれる暗号の部品 | Apache-2.0 ほか | `BoringSSL-LICENSE.txt` |
| stb_image、miniaudio、subprocess.h、SHA-256（Igor Pavlov） | llama.cpp に含まれる小さな部品 | パブリックドメイン（または同等の条件を選択可） | 表示の義務なし |

llama-server には、このアプリでは使わない Web 画面も組み込まれています。画面の部品287個（Svelte、Tailwind CSS、CodeMirror、KaTeX、highlight.js、PDF.js、pele、nerdamer など。版の違いも数える）の名前、版、ライセンスの原文は `llama-ui-LICENSES.txt` にまとめています。DOMPurify は、選べる2つのうち Apache-2.0 で使います。

画面には llama.cpp のロゴ（出典は [@ggml-org/llama-brand](https://www.npmjs.com/package/@ggml-org/llama-brand/v/0.1.0)、CC BY-NC 4.0）も含まれます。ggml-org は、Llama.cpp を示す目的でのロゴの再配布を、商用のソフトウェアへの同梱も含めて許可しています。形の変更、ロゴ自体の販売、提携や推奨と受け取られる使い方は許可の対象外です。許可の全文も同じファイルにあります。

## モデル

| 名前 | 使い方と変更点 | ライセンス | 原文 |
| --- | --- | --- | --- |
| [Haas-ja-v1.5](https://huggingface.co/third-intelligence/Haas-ja-v1.5) | 日本語の文字起こし。[sakasegawa による GGUF Q8_0 変換版](https://huggingface.co/sakasegawa/Haas-ja-v1.5-GGUF) を同梱 | Apache-2.0 | `FluidAudio-LICENSE` と同じ本文 |
| [NVIDIA Nemotron 3 Diarizer](https://huggingface.co/FluidInference/nemotron-3-diarization-coreml)（Core ML） | 話者分離。FluidInference による変換版 | OpenMDW-1.1 | `OpenMDW-1.1.txt` |
| [CAM++](https://www.modelscope.cn/models/iic/speech_campplus_sv_zh-cn_16k-common)（Alibaba / 3D-Speaker） | 声の特徴。Fluid Inference が前処理とモデルを [Core ML v2](https://huggingface.co/FluidInference/campplus-coreml/tree/f316edbc70d9023a94aaf8965538aba4330dc28e) に変換。Gijineko で帯域ごとに平均を引く | Apache-2.0（元モデルの配布ページの表示） | `FluidAudio-LICENSE` と同じ本文 |
| [WeSpeaker VoxCeleb ResNet34-LM](https://huggingface.co/pyannote/wespeaker-voxceleb-resnet34-LM) | 声の特徴。WeSpeaker の重みを pyannote が組み込み、Fluid Inference が前処理を統合して Core ML に変換し、重みを8ビットに圧縮（[wespeaker_v2 の出典](https://huggingface.co/FluidInference/speaker-diarization-coreml/blob/7eab74f3463c736418d0eb10296261ae581146c9/NOTICE.md)） | [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/) | `CC-BY-4.0.txt` |
| [LocalVQE](https://huggingface.co/LocalAI-io/LocalVQE) v1.4 AEC 200K | エコー除去 | Apache-2.0 | `LocalVQE-LICENSE.txt` |
| [Gemma 4 E4B](https://huggingface.co/unsloth/gemma-4-E4B-it-GGUF)（Q4_K_M） | 議事録の生成。Google のモデルを unsloth が量子化したもの | Apache-2.0 | `FluidAudio-LICENSE` と同じ本文 |

CAM++ は、元モデルの配布ページにある表示に従い、Apache-2.0 のモデルとして同梱します。Core ML 版も元モデルのライセンスに従います。

声の補正係数は [Mozilla Common Voice](https://common-voice.github.io/common-voice-docs/en/datasets/) 17.0 日本語（[CC0](https://creativecommons.org/publicdomain/zero/1.0/)）の300人分から算出した平均と変換行列です。個々の音声、個人ごとの特徴、話者 ID は配布しません。両モデルの重みは変えていません。
