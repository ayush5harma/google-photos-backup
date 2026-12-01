#!/usr/bin/env python3
"""Build the static project site into build/site.

Pages live in site/src/pages/<slug>.html as a small header (title, description)
and a body. This script wraps each one in site/src/layout.html, which carries
the shared header, navigation and footer, fills in the release versions, copies
the screenshots a page names from docs/, and fails on anything that would ship
broken: an unresolved placeholder, a missing link target or anchor, a missing
image, a missing alt text, a script, or a request to anyone but GitHub links.
"""
from html.parser import HTMLParser
from pathlib import Path
import json
import re
import shutil
import struct
import sys
from urllib.parse import urlsplit

ROOT = Path(__file__).resolve().parents[1]
SITE = ROOT / 'site'
OUTPUT = ROOT / 'build' / 'site'
BASE_URL = 'https://ayush5harma.github.io/google-photos-backup/'

# (slug, label) in navigation order. The slug is the page file name.
PAGES = [
    ('index', 'Home'),
    ('mac', 'Mac'),
    ('windows', 'Windows'),
    ('android', 'Android'),
    ('ios', 'iPhone and iPad'),
    ('how-it-works', 'How it works'),
    ('privacy', 'Privacy and security'),
    ('updating', 'Updating'),
    ('faq', 'FAQ'),
    ('credits', 'Credits'),
]
VERSION_PATTERN = r'\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?'
# The iOS app's source for Eider (scripts/ios-source.py writes it), and the one
# link that is allowed to leave https: Eider's own scheme, pointing at it.
SOURCE_NAME = 'apps.json'
SOURCE_LINK = f'eider://source/{BASE_URL}{SOURCE_NAME}'
RELEASE_FILES = 'https://github.com/ayush5harma/google-photos-backup/releases/download/v'


class Document(HTMLParser):
    """Collects what the checks need from one built page."""

    def __init__(self):
        super().__init__()
        self.targets = []   # (attribute, value) of every link or resource
        self.ids = set()
        self.problems = []
        self.h1 = 0
        self.title = ''
        self.description = ''
        self._in_title = False

    def handle_starttag(self, tag, attributes):
        attrs = dict(attributes)
        if 'id' in attrs:
            self.ids.add(attrs['id'])
        if tag == 'script':
            self.problems.append('a <script> element')
        if tag == 'h1':
            self.h1 += 1
        if tag == 'title':
            self._in_title = True
        if tag == 'meta' and attrs.get('name') == 'description':
            self.description = attrs.get('content', '')
        if tag == 'img' and not attrs.get('alt', '').strip() and attrs.get('alt') != '':
            self.problems.append(f'an <img> without alt: {attrs.get("src")}')
        if tag == 'link' and attrs.get('rel') == 'canonical':
            return  # a name for the page, not something it loads
        for key in ('href', 'src'):
            if attrs.get(key):
                self.targets.append((tag, key, attrs[key]))
        if attrs.get('srcset'):
            for candidate in attrs['srcset'].split(','):
                self.targets.append((tag, 'srcset', candidate.strip().split()[0]))

    def handle_endtag(self, tag):
        if tag == 'title':
            self._in_title = False

    def handle_data(self, data):
        if self._in_title:
            self.title += data


def png_size(path):
    if not path.is_file():
        raise ValueError(f'docs/{path.name} is used by the site but does not exist')
    header = path.read_bytes()[:24]
    if header[:8] != b'\x89PNG\r\n\x1a\n':
        raise ValueError(f'{path} is not a PNG')
    return struct.unpack('>II', header[16:24])


def read_page(path):
    text = path.read_text()
    head, separator, body = text.partition('\n---\n')
    if not separator:
        raise ValueError(f'{path.name}: expected a header, a line of ---, then the body')
    fields = dict(line.split(': ', 1) for line in head.strip().splitlines())
    if set(fields) != {'title', 'description'}:
        raise ValueError(f'{path.name}: the header needs exactly a title and a description')
    return fields['title'], fields['description'], body.strip() + '\n'


def navigation(current):
    links = []
    for slug, label in PAGES:
        mark = ' aria-current="page"' if slug == current else ''
        links.append(f'<a href="{slug}.html"{mark}>{label}</a>')
    return '\n        '.join(links)


def escape_attribute(value):
    return value.replace('&', '&amp;').replace('"', '&quot;').replace('<', '&lt;')


def add_image_sizes(body, name):
    """Gives every local screenshot its pixel size so the page does not jump while it loads."""
    def size(match):
        tag = match.group(0)
        source = re.search(r'\ssrc="assets/([^"]+)"', tag)
        if not source or ' width=' in tag:
            return tag
        width, height = png_size(ROOT / 'docs' / source.group(1))
        return tag[:-1].rstrip('/').rstrip() + f' width="{width}" height="{height}">'
    return re.sub(r'<img\b[^>]*>', size, body)


