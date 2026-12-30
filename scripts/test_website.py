"""ローカル確認用と公開用のリンク、配布範囲、ストアへの案内を検査する。"""
from html.parser import HTMLParser
from pathlib import Path
from tempfile import TemporaryDirectory
import re
import unittest
from urllib.parse import urlsplit
from xml.etree import ElementTree as ET

from prepare_website import SITE, build

STORE = 'https://apps.apple.com/jp/app/id6853683835'


class Page(HTMLParser):
    def __init__(self, path):
        super().__init__()
        self.links = []
        self.ids = set()
        self.canonical = None
        self.og_image = None
        self.feed(path.read_text(encoding='utf-8'))
        self.close()

    def handle_starttag(self, tag, attrs):
        attr = dict(attrs)
        if 'id' in attr:
            self.ids.add(attr['id'])
        if attr.get('rel') == 'canonical':
            self.canonical = attr['href']
        if attr.get('property') == 'og:image':
            self.og_image = attr['content']
        for item in ('href', 'src', 'poster'):
            if attr.get(item):
                self.links.append(urlsplit(attr[item]))


class WebsiteTests(unittest.TestCase):
    def check_links(self, root):
        pages = {p: Page(p) for p in root.rglob('*.html')}
        home = (root / 'index.html').read_text(encoding='utf-8')
        self.assertIn('id="cats"', home)
        cats = home.split('id="cats"', 1)[1].split('</section>', 1)[0]
        self.assertEqual(cats.count('data-note='), 8)
        self.assertEqual(cats.count('aria-pressed="true"'), 1)
        icons = {p.name for p in (root / 'assets').glob('Menu*Template.png')}
        self.assertEqual(len(icons), 8)
        # 8つの状態は、開かなくても見える。
        self.assertNotIn('<details', cats)
        for icon in icons:
            animation = (root / 'assets' / icon).with_suffix('.svg')
            self.assertEqual(cats.count('srcset="assets/' + animation.name + '"'), 1)
            self.assertGreater(int(ET.parse(animation).getroot().attrib['data-frames']), 1)
            self.assertEqual(cats.count('assets/' + icon), 1)
        self.assertIn('id="demo"', home)
        self.assertIn('<video', home)
        # 自動再生は site.js が始める。音なし・ページ内・くり返しでないと、ブラウザが止めるか、途中で終わる。
        video = re.search(r'<video.*?>', home, re.S).group()
        for word in ('muted', 'loop', 'playsinline'):
            self.assertIn(word, video)
        self.assertNotIn('<dialog', home)
        # アイコン・名前・バッジは、冒頭のものが隠れたあとの帯でだけ見せる。
        header = re.search(r'<header class="head">.*?</header>', home, re.S).group()
        for part in ('class="dock"', 'class="brand"', 'assets/mac-app-store.svg'):
            self.assertIn(part, header)
        css = (root / 'assets/site.css').read_text(encoding='utf-8')
        self.assertIn('#top .dock:not(.stuck) :is(.brand, .badge) {\n  display: none;', css)
        self.assertIn('id="main-nav"', header)
        # 購入前の疑問の順（何が残る → 自分に合う → 使い方 → 続けられる → 安全 → 価格）を保つ。
        order = [home.index(f'id="{name}"') for name in ('sample', 'fit', 'how', 'routine', 'safety', 'mac', 'faq')]
        self.assertEqual(order, sorted(order))
        # 質問ごとに、答えの文と、議事録の画面で囲む場所がある。
        for spot in ('owner', 'due', 'decided', 'said'):
            for kind in ('spot', 'answer', 'ring'):
                self.assertIn(f'data-{kind}="{spot}"', home)
        self.assertNotRegex(home, r'data-answer="owner" hidden')
        # 試用版がないことと、間違えることがあることを、買う前に読める所へ書く。
        self.assertLess(home.index('間違えることがあります'), home.index('id="mac"'))
        self.assertIn('試用版はありません', home)
        self.assertIn('480<small>円</small>', home)
        # 公式バッジは冒頭と追従ヘッダーだけ。ほかの場所は文字のボタンで案内する。
        self.assertEqual(home.count('assets/mac-app-store.svg'), 2)
        self.assertEqual(home.count(f'href="{STORE}"'), 5)
        # 他製品との精度・速度の比較は、販売版で測り直すまで載せない。
        self.assertNotRegex(home, r'製品[KM]|誤り率|高精度')
        # トップの答えは、公開している出力と同じ内容にする。
        sample = (root / 'examples/weekly/sample.md').read_text(encoding='utf-8')
        for words in ('問い合わせフォームの入力欄を6個に修正する', '2026-12-16'):
            self.assertIn(words, sample)
            self.assertIn(words, home)
        self.assertIn('| 問い合わせフォームの入力欄を6個に修正する | 森 | 来週の水曜（2026-12-16） |', sample)
        self.assertIn('- サーバーラックの追加（部長の承認が必要なため保留）', sample)
        for path, page in pages.items():
            html = path.read_text(encoding='utf-8')
            self.assertIn('議事ねこ', html)
            self.assertNotRegex(html, r'議事(?:猫|ネコ)')
            self.assertNotRegex(html, r'発売(?:予定|前)')
            self.assertLessEqual(set(re.findall(r'https://apps\.apple\.com[^"]*', html)), {STORE})
            self.assertNotIn('MinutesApp', html.replace('https://github.com/isrnao/MinutesApp/', ''))
            if 'benchmark' not in path.relative_to(root).parts:
                self.assertIn('assets/gijineko.png', html)
            for link in page.links:
                if link.scheme:
                    continue
                dest = (path.parent / link.path).resolve() if link.path else path
                if dest.is_dir():
                    dest /= 'index.html'
                self.assertIn(root, dest.parents)
                self.assertTrue(dest.is_file(), f'{path} → {dest}')
                if link.fragment:
                    self.assertIn(link.fragment, pages[dest].ids, path)
        return pages

    def test_preview(self):
        pages = self.check_links(SITE)
        self.assertIn(SITE / 'benchmark/japanese-meetings/index.html', pages)

    def test_export(self):
        base = 'https://example.invalid/minutes/'
        with TemporaryDirectory() as tmp:
            root = Path(tmp).resolve() / 'site'
            build(base, root)
            self.assertFalse((root / 'benchmark').exists())
            pages = self.check_links(root)
            for path, page in pages.items():
                expected = base + path.relative_to(root).as_posix().removesuffix('index.html')
                self.assertEqual(page.canonical, expected)
                self.assertEqual(page.og_image, base + 'assets/share.png')
            urls = ET.parse(root / 'sitemap.xml').findall('.//{*}loc')
            self.assertCountEqual([node.text for node in urls], [p.canonical for p in pages.values()])
            self.assertIn(base + 'sitemap.xml', (root / 'robots.txt').read_text(encoding='utf-8'))


if __name__ == '__main__':
    unittest.main()
