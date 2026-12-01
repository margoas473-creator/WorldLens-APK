"""Verify the reconstructed Flutter source exactly, before compilation."""
import hashlib
import json
import pathlib
import sys

root = pathlib.Path(sys.argv[1]).resolve()
manifest = json.loads(pathlib.Path(sys.argv[2]).read_text(encoding="utf-8"))
actual = {path.relative_to(root).as_posix() for path in (root / "mobile").rglob("*") if path.is_file()}
if actual != set(manifest):
    raise SystemExit(f"Mobile file inventory mismatch: missing={sorted(set(manifest)-actual)} extra={sorted(actual-set(manifest))}")
for name, expected in manifest.items():
    if hashlib.sha256((root / name).read_bytes()).hexdigest() != expected:
        raise SystemExit(f"Source checksum mismatch: {name}")
print(f"Verified all {len(manifest)} corrected mobile source files.")
