#!/usr/bin/env python3
"""Builds the data behind Dew's Acknowledgements page (`dew://acknowledgements`) at every build.

Run by the "Dew Package" target before the app is signed (project.yml), or by hand:

    scripts/generate-acknowledgements.py --cef ThirdParty/cef/current --packages build/DerivedData/SourcePackages --out X

It reads, every build, so nothing here is a hand-kept list of someone else's:
- Chromium's components from the CEF the build links (`CREDITS.html`, made by Chromium's licenses.py), and CEF's own
  license (`LICENSE.txt`, not among them);
- each resolved Swift package (SwiftPM's `workspace-state.json`) and the license file in its checkout;
- Licenses/convex-mobile-rs.json, the Rust crates in Convex's prebuilt library
  (scripts/generate-convex-rust-licenses.py), which must be for the Convex Swift version resolved, at the commit
  resolved: the version's tag can't have moved since;
- Licenses/manual.json: code ported into Dew and data files bundled from elsewhere.

It fails rather than ship notices short: a Chromium list under 300 components (a changed format), a package with no
license file, a Rust list for another Convex version or commit. Writes JSON, raw-deflate compressed (Foundation's `.zlib`):
sections of entries, each pointing at license texts kept once (492 Chromium components share 273).
"""
import argparse
import html
import json
import os
import re
import sys
import zlib

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
MIN_CHROMIUM = 300
LICENSE_PREFIXES = ('LICEN', 'COPYING', 'NOTICE', 'COPYRIGHT')
# What a package's license file says first, for the row's subtitle.
KNOWN = [('Apache License', 'Apache-2.0'), ('MIT License', 'MIT'), ('Permission is hereby granted, free of charge', 'MIT'),
         ('Redistribution and use in source and binary forms', 'BSD'), ('Mozilla Public License', 'MPL-2.0')]
# How a package is named on the page (SwiftPM's identity otherwise).
PACKAGE_NAMES = {'sparkle': 'Sparkle', 'grdb.swift': 'GRDB', 'sqlcipher.swift': 'SQLCipher', 'convex-swift': 'Convex Swift'}
# Convex Swift from anywhere but Convex's own repository is the universal republication (docs/dependencies.md).
CONVEX_UPSTREAM = 'https://github.com/convex/'


class Texts:
  def __init__(self):
    self.texts, self.index = [], {}

  def add(self, text):
    text = text.strip('\n')
    if text not in self.index:
      self.index[text] = len(self.texts)
      self.texts.append(text)
    return self.index[text]


def fail(message):
  sys.exit(f'error: Acknowledgements: {message}')


def chromium(cef, texts):
  path = os.path.join(cef, 'CREDITS.html')
  if not os.path.isfile(path):
    fail(f'no CREDITS.html in {cef}')
  with open(path, encoding='utf-8') as f:
    page = f.read()
  entries = []
  for product in re.finditer(r'<div class="product">(.*?)</div>\s*</div>', page, re.S):
    body = product.group(1)
    title = re.search(r'<span class="title">(.*?)</span>', body, re.S)
    homepage = re.search(r'<span class="homepage"><a href="(.*?)"', body, re.S)
    license = re.search(r'<div class="license">\s*<pre>(.*?)</pre>', body + '</div>', re.S)
    if not title or not license:
      continue
    entry = {'name': html.unescape(title.group(1)).strip(), 'texts': [texts.add(html.unescape(license.group(1)))]}
    if homepage:
      entry['homepage'] = html.unescape(homepage.group(1))
    entries.append(entry)
  products = page.count('<div class="product">')
  if len(entries) != products:
    fail(f'{len(entries)} of the {products} Chromium components in {path} read: has its format changed?')
  if len(entries) < MIN_CHROMIUM:
    fail(f'{len(entries)} Chromium components in {path}, expected at least {MIN_CHROMIUM}: has its format changed?')
  return entries


def cef_entry(cef, texts):
  path = os.path.join(cef, 'LICENSE.txt')
  if not os.path.isfile(path):
    fail(f'no LICENSE.txt in {cef}')
  version = re.search(r'cef_binary_([0-9.]+)', os.path.realpath(cef))
  with open(path, encoding='utf-8') as f:
    text = f.read()
  entry = {'name': 'Chromium Embedded Framework', 'license': 'BSD', 'homepage': 'https://github.com/chromiumembedded/cef',
           'texts': [texts.add(text)]}
  if version:
    entry['version'] = version.group(1)
  return entry


def license_name(text):
  head = text[:600]
  for words, name in KNOWN:
    if words in head:
      return name
  return ''


