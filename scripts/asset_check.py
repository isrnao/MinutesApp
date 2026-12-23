"""固定したハッシュとファイル一式を照合する。"""
import hashlib


def check_files(directory, files, *, exact=True, extra=frozenset()):
    if directory.is_symlink():
        raise ValueError('リンクは使用できません')
    if exact:
        # Finder がフォルダを開いただけで作る .DS_Store は、余分なファイルに数えない。
        paths = [p for p in directory.rglob('*') if p.name != '.DS_Store']
        if any(p.is_symlink() for p in paths) or {
            str(p.relative_to(directory)) for p in paths if p.is_file()
        } != set(files) | extra:
            raise ValueError(f"ファイルの不足、余分なファイル、またはリンクがあります　{directory}")
    for name, expected in files.items():
        path = directory / name
        if path.resolve() != directory.resolve() / name or not path.is_file():
            raise ValueError(f'参照先が不正です　{name}')
        digest = hashlib.sha256()
        with (directory / name).open('rb') as stream:
            for block in iter(lambda: stream.read(1024 * 1024), b''):
                digest.update(block)
        if digest.hexdigest() != expected:
            raise ValueError(f'SHA-256 が一致しません　{directory / name}')
