#!/usr/bin/env python3
"""Downloads what metrics/update.sh reads of this run's artifacts: ami-<image> and smoke-test-<image>.

Usage: metrics/download.py <directory>      writes <directory>/<artifact>/<file>, for each image of images.json
Env:   GITHUB_REPOSITORY, GITHUB_RUN_ID, GH_TOKEN (actions: read)

The artifacts are untrusted data. One that is missing, too large or no zip file costs only its own image: record.sh
leaves that one out.
"""
import json
import os
import sys
import tempfile
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path[:0] = [str(ROOT / "metrics"), str(ROOT / "publish")]
import changes  # noqa: E402
import release  # noqa: E402

FILES = {"ami": ["ami.json", "manifest.json"], "smoke-test": ["smoke-test.json"]}


def main():
    repo, run, out = os.environ["GITHUB_REPOSITORY"], os.environ["GITHUB_RUN_ID"], Path(sys.argv[1])
    for image in json.loads(Path(os.environ.get("IMAGES") or ROOT / "images.json").read_text()):
        for kind, files in FILES.items():
            name = f"{kind}-{changes.image_of(image)}"
            (out / name).mkdir(parents=True, exist_ok=True)
            try:
                with tempfile.NamedTemporaryFile() as archive:
                    release.download_artifact(repo, run, name, changes.MAX_BYTES, archive.name)
                    with zipfile.ZipFile(archive.name) as z:
                        for file in files:
                            if z.getinfo(file).file_size > changes.MAX_BYTES:
                                raise changes.Invalid(f"{file} is too large")
                            (out / name / file).write_bytes(z.read(file))
            except Exception as e:   # whatever it is, the other images still go on
                changes.warn(f"No measurements from {name}", release.problem(e))


if __name__ == "__main__":
    main()
