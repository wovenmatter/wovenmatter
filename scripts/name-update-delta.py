#!/usr/bin/env python3
"""Give the generated delta an immutable, URL-safe build name before the feed is
signed, and print that name. Prints nothing when the feed offers no delta."""
from pathlib import Path
import re
import sys
import urllib.parse
import xml.etree.ElementTree as ET

SPARKLE = 'http://www.andymatuschak.org/xml-namespaces/sparkle'


def name(folder, version, build):
    ET.register_namespace('sparkle', SPARKLE)
    ET.register_namespace('dc', 'http://purl.org/dc/elements/1.1/')
    tree = ET.parse(folder / 'appcast.xml')
    enclosures = tree.findall(f'./channel/item/{{{SPARKLE}}}deltas/enclosure')
    if not enclosures:
        return ''
    if len(enclosures) != 1:
        raise ValueError('Expected at most one delta')
    enclosure = enclosures[0]
    old = enclosure.attrib[f'{{{SPARKLE}}}deltaFrom']
    if not re.fullmatch(r'[1-9]\d*', old) or int(old) >= build:
        raise ValueError(f'Invalid delta base {old}')
    url = urllib.parse.urlsplit(enclosure.attrib['url'])
    original = urllib.parse.unquote(url.path.rsplit('/', 1)[1])
    if Path(original).name != original or not original.endswith('.delta'):
        raise ValueError('Invalid generated delta name')
    final = f'WovenMatter_{version}_{build}_from_{old}_arm64.delta'
    (folder / original).rename(folder / final)
    enclosure.attrib['url'] = urllib.parse.urlunsplit(url._replace(path=url.path.rsplit('/', 1)[0] + '/' + final))
    tree.write(folder / 'appcast.xml', encoding='utf-8', xml_declaration=True)
    return final


if __name__ == '__main__':
    print(name(Path(sys.argv[1]), sys.argv[2], int(sys.argv[3])))
