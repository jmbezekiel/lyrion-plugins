#!/usr/bin/env python3
"""Packages the plugins into repo/ and writes repo/repo.xml, the file Lyrion reads.

Lyrion only offers an update when the version in a plugin's install.xml goes up, so
this refuses to package changed files under a version that was already built.
"""
import hashlib
import io
import re
import sys
import zipfile
from pathlib import Path
from xml.sax.saxutils import escape

ROOT = Path(__file__).resolve().parent
OUT = ROOT / 'repo'
GITHUB = 'jmbezekiel/lyrion-plugins'
RAW = f'https://raw.githubusercontent.com/{GITHUB}/main/repo'
PLUGINS = ('SmoothMix', 'SpacedShuffle', 'Vibes')


def package(folder):
    """Zip with fixed dates and modes, so that the same files always give the same zip."""
    data = io.BytesIO()
    with zipfile.ZipFile(data, 'w') as archive:
        for file in sorted(p for p in folder.rglob('*') if p.is_file()):
            info = zipfile.ZipInfo(file.relative_to(folder).as_posix(), (2020, 1, 1, 0, 0, 0))
            info.external_attr = 0o100644 << 16
            archive.writestr(info, file.read_bytes(), zipfile.ZIP_DEFLATED)
    return data.getvalue()


def strings(folder):
    """English texts from strings.txt."""
    text = (folder / 'strings.txt').read_text(encoding='utf-8')
    return dict(re.findall(r'^(\w+)\n\tEN\t(.*)$', text, re.M))


def field(folder, name):
    return re.search(f'<{name}>(.*?)</{name}>', (folder / 'install.xml').read_text(encoding='utf-8'))[1]


OUT.mkdir(exist_ok=True)
entries = []
for name in PLUGINS:
    folder = ROOT / name
    version = field(folder, 'version')
    text = strings(folder)
    data = package(folder)
    target = OUT / f'{name}-{version}.zip'

    if target.exists() and target.read_bytes() != data:
        sys.exit(f'{name} has changed: raise the version in {name}/install.xml first')
    for old in OUT.glob(f'{name}-*.zip'):
        if old != target:
            old.unlink()
    target.write_bytes(data)

    entries.append(f'''    <plugin name="{name}" version="{version}" minTarget="{field(folder, 'minVersion')}" maxTarget="*" target="unix|mac">
      <title lang="EN">{escape(text[field(folder, 'name')])}</title>
      <desc lang="EN">{escape(text[field(folder, 'description')])}</desc>
      <creator>{escape(field(folder, 'creator'))}</creator>
      <category>{field(folder, 'category')}</category>
      <link>https://github.com/{GITHUB}</link>
      <url>{RAW}/{target.name}</url>
      <sha>{hashlib.sha1(data).hexdigest()}</sha>
    </plugin>
''')
    print(target.name)

(OUT / 'repo.xml').write_text(f'''<?xml version="1.0" encoding="UTF-8"?>
<extensions>
  <details>
    <title lang="EN">jmbezekiel's plugins</title>
  </details>
  <plugins>
{''.join(entries)}  </plugins>
</extensions>
''', encoding='utf-8')
