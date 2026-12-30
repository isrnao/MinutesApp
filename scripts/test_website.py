"""ローカル確認用・発売前の公開用のリンクと配布範囲を検査する。"""
from html.parser import HTMLParser
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from urllib.parse import urlsplit
from xml.etree import ElementTree as ET

from prepare_website import SITE, build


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
        self.assertIn('id="cat-preview"', cats)
        self.assertIn('id="cat-motion"', cats)
        for icon in icons:
            animation = (root / 'assets' / icon).with_suffix('.svg')
            self.assertEqual(cats.count('srcset="assets/' + animation.name + '"'), 1)
            self.assertGreater(int(ET.parse(animation).getroot().attrib['data-frames']), 1)
            self.assertEqual(cats.count('assets/' + icon), 1)
        self.assertIn('id="demo"', home)
        self.assertIn('<video', home)
        self.assertIn('playsinline', home)
        self.assertNotIn('<dialog', home)
        # 訴求の順（欲しい → 使えそう → 安心 → 買おう）を保つ。
        order = [home.index(f'id="{name}"') for name in ('sample', 'how', 'routine', 'safety', 'mac', 'faq')]
        self.assertEqual(order, sorted(order))
        self.assertIn('480<small>円</small>', home)
        # 他製品との精度・速度の比較は、販売版で測り直すまで載せない。
        self.assertNotRegex(home, r'製品[KM]|誤り率|高精度')
        # トップの実例は、公開している出力と同じ文にする。
        sample = (root / 'examples/weekly/sample.md').read_text(encoding='utf-8')
        script = (root / 'assets/site.js').read_text(encoding='utf-8')
        for line in ('問い合わせフォームの入力欄を6個に修正する | 森 | 来週の水曜（2026-12-16）',
                     'サーバーラック追加の見積書を送付する | 原 | 金曜（2026-12-11）',
                     '背景写真を冬の景色に差し替える | 森 | 今月末（2026-12-31）'):
            self.assertIn(line, sample)
            for cell in line.split(' | '):
                self.assertIn(cell, home + script)
        for path, page in pages.items():
            html = path.read_text(encoding='utf-8')
            self.assertIn('議事ねこ', html)
            self.assertNotRegex(html, r'議事(?:猫|ネコ)')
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

    def test_prelaunch_export(self):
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
