# 第三者のソフトウェアとモデル

MinutesApp のソースコードは [MIT License](LICENSE) です。この一覧は、ソースの元になったもの、リポジトリに含まれるもの、組み立てたアプリとモデルに含まれるものを示します。

| 置き場所 | 第三者のもの |
| --- | --- |
| このリポジトリ | meeting-transcriber を元にしたコード、`Models/ReDimNet2B3.mlmodelc`（変換済みのモデル）、ライセンスの原文 |
| `scripts/fetch_assets.py` が公開元から取得するもの | 下の表の残り。リポジトリには入っていません |
| 組み立てたアプリ、配布用のディスクイメージ | 下の表のすべて |

組み立てたアプリとモデルを合わせた配布物は**非商用での利用**を前提にしています。話者の声を見分けるモデル ReDimNet2 B3 は、非商用の条件（CC BY-NC-SA 4.0）で公開されている VoxBlink2 を学習に使っているためです。この前提は、下の各ソフトウェアやモデルに元から付いているライセンスを変えるものではありません。

ライセンスの原文は、組み立てたアプリではこのファイルと同じフォルダに、リポジトリでは `Support/` にあります。FluidAudio・fastcluster・VBx・speech.cpp・ggml の原文は、取得したソースと一緒に `.deps/` に入ります。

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

llama-server には、このアプリでは使わない Web 画面も組み込まれています。確認できた主な部品は Svelte・SvelteKit（MIT）、Tailwind CSS 4.3.5（MIT）、highlight.js（BSD-3-Clause）、KaTeX（MIT）、mermaid（MIT）、nerdamer（MIT）、decimal.js 10.6.0（MIT、Copyright (c) 2025 Michael Mclaughlin）、PDF.js（Apache-2.0、Copyright 2024 Mozilla Foundation）です。全部品の一覧は llama.cpp の b13030 のソースを参照してください。

## モデル

| 名前 | 使い方と変更点 | ライセンス | 原文 |
| --- | --- | --- | --- |
| [Haas-ja-v1.5](https://huggingface.co/third-intelligence/Haas-ja-v1.5) | 日本語の文字起こし。[sakasegawa による GGUF Q8_0 変換版](https://huggingface.co/sakasegawa/Haas-ja-v1.5-GGUF) を同梱 | Apache-2.0 | `FluidAudio-LICENSE` と同じ本文 |
| [NVIDIA Nemotron 3 Diarizer](https://huggingface.co/FluidInference/nemotron-3-diarization-coreml)（Core ML） | 話者分離。FluidInference による変換版 | OpenMDW-1.1 | `OpenMDW-1.1.txt` |
| [ReDimNet2 B3](https://github.com/PalabraAI/redimnet2)（`b3-vb2+vox2+cnc2_v0-lm`） | 声の特徴。PyTorch の重みを Core ML（FP16）に変換し、話している区間だけで集計するように変更 | MIT、Copyright (c) 2026 Palabra.ai | `ReDimNet2-LICENSE.txt` |
| [LocalVQE](https://huggingface.co/LocalAI-io/LocalVQE) v1.4 AEC 200K | エコー除去 | Apache-2.0 | `LocalVQE-LICENSE.txt` |
| [Gemma 4 E4B](https://huggingface.co/unsloth/gemma-4-E4B-it-GGUF)（Q4_K_M） | 議事録の生成。Google のモデルを unsloth が量子化したもの | Apache-2.0 | `FluidAudio-LICENSE` と同じ本文 |

ReDimNet2 B3 の学習データは VoxBlink2（CC BY-NC-SA 4.0）、VoxCeleb2、CN-Celeb2 です。学習に使われた音声そのものは含まれていません。
