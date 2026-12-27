#!/usr/bin/python3
"""llama-server に組み込まれた Web 画面の部品のライセンスを公開元から集め、1つのファイルにまとめる。

  scripts/collect_ui_licenses.py Support/llama-ui-LICENSES.txt

llama.cpp の版を上げたときだけ流す。画面のソースの import から使う部品を割り出し、package-lock.json の
固定版で依存をたどる。組み立てのときに省かれた部品も含むことがある。取得するのはソースとライセンスの本文だけ。
"""
import argparse
import concurrent.futures
import json
import re
import urllib.parse
import urllib.request
from pathlib import Path

TAG, COMMIT = "b13030", "a0292428f74eb01d5b2c8a79ef032afdbd43a4e0"
SOURCE = f"https://raw.githubusercontent.com/ggml-org/llama.cpp/{COMMIT}/"
TREE = f"https://api.github.com/repos/ggml-org/llama.cpp/git/trees/{COMMIT}?recursive=1"
CODE = re.compile(r"ui/(apps/chat|lib/(ui|harness|huggingface|voice))/src/.*\.(ts|js|mjs|svelte|css|scss)$")
NOT_SHIPPED = re.compile(r"\.(test|spec|stories)\.|/vendors/")
IMPORT = re.compile(r"""(?:from\s*|import\s*\(\s*|import\s+|@import\s+(?:url\()?|@plugin\s+|@use\s+)(['"])([^'"\n]+)\1""")
# import に現れないが、組み立てで入るもの。
IMPLICIT = {"esm-env", "katex", "rehype-highlight", "vite"}
LICENSE = re.compile(r"(^|/)(licen[sc]e|copying|notice|ofl|brand-usage)[^/.]*(\.(md|txt))?$", re.I)
# DOMPurify は Apache-2.0 か MPL-2.0 を選べるので、Apache-2.0 で使う。
UNUSED = {("dompurify", "/LICENSE-MPL"), ("dompurify", "/src/license_header")}
# パッケージに原文が入っていないもの。
ELSEWHERE = {
    "@polka/url": "lukeed/polka/05d0e8d533e8cac8e9991fc433a3f0bf4472f39d/license",
    "sirv": "lukeed/sirv/6139d22a47a20500ce06d95af077d1e2e2dbceb3/license",
    "rehype-katex": "remarkjs/remark-math/8c571754953ef4c640961ee549ef630a2195e76a/license",
    "remark-math": "remarkjs/remark-math/8c571754953ef4c640961ee549ef630a2195e76a/license",
}
DECLARED = {"is-reference": "MIT、作者 Rich Harris", "locate-character": "MIT、作者 Rich Harris"}


def get(url):
    for left in (2, 1, 0):
        try:
            request = urllib.request.Request(url, headers={"User-Agent": "license-collector"})
            return urllib.request.urlopen(request, timeout=30).read().decode("utf-8")
        except OSError:
            if not left:
                raise


def imported(sources):
    names = set()
    for text in sources:
        for match in IMPORT.finditer(text):
            parts = match[2].split("/")
            names.add("/".join(parts[:2]) if parts[0].startswith("@") else parts[0])
    return names


def resolve(lock, name, parent):
    """Node.js と同じ順で、内側の node_modules から探す。"""
    while True:
        key = f"{parent}/node_modules/{name}" if parent else f"node_modules/{name}"
        if key in lock:
            return key
        if not parent:
            return None
        parent = parent.rpartition("/node_modules/")[0]


def closure(lock, roots):
    pending = [key for key in (resolve(lock, name, "") for name in roots) if key]
    seen = set()
    while pending:
        key = pending.pop()
        # llama.cpp の中の部品（link）と、組み立ての道具である vite の依存は含めない。
        if key in seen or lock[key].get("link"):
            continue
        seen.add(key)
        if key != "node_modules/vite":
            for name in lock[key].get("dependencies", {}):
                found = resolve(lock, name, key)
                if not found:
                    raise ValueError(f"依存の版が分かりません　{name}")
                pending.append(found)
    return sorted({(key.rpartition("node_modules/")[2], lock[key]["version"]) for key in seen})


def package_notices(package):
    name, version = package
    label = f"{name} {version}"
    if name in DECLARED:
        return [(label, f"パッケージと公開元に原文のファイルが無い。package.json の表示は {DECLARED[name]}。")]
    if name in ELSEWHERE:
        return [(label, get("https://raw.githubusercontent.com/" + ELSEWHERE[name]))]
    listed = json.loads(get(f"https://data.jsdelivr.com/v1/packages/npm/{name}@{version}?structure=flat"))["files"]
    files = [f["name"] for f in listed if LICENSE.search(f["name"]) and "/node_modules/" not in f["name"]]
    files = [f for f in files if (name, f) not in UNUSED]
    if not files:
        raise ValueError(f"ライセンスの原文が見つかりません　{label}")
    base = f"https://cdn.jsdelivr.net/npm/{name}@{version}"
    return [(label if f == "/LICENSE" or len(files) == 1 else label + f" {f}", get(base + urllib.parse.quote(f)))
            for f in files]


def render(notices):
    """同じ本文は1回だけ載せ、当てはまる部品をその上に並べる。"""
    groups = {}
    for label, text in notices:
        body = "\n".join(line.rstrip() for line in text.splitlines()).strip("\n")
        groups.setdefault(body, []).append(label)
    out = [f"llama-server（llama.cpp {TAG}）に組み込まれた Web 画面の部品とライセンス",
           "scripts/collect_ui_licenses.py で公開元から集めた。MinutesApp はこの画面を使わない。",
           "llama.cpp のロゴの出典は @ggml-org/llama-brand。商用の再配布の条件はその BRAND-USAGE.md にある。"]
    for body, labels in sorted(groups.items(), key=lambda item: sorted(item[1])):
        out += ["", "=" * 78, *sorted(set(labels)), "-" * 78, "", body]
    return "\n".join(out) + "\n"


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("output", type=Path)
    output = parser.parse_args().output
    paths = [item["path"] for item in json.loads(get(TREE))["tree"] if item["type"] == "blob"]
    sources = [p for p in paths if CODE.search(p) and not NOT_SHIPPED.search(p)]
    vendored = [p for p in paths if p.startswith("ui/apps/chat/src/lib/vendors/") and LICENSE.search(p)]
    if not sources or not vendored:
        raise ValueError("画面のソースの場所が変わっています")
    with concurrent.futures.ThreadPoolExecutor(12) as pool:
        names = imported(pool.map(lambda p: get(SOURCE + urllib.parse.quote(p)), sources))
        lock = json.loads(get(SOURCE + "ui/apps/chat/package-lock.json"))["packages"]
        print("一覧に版が無い import（型、llama.cpp の中の部品）　" + "、".join(sorted(n for n in names if not resolve(lock, n, ""))))
        packages = closure(lock, names | IMPLICIT)
        notices = [("llama.cpp の Web 画面", get(SOURCE + "ui/apps/chat/LICENSE"))]
        notices += [(p.split("/")[-2] + "（画面のソースに同梱）", get(SOURCE + p)) for p in vendored]
        for found in pool.map(package_notices, packages):
            notices += found
    output.write_text(render(notices), encoding="utf-8")
    print(f"部品 {len(packages) + len(vendored)} 個　{output}")


if __name__ == "__main__":
    main()