def publish_source():
    """Copies the Eider source, refusing one that would send a phone anywhere but this project's releases."""
    source = json.loads((SITE / 'src' / SOURCE_NAME).read_text())
    apps = source.get('apps', [])
    if len(apps) != 1 or not apps[0].get('versions'):
        raise ValueError(f'{SOURCE_NAME} must list one app with at least one version')
    for entry in apps[0]['versions']:
        if not entry.get('downloadURL', '').startswith(RELEASE_FILES):
            raise ValueError(f'{SOURCE_NAME}: {entry.get("downloadURL")} is not a release file of this project')
        if not re.fullmatch(r'[0-9a-f]{64}', entry.get('sha256', '')) or not entry.get('size'):
            raise ValueError(f'{SOURCE_NAME}: version {entry.get("version")} needs a SHA-256 and a size')
    for url in [source.get('iconURL', ''), apps[0].get('iconURL', '')]:
        if not url.startswith(BASE_URL) or not (OUTPUT / url[len(BASE_URL):]).is_file():
            raise ValueError(f'{SOURCE_NAME}: the icon {url} is not a file of this site')
    (OUTPUT / SOURCE_NAME).write_text(json.dumps(source, indent=2, ensure_ascii=False) + '\n')


def main():
    version = (ROOT / 'VERSION').read_text().strip()
    # The APK is signed outside CI, so Android can lag the desktop release.
    android_version = (ROOT / 'Android' / 'VERSION').read_text().strip()
    for value in (version, android_version):
        if not re.fullmatch(VERSION_PATTERN, value):
            raise ValueError('VERSION must be a release version')
    if OUTPUT.is_symlink() or (ROOT / 'build').is_symlink():
        raise ValueError('Build output must not be a symbolic link')
    if OUTPUT.exists():
        shutil.rmtree(OUTPUT)
    (OUTPUT / 'assets').mkdir(parents=True)

    layout = (SITE / 'src' / 'layout.html').read_text()
    slugs = [slug for slug, _ in PAGES]
    found = sorted(path.stem for path in (SITE / 'src' / 'pages').glob('*.html'))
    if found != sorted(slugs):
        raise ValueError(f'site/src/pages holds {found}, the navigation lists {sorted(slugs)}')

    def fill(text):
        text = text.replace('__ANDROID_VERSION__', android_version).replace('__VERSION__', version)
        if '__VERSION__' in text or '__ANDROID_VERSION__' in text:
            raise ValueError('Unresolved release version')
        return text

    for slug, label in PAGES:
        title, description, body = read_page(SITE / 'src' / 'pages' / f'{slug}.html')
        body = add_image_sizes(fill(body), slug)
        page = (layout
                .replace('{{title}}', escape_attribute(fill(title)).replace('"', '&quot;'))
                .replace('{{description}}', escape_attribute(fill(description)))
                .replace('{{canonical}}', BASE_URL if slug == 'index' else f'{BASE_URL}{slug}.html')
                .replace('{{navigation}}', navigation(slug))
                .replace('{{version}}', version)
                .replace('{{content}}', body))
        (OUTPUT / f'{slug}.html').write_text(page)
    (OUTPUT / 'styles.css').write_text((SITE / 'styles.css').read_text())
    (OUTPUT / '.nojekyll').touch()

    # Copy the screenshots the pages name, and only those.
    needed = set()
    for slug in slugs:
        needed.update(re.findall(r'(?:src|srcset)="assets/([^"\s]+)', (OUTPUT / f'{slug}.html').read_text()))
    for name in sorted(needed):
        source = ROOT / 'docs' / name
        if not source.is_file():
            raise ValueError(f'docs/{name} is used by the site but does not exist')
        shutil.copyfile(source, OUTPUT / 'assets' / name)
    publish_source()

    documents = {}
    for slug in slugs:
        document = Document()
        text = (OUTPUT / f'{slug}.html').read_text()
        if '{{' in text or '__VERSION__' in text:
            raise ValueError(f'{slug}.html has an unresolved placeholder')
        document.feed(text)
        documents[slug] = document
    checked = 0
    titles = set()
    for slug, document in documents.items():
        where = f'{slug}.html'
        if document.problems:
            raise ValueError(f'{where} has {document.problems[0]}')
        if document.h1 != 1:
            raise ValueError(f'{where} needs exactly one <h1>, has {document.h1}')
        if not document.title.strip() or document.title in titles:
            raise ValueError(f'{where} needs its own <title>')
        titles.add(document.title)
        if len(document.description.strip()) < 40:
            raise ValueError(f'{where} needs a real description')
        for tag, key, target in document.targets:
            parsed = urlsplit(target)
            checked += 1
            if target == SOURCE_LINK and tag == 'a':
                continue
            if parsed.scheme or parsed.netloc:
                if parsed.scheme != 'https':
                    raise ValueError(f'{where}: unexpected external URL {target}')
                # The page itself may not load anything from elsewhere: only
                # links the reader chooses to follow may leave the site.
                if tag != 'a':
                    raise ValueError(f'{where}: <{tag} {key}> loads from outside the site: {target}')
                continue
            if parsed.path:
                local = (OUTPUT / parsed.path).resolve()
                if local.is_dir():
                    local = local / 'index.html'
                if not local.is_relative_to(OUTPUT.resolve()) or not local.is_file():
                    raise ValueError(f'{where}: missing or escaping local target {target}')
                ids = documents[local.stem].ids if local.suffix == '.html' and local.stem in documents else None
                destination = local.name
            else:
                ids, destination = document.ids, where
            if parsed.fragment and ids is not None and parsed.fragment not in ids:
                raise ValueError(f'{where}: {destination} has no anchor #{parsed.fragment}')
    print(f'Built Photos Backup {version}: {OUTPUT} ({len(slugs)} pages, {checked} links/assets checked)')


if __name__ == '__main__':
    try:
        main()
    except ValueError as error:
        sys.exit(f'build-site: {error}')
