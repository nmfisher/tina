#!/usr/bin/env python3
"""A deterministic .tar.gz for the embedder bundle.

Sorted entries, uid/gid 0, one fixed mtime, no gzip timestamp: two builds of
the same tag produce the same bytes. The same bytes on Linux and macOS,
because this is the same Python on both — bsdtar (macOS) lacks GNU tar's
--sort/--mtime/--uid/--gid, and the macOS CI job only found that out after
the whole SDK build.

usage: deterministic_tar.py <output.tar.gz> <mtime-epoch> <root-name>
       (run from the directory that contains <root-name>)
"""
import gzip
import os
import sys
import tarfile


def entries(root):
    """Every directory and regular file under root, in sorted path order."""
    found = [root]
    for directory, subdirs, files in os.walk(root):
        subdirs.sort()
        for name in sorted(subdirs + files):
            found.append(os.path.join(directory, name))
    return sorted(found)


def main(argv):
    if len(argv) != 4:
        sys.stderr.write(__doc__)
        return 2
    output, mtime, root = argv[1], int(argv[2]), argv[3]
    with open(output, "wb") as raw:
        # mtime=0 and no embedded file name: the gzip header carries nothing
        # that varies between runs.
        with gzip.GzipFile(filename="", mode="wb", fileobj=raw, compresslevel=9, mtime=0) as gz:
            with tarfile.open(fileobj=gz, mode="w", format=tarfile.GNU_FORMAT) as tar:
                for path in entries(root):
                    if os.path.islink(path):
                        raise SystemExit(f"deterministic_tar: refusing symlink {path}")
                    info = tar.gettarinfo(path)
                    info.uid = info.gid = 0
                    info.uname = info.gname = ""
                    info.mtime = mtime
                    if info.isdir():
                        tar.addfile(info)
                    else:
                        with open(path, "rb") as source:
                            tar.addfile(info, source)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
