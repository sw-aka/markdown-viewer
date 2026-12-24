#!/usr/bin/env python3
"""Write release notes from the Conventional Commits since the last release.

The application shows the notes as plain text in its update window, so they use
no Markdown markup beyond list dashes, with the changes first.
"""
import argparse
import json
import pathlib
import re
import subprocess

GROUPS = [('feat', 'New'), ('fix', 'Fixed'), ('perf', 'Faster')]
# Changes to how the project is built or released do not affect the application.
INTERNAL_SCOPES = {'build', 'ci', 'deps', 'release', 'releases', 'test', 'tests'}
HEADER = re.compile(r'(?P<type>[a-z]+)(?:\((?P<scope>[^)]*)\))?(?P<breaking>!)?: (?P<text>.+)')
RELEASE_TAG = re.compile(r'(dev-|v)(\d+)\.(\d+)\.(\d+)')


def previous_tag(tags, channel, current):
    """Newest earlier release: Stable follows Stable, Development follows either."""
    found = []
    for tag in tags:
        match = RELEASE_TAG.fullmatch(tag)
        if match and tag != current and (channel == 'development' or match[1] == 'v'):
            found.append((tuple(int(part) for part in match.groups()[1:]), tag))
    return max(found)[1] if found else None


def changes(subjects):
    groups = {kind: [] for kind, _ in GROUPS}
    for subject in subjects:
        match = HEADER.fullmatch(subject.strip())
        if not match or match['type'] not in groups or match['scope'] in INTERNAL_SCOPES:
            continue
        text = match['text'][0].upper() + match['text'][1:]
        line = f'- {"Important: " if match["breaking"] else ""}{text}'
        if line not in groups[match['type']]:
            groups[match['type']].append(line)
    return groups


def notes(meta, subjects, previous, checksum):
    repository = f'https://github.com/{meta["repository"]}'
    groups = changes(subjects)
    lines = []
    for kind, title in GROUPS:
        if groups[kind]:
            lines += [title, '', *groups[kind], '']
    if not lines:
        lines = ['Maintenance release without changes to the application itself.', '']
    lines += [
        f'New installation: download {meta["archive"]} below and follow {repository}/blob/{meta["tag"]}/README.md#download',
        '',
        'Already installed: choose Markdown Viewer > Check for Updates… in the app.',
        '',
        f'SHA-256 of {meta["archive"]}: {checksum}',
    ]
    if previous:
        lines += ['', f'All changes: {repository}/compare/{previous}...{meta["tag"]}']
    return '\n'.join(lines) + '\n'


def git(*arguments):
    return subprocess.check_output(['git', *arguments], text=True).splitlines()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--release', type=pathlib.Path, required=True)
    release = parser.parse_args().release
    meta = json.loads((release / 'release.json').read_text())
    if git('rev-parse', '--is-shallow-repository') == ['true']:
        raise SystemExit('Release notes need the full Git history and its tags.')
    previous = previous_tag(git('tag', '--merged', 'HEAD'), meta['channel'], meta['tag'])
    subjects = git('log', '--no-merges', '--format=%s', f'{previous}..HEAD' if previous else 'HEAD')
    checksum = (release / f'{meta["archive"]}.sha256').read_text().split()[0]
    (release / 'notes.md').write_text(notes(meta, subjects, previous, checksum))


if __name__ == '__main__':
    main()
