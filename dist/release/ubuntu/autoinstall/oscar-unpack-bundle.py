#!/usr/bin/env python3
"""Safe two-pass Zip-Slip/symlink-validated OSCAR offline bundle extractor."""
import os
import pathlib
import re
import stat
import sys
import zipfile


def main() -> int:
    if len(sys.argv) != 3:
        sys.stderr.write("Usage: oscar-unpack-bundle.py <archive.zip> <dest_dir>\n")
        return 2

    archive_path = pathlib.Path(sys.argv[1]).resolve()
    dst_root = pathlib.Path(sys.argv[2]).resolve()
    drive_re = re.compile(r"^[A-Za-z]:")

    if not archive_path.is_file():
        raise SystemExit(f"Offline archive not found: {archive_path}")

    dst_root.mkdir(parents=True, exist_ok=True)

    with zipfile.ZipFile(archive_path, "r") as zf:
        infos = zf.infolist()
        if not infos or len(infos) > 100000:
            raise SystemExit(f"Rejected offline bundle with invalid entry count: {len(infos)}")

        # Pass 1: validate every member before writing a single byte
        for info in infos:
            raw = info.filename
            if not raw or "\x00" in raw or "\\" in raw or raw.startswith("/") or drive_re.match(raw):
                raise SystemExit(f"Rejected unsafe archive entry path: {raw!r}")
            parts = [p for p in raw.split("/") if p != ""]
            if not parts or any(p in (".", "..") for p in parts):
                raise SystemExit(f"Rejected Zip-Slip traversal entry: {raw!r}")
            unix_mode = info.external_attr >> 16
            ftype = stat.S_IFMT(unix_mode)
            if ftype and ftype not in (stat.S_IFREG, stat.S_IFDIR):
                raise SystemExit(f"Rejected symlink or special file entry: {raw!r}")
            target = (dst_root / pathlib.PurePosixPath(*parts)).resolve()
            if dst_root not in target.parents and target != dst_root:
                raise SystemExit(f"Rejected Zip-Slip traversal entry: {raw!r}")

        # Pass 2: stream extraction with mode restoration
        for info in infos:
            parts = [p for p in info.filename.split("/") if p != ""]
            target = dst_root.joinpath(*parts)
            if info.is_dir():
                target.mkdir(parents=True, exist_ok=True)
                continue
            target.parent.mkdir(parents=True, exist_ok=True)
            if target.is_symlink():
                raise SystemExit(f"Refused pre-existing symlink during extraction: {target}")
            with zf.open(info, "r") as src_fh, open(target, "wb") as dst_fh:
                while True:
                    chunk = src_fh.read(1024 * 1024)
                    if not chunk:
                        break
                    dst_fh.write(chunk)
            unix_mode = info.external_attr >> 16
            if unix_mode:
                mode = stat.S_IMODE(unix_mode) & 0o777
                if str(target).endswith(".sh"):
                    mode |= 0o755
                os.chmod(target, mode)
            elif str(target).endswith(".sh"):
                os.chmod(target, 0o755)

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
