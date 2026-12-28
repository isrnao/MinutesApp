"""発売前LPの静的ファイルを生成する。外部への送信は行わない。"""
import argparse
from html import escape
from pathlib import Path
import re
import shutil
import tempfile
from urllib.parse import urlsplit
from xml.etree import ElementTree as ET

ROOT = Path(__file__).resolve().parents[1]
SITE = ROOT / 'website'


def build(base, target):
    """LP内の比較・台本を含めて出力し、公開先の正規URLを設定する。"""
    target.mkdir(parents=True, exist_ok=False)
    site_map = ET.Element('urlset', xmlns='http://www.sitemaps.org/schemas/sitemap/0.9')
    # 旧プレビューURLの転送専用ファイルは公開しない。
    for source in sorted(SITE.rglob('*')):
        relative = source.relative_to(SITE)
        if not source.is_file() or 'benchmark' in relative.parts or source.name.startswith('.'):
            continue
        dest = target / relative
        dest.parent.mkdir(parents=True, exist_ok=True)
        if source.suffix != '.html':
            shutil.copyfile(source, dest)
            continue
        canonical = base + relative.as_posix().removesuffix('index.html')
        text = source.read_text(encoding='utf-8')
        meta = (f'<link rel="canonical" href="{escape(canonical)}">\n'
                f'    <meta property="og:url" content="{escape(canonical)}">\n  </head>')
        text = re.sub(r'</head\s*>', lambda _: meta, text)
        text = re.sub(r'property="og:image"\s+content="[^"]+"',
                      lambda _: f'property="og:image" content="{escape(base)}assets/share.png"', text)
        if 'rel="canonical"' not in text or f'{escape(base)}assets/share.png' not in text:
            raise ValueError(f'公開先のURLを設定できませんでした　{relative}')
        text = text.replace('index.html#', '#').replace('/index.html"', '/"')
        dest.write_text(text, encoding='utf-8')
        ET.SubElement(ET.SubElement(site_map, 'url'), 'loc').text = canonical
    ET.ElementTree(site_map).write(target / 'sitemap.xml', encoding='utf-8', xml_declaration=True)
    (target / 'robots.txt').write_text(f'User-agent: *\nAllow: /\nSitemap: {base}sitemap.xml\n', encoding='utf-8')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('url', help='公開先のHTTPSベースURL')
    args = parser.parse_args()
    url = urlsplit(args.url)
    if url.scheme != 'https' or not url.hostname or url.query or url.fragment or url.username or url.password:
        parser.error('公開先のHTTPSベースURLを指定してください')
    directory = ROOT / 'dist'
    directory.mkdir(exist_ok=True)
    out = Path(tempfile.mkdtemp(dir=directory, prefix='lp-')) / 'site'
    build(args.url.rstrip('/') + '/', out)
    print(out)