def packages(source_packages, texts):
  state_path = os.path.join(source_packages, 'workspace-state.json')
  if not os.path.isfile(state_path):
    fail(f'no Swift package state at {state_path}')
  with open(state_path, encoding='utf-8') as f:
    state = json.load(f)
  entries, versions, revisions = [], {}, {}
  for dep in state['object']['dependencies']:
    ref = dep['packageRef']
    identity = ref['identity']
    version = dep['state'].get('checkoutState', {}).get('version') or dep['state'].get('version') or ''
    versions[identity] = version
    revisions[identity] = dep['state'].get('checkoutState', {}).get('revision') or ''
    checkout = os.path.join(source_packages, 'checkouts', dep['subpath'])
    files = sorted(f for f in os.listdir(checkout) if f.upper().startswith(LICENSE_PREFIXES)) if os.path.isdir(checkout) else []
    if not files:
      fail(f'the Swift package {identity} has no license file in {checkout}')
    found = []
    for name in files:
      with open(os.path.join(checkout, name), encoding='utf-8', errors='replace') as f:
        found.append(f.read())
    location = ref.get('location', '')
    entry = {'name': PACKAGE_NAMES.get(identity, identity), 'version': version, 'license': license_name(found[0]),
             'homepage': location[:-4] if location.endswith('.git') else location, 'texts': [texts.add(t) for t in found]}
    if identity == 'grdb.swift':
      entry['note'] = "Zetetic's SQLCipher build of GRDB."
    elif identity == 'convex-swift' and not location.startswith(CONVEX_UPSTREAM):
      entry['note'] = "Convex's Swift client, republished with a universal macOS library."
    entries.append(entry)
  return entries, versions, revisions


def rust(path, convex_version, convex_revision, texts):
  with open(path, encoding='utf-8') as f:
    data = json.load(f)
  if not convex_version:
    fail(f'Convex Swift isn\'t among the resolved Swift packages, but {os.path.relpath(path, ROOT)} lists the crates in its '
         'library: remove the file (and its section) along with the package')
  if data['convexSwift'] != convex_version:
    fail(f"{os.path.relpath(path, ROOT)} is for Convex Swift {data['convexSwift']}, the build has {convex_version}: "
         'run scripts/generate-convex-rust-licenses.py (docs/dependencies.md, "Licenses")')
  if data.get('convexSwiftRevision') != convex_revision:
    fail(f"Convex Swift {convex_version} resolved at {convex_revision or 'no commit'}, but "
         f"{os.path.relpath(path, ROOT)} was made for it at {data.get('convexSwiftRevision') or 'no commit'}: its tag "
         'has moved. Find out why before building with it (docs/dependencies.md, "Convex Swift: the universal build")')
  remap = [texts.add(t) for t in data['texts']]
  return [{'name': c['name'], 'version': c['version'], 'license': c['license'], 'homepage': c['homepage'],
           'texts': [remap[i] for i in c['texts']]} for c in data['crates']]


def manual(path, texts):
  with open(path, encoding='utf-8') as f:
    data = json.load(f)
  out = []
  for e in data['entries']:
    entry = {k: e[k] for k in ('name', 'license', 'homepage', 'note') if e.get(k)}
    entry['texts'] = [texts.add(e['text'])]
    out.append(entry)
  return out


def main():
  parser = argparse.ArgumentParser(description=__doc__.split('\n')[0])
  parser.add_argument('--cef', default=os.path.join(ROOT, 'ThirdParty', 'cef', 'current'))
  parser.add_argument('--packages', required=True, help="SwiftPM's SourcePackages folder for this build")
  parser.add_argument('--licenses', default=os.path.join(ROOT, 'Licenses'))
  parser.add_argument('--out', required=True)
  parser.add_argument('--json', action='store_true', help='write plain JSON (for a look), not compressed')
  args = parser.parse_args()

  texts = Texts()
  swift, versions, revisions = packages(args.packages, texts)
  own = swift + manual(os.path.join(args.licenses, 'manual.json'), texts)
  convex = rust(os.path.join(args.licenses, 'convex-mobile-rs.json'), versions.get('convex-swift'),
                revisions.get('convex-swift'), texts)
  sections = [
    {'id': 'dew', 'title': "Dew's components", 'entries': sorted(own, key=lambda e: e['name'].lower())},
    {'id': 'convex', 'title': "Inside Convex Swift's library", 'entries': convex},
    {'id': 'cef', 'title': 'Chromium Embedded Framework', 'entries': [cef_entry(args.cef, texts)]},
    {'id': 'chromium', 'title': 'Chromium', 'entries': chromium(args.cef, texts),
     'source': 'https://source.chromium.org/chromium'},
  ]
  data = json.dumps({'version': 1, 'sections': sections, 'texts': texts.texts}, ensure_ascii=False,
                    separators=(',', ':')).encode('utf-8')
  if not args.json:
    deflate = zlib.compressobj(9, zlib.DEFLATED, -15)
    data = deflate.compress(data) + deflate.flush()
  os.makedirs(os.path.dirname(os.path.abspath(args.out)), exist_ok=True)
  tmp = args.out + '.tmp'
  with open(tmp, 'wb') as f:
    f.write(data)
  os.replace(tmp, args.out)
  counts = ', '.join(f"{s['id']} {len(s['entries'])}" for s in sections)
  print(f'Acknowledgements: {counts}; {len(texts.texts)} license texts, {len(data) // 1024} KB')


if __name__ == '__main__':
  main()
