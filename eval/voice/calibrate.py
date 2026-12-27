"""日本語の声の補正係数を再計算し、補正に使わなかった話者で照合精度を測る。アプリの実行には不要。"""
import argparse
from pathlib import Path

import numpy as np


CALIBRATION_CLIPS = 900
DIMENSIONS = (192, 256)


def read(path, width):
    x = np.fromfile(path, dtype="<f4").reshape(-1, width)
    if x.shape[0] != 3330 or not np.isfinite(x).all() or not np.allclose(np.linalg.norm(x, axis=1), 1, atol=1e-4):
        raise ValueError(f"{path.name} の件数または正規化を確認してください")
    return x


def fit(clean, opus):
    """話者間の違いを保ち、同じ話者の録音間でばらつく方向の重みを下げる。"""
    width = clean.shape[1]
    groups = np.stack([a[:CALIBRATION_CLIPS].reshape(-1, 3, width) for a in (clean, opus)], axis=1)
    groups = groups.reshape(-1, 6, width).astype("float64")
    mean = groups.mean(axis=(0, 1))
    centered = (groups - mean).reshape(-1, width)
    within = (groups - groups.mean(axis=1, keepdims=True)).reshape(-1, width)
    scale = (centered * centered).sum() / (within * within).sum()
    covariance = 0.2 * (centered.T @ centered) + 0.8 * (within.T @ within) * scale
    values, vectors = np.linalg.eigh(covariance)
    matrix = (vectors * (1 + values / values.mean()) ** -0.5) @ vectors.T
    return mean.astype("<f4"), matrix.astype("<f4")


def unit(rows):
    return rows / np.linalg.norm(rows, axis=1, keepdims=True)


def combine(inputs, params):
    parts = []
    for x, (mean, matrix), weight in zip(inputs, params, (0.7, 0.3)):
        parts.append(unit((x - mean) @ matrix.T) * np.float32(weight ** 0.5))
    return unit(np.column_stack(parts))


def rates(positive, negative):
    """同じしきい値での誤受入率と誤拒否率が最も近い点を採る。"""
    positive = np.sort(positive)
    negative = np.sort(negative)
    # 本人のスコアの直前・直後と、その間にある別人のスコアを考慮する。
    false_accepts = len(negative) - np.searchsorted(negative, positive)
    above = false_accepts / len(negative)
    below = np.r_[above[1:], 0]
    misses = np.arange(1, len(positive) + 1) / len(positive)
    nearest = np.clip(misses, below, above)
    best = np.argmin(abs(misses - nearest))
    threshold = negative[-1 - int(len(negative) * 0.001)]
    return (misses[best] + nearest[best]) / 2, np.mean(positive <= threshold)


def evaluate(embeddings, threshold, margin):
    x = unit(embeddings[CALIBRATION_CLIPS:])
    i = np.arange(len(x))
    j = (i // 3) * 3 + (i + 1) % 3
    k = (i // 3) * 3 + (i + 2) % 3
    different = (i[:, None] // 3) != (i[None, :] // 3)
    single = x @ x.T
    enrolled = unit(x[j] + x[k]) @ x.T
    eer, _ = rates(single[i, j], single[different])
    eer2, miss = rates(enrolled.diagonal(), enrolled[different])
    # 候補1名のときのアプリの判定。平均と各サンプルのうち最も近いものを使う。
    best = np.maximum.reduce([single[j], single[k], enrolled])
    print(f"EER {eer:.3%}  2件登録 {eer2:.3%}  誤受入0.1%時の見逃し {miss:.3%}  "
          f"固定しきい値での誤受入 {np.mean(best[different] > threshold):.5%}  "
          f"見逃し {np.mean(best.diagonal() <= threshold):.3%}")

    # 30人ずつの登録簿で、各人から同じ順番の1件を取り出してテストする。
    for size in (30, len(x) // 3):
        correct = incorrect = 0
        for start in range(0, len(x), 3 * size):
            for index in range(3):
                trial = np.arange(start + index, start + 3 * size, 3)
                scores = best[np.ix_(trial, trial)].T
                first = scores.argmax(axis=1)
                top_two = np.partition(scores, -2, axis=1)[:, -2:]
                assigned = (top_two[:, 1] > threshold) & (top_two[:, 1] - top_two[:, 0] >= margin)
                correct += int(np.sum(assigned & (first == np.arange(size))))
                incorrect += int(np.sum(assigned & (first != np.arange(size))))
        print(f"  登録{size}人  正解 {correct}  誤り {incorrect}  保留 {len(x) - correct - incorrect}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("folder", type=Path)
    parser.add_argument("--write", type=Path, help="補正係数を新しいファイルに書き出す")
    args = parser.parse_args()

    def inputs(condition):
        return [read(args.folder / f"{name}-{condition}.bin", width)
                for name, width in zip(("cam", "we"), DIMENSIONS)]

    params = [fit(c, o) for c, o in zip(inputs("clean"), inputs("opus"))]
    if args.write:
        with args.write.open("xb") as stream:
            for mean, matrix in params:
                stream.write(mean.tobytes())
                stream.write(matrix.tobytes())
    for condition in ("clean", "opus"):
        print(condition, end="  ")
        evaluate(combine(inputs(condition), params), 0.455, 0.15)


if __name__ == "__main__":
    main()
