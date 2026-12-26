#!/usr/bin/env python3
"""Publish only fully built and signed release assets from GitHub Actions."""
import json
import os
import pathlib
import re
import subprocess
import time

root = pathlib.Path('build/release')
meta = json.loads((root / 'release.json').read_text())
if os.environ.get('GITHUB_ACTIONS') != 'true':
    raise SystemExit('Publication is restricted to the reviewed GitHub Actions workflow.')


def number(version):
    return tuple(int(part) for part in version.split('.'))


def published(repository, channel):
    """Published versions on this channel, from their tags."""
    tags = subprocess.run(['gh', 'api', '--paginate', f'repos/{repository}/releases', '--jq', '.[] | select(.draft | not) | .tag_name'],
                          check=True, capture_output=True, text=True).stdout.split()
    prefix = 'dev-' if channel == 'development' else 'v'
    return [tag.removeprefix(prefix) for tag in tags if re.fullmatch(re.escape(prefix) + r'\d+\.\d+\.\d+', tag)]


newer = [version for version in published(meta['repository'], meta['channel']) if number(version) >= number(meta['version'])]
if newer:
    raise SystemExit(f'{meta["version"]} is not newer than the published {max(newer, key=number)}. Nothing was published.')
assets = [root / meta['archive'], root / f'{meta["archive"]}.sha256', root / 'appcast.xml']
notes = root / 'notes.md'
for asset in [*assets, notes]:
    if not asset.is_file():
        raise SystemExit(f'Missing signed release asset: {asset}')
args = ['gh', 'release', 'create', meta['tag'], *map(str, assets),
        '--repo', meta['repository'], '--target', os.environ['GITHUB_SHA'],
        '--title', f'{meta["channel"].title()} {meta["version"]}', '--notes-file', str(notes)]
args += ['--prerelease', '--latest=false'] if meta['channel'] == 'development' else ['--latest']
# Never overwrite an existing release or mutate an old signed download.
subprocess.run(args, check=True)


def keep_newest_latest():
    """Another release may have been approved at the same moment: the newest one stays the latest."""
    newest = max([meta['version'], *published(meta['repository'], 'stable')], key=number)
    if newest != meta['version']:
        subprocess.run(['gh', 'release', 'edit', f'v{newest}', '--repo', meta['repository'], '--latest'], check=True)


if meta['channel'] == 'stable':
    # Giving up here would leave the download link on an older version, so try again first.
    for pause in (5, 20, 60, None):
        try:
            keep_newest_latest()
            break
        except subprocess.CalledProcessError as error:
            print(error.stderr or error)
            if pause is None:
                raise SystemExit(f'{meta["version"]} is published, but the newest release could not be marked as the latest. '
                                 'Check which release GitHub shows as Latest and correct it there.')
            time.sleep(pause * float(os.environ.get('RETRY_PAUSE', 1)))
