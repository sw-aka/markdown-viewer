#!/usr/bin/env python3
"""Refuse a release archive that would unpack outside the application bundle.

With a folder as second argument, also require that the folder holds exactly
the entries of the archive: other tools can find entries that Python does not.
"""
import os
import posixpath
import stat
import sys
import zipfile

APP = 'Markdown Viewer.app'


def resolve(path, links):
    """Follow every link in the path, like the file system does. None: loop."""
    done, waiting, steps = [], path.split('/'), 0
    while waiting:
        part = waiting.pop(0)
        if part in ('', '.'):
            continue
        if part == '..':
            if not done:
                return '..'
            done.pop()
            continue
        done.append(part)
        target = links.get('/'.join(done))
        if target is not None:
            steps += 1
            if steps > 40:
                return None
            done.pop()
            waiting = target.split('/') + waiting
    return '/'.join(done)


def problems(archive):
    with zipfile.ZipFile(archive) as bundle:
        entries = bundle.infolist()
        if not entries:
            yield 'The archive is empty.'
        names = [entry.filename.rstrip('/') for entry in entries]
        for name in {name for name in names if names.count(name) > 1}:
            yield f'Duplicate archive entry: {name}'
        # Sparkle.framework needs relative links inside itself.
        links = {name: bundle.read(entry).decode() for name, entry in zip(names, entries)
                 if stat.S_ISLNK(entry.external_attr >> 16)}
        for name in names:
            if posixpath.normpath(name) != name or name.split('/')[0] != APP:
                yield f'Unexpected archive entry: {name}'
                continue
            parent = posixpath.dirname(name)
            if any(parent == link or parent.startswith(link + '/') for link in links):
                yield f'Archive entry inside a symbolic link: {name}'
            if name in links:
                resolved = resolve(name, links)
                if links[name].startswith('/') or resolved is None or not resolved.startswith(APP + '/'):
                    yield f'Symbolic link leaves the application: {name}'


def differences(archive, folder):
    with zipfile.ZipFile(archive) as bundle:
        expected = {name.rstrip('/') for name in bundle.namelist()}
    # Archives may leave out the entries of folders that hold something.
    expected |= {parent for name in expected for parent in parents(name)}
    present = set()
    for root, folders, files in os.walk(folder):
        present |= {os.path.relpath(os.path.join(root, name), folder) for name in folders + files}
    for name in sorted(expected ^ present):
        yield f'{"Missing" if name in expected else "Hidden"} archive entry: {name}'


def parents(name):
    while name := posixpath.dirname(name):
        yield name


if __name__ == '__main__':
    found = list(problems(sys.argv[1]))
    if len(sys.argv) > 2:
        found += differences(sys.argv[1], sys.argv[2])
    if found:
        raise SystemExit('\n'.join(found))
