"""手元の Haas 1.5 と Metal ワーカーを署名前に固定値で照合する。"""
import json
from pathlib import Path
import sys

from asset_check import check_files

PINNED = json.loads(Path(__file__).with_name("haas15.json").read_bytes())
FILES = dict(PINNED)
# speech は、ソースが同じでもビルドした環境でハッシュが変わる。fetch_assets.py が固定したソースから作ったときの記録を使う。
BUILT = Path(__file__).resolve().parents[1] / ".deps/offline/speech.sha256"
if BUILT.is_file():
    FILES["speech"] = BUILT.read_text().strip()

if __name__ == "__main__":
    check_files(Path(sys.argv[1]), FILES)
