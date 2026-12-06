"""Explicit public-artifact preparation for the private CLIPtone prototype.

No account, browser cookies, private photos or runtime request handler is used.
Run with --download to fetch missing artifacts; otherwise verify local artifacts.
"""
from __future__ import annotations

import argparse
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import urllib.request
import uuid

REVISION = "128a4ef5032df9b7ad81eb4411f7ca874caba76a"
ADAINT_REVISION = "5678851339dff90becb09c3dec41e7214207ccbc"
RN50_SHA256 = "afeb0e10f9e5a86da6080e35cf09123aca3b358a0c3e3b6c78a7b63bc04b6762"
# These two fingerprints were observed from official public downloads on
# 2026-12-06. They are reproducibility pins, not independent author signatures.
OBSERVED_SHA256 = {
    "AiLUT-FiveK-sRGB.pth": "bca51f280f148b1edaa71a863e6f57a78668162e2cc35fcd93b5a8c1ed81eacf",
    "RN50.pt": RN50_SHA256,
    "pretrained.pth": "371cac331196434613f5c2472bd0583a4b97fe92ddf0ae5afeaca9eb731ef1d1",
}
DRIVE_ID = "171NTXGgme8AmSJJyy1F4hEE3OnRBQuql"
REPO = Path(__file__).resolve().parents[3]
ARTIFACTS = {
    "AiLUT-FiveK-sRGB.pth": f"https://raw.githubusercontent.com/ImCharlesY/AdaInt/{ADAINT_REVISION}/pretrained/AiLUT-FiveK-sRGB.pth",
    "RN50.pt": f"https://openaipublic.azureedge.net/clip/models/{RN50_SHA256}/RN50.pt",
    "pretrained.pth": f"https://drive.google.com/file/d/{DRIVE_ID}/view",
}


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def check_binary(path: Path) -> None:
    size = path.stat().st_size
    with path.open("rb") as stream:
        head = stream.read(128).lstrip().lower()
    if size < 1024 or size > 800 * 1024 * 1024 or head.startswith((b"<!doctype", b"<html")):
        raise RuntimeError("download is not a bounded model checkpoint")


def download(filename: str, destination: Path) -> None:
    temporary = destination.with_name("." + destination.name + ".part-" + uuid.uuid4().hex)
    try:
        if filename == "pretrained.pth":
            try:
                import gdown
            except ImportError as exc:
                raise RuntimeError("public Drive download needs gdown; install it in the dedicated environment") from exc
            # Explicitly disable saved cookies; only the public shared file is requested.
            result = gdown.download(id=DRIVE_ID, output=str(temporary), quiet=True, use_cookies=False, resume=False)
            if result is None:
                raise RuntimeError("official public Drive text-adaptor download did not complete")
        else:
            request = urllib.request.Request(ARTIFACTS[filename], headers={"User-Agent": "YiPhotography-CLIPtone-Preparation/1"})
            with urllib.request.urlopen(request, timeout=30) as source, temporary.open("xb") as target:
                total = 0
                for chunk in iter(lambda: source.read(1024 * 1024), b""):
                    total += len(chunk)
                    if total > 800 * 1024 * 1024:
                        raise RuntimeError("model download exceeds the bounded size")
                    target.write(chunk)
        check_binary(temporary)
        if sha256(temporary) != OBSERVED_SHA256[filename]:
            raise RuntimeError(f"official download fingerprint mismatch: {filename}")
        temporary.replace(destination)
    finally:
        temporary.unlink(missing_ok=True)


def prepare(root: Path, model_root: Path, allow_download: bool) -> dict:
    if not root.exists():
        if not allow_download:
            raise RuntimeError("pinned source is missing; run with --download")
        root.parent.mkdir(parents=True, exist_ok=True)
        subprocess.run(["git", "clone", "--filter=blob:none", "--no-checkout", "https://github.com/hmin970922/CLIPtone.git", str(root)], check=True)
        subprocess.run(["git", "-C", str(root), "checkout", "--detach", REVISION], check=True)
    actual = subprocess.run(["git", "-C", str(root), "rev-parse", "HEAD"], check=True,
                            capture_output=True, text=True, timeout=10).stdout.strip()
    if actual != REVISION:
        raise RuntimeError("existing checkout has another revision; it was not changed")
    clean = subprocess.run(["git", "-C", str(root), "diff", "--exit-code", "HEAD", "--", "ailutmodel.py", "adaptation.py"],
                           capture_output=True, timeout=10)
    if clean.returncode != 0:
        raise RuntimeError("pinned neural-network sources are modified; they were not changed")
    model_root.mkdir(parents=True, exist_ok=True)
    previous_path = model_root / "manifest.json"
    previous = json.loads(previous_path.read_text(encoding="utf-8")) if previous_path.exists() else {}
    records = {}
    for filename, source in ARTIFACTS.items():
        destination = model_root / filename
        if not destination.exists():
            if not allow_download:
                raise RuntimeError(f"missing {filename}; run with --download")
            download(filename, destination)
        check_binary(destination)
        digest = sha256(destination)
        if digest != OBSERVED_SHA256[filename]:
            raise RuntimeError(f"local {filename} fingerprint mismatch; existing file was not replaced")
        earlier = previous.get("weights", {}).get(filename, {}).get("sha256")
        if earlier and earlier != digest:
            raise RuntimeError(f"local {filename} differs from its recorded hash; existing file was not replaced")
        records[filename] = {"sha256": digest, "size_bytes": destination.stat().st_size, "source": source,
                             "official_digest_available": filename == "RN50.pt"}
    manifest = {"schema": "yi-photography-cliptone-artifacts/v1", "source_revision": REVISION,
                "adaint_revision": ADAINT_REVISION,
                "source_sha256": {name: hashlib.sha256((root / name).read_bytes().replace(b"\r\n", b"\n")).hexdigest()
                                  for name in ("ailutmodel.py", "adaptation.py")},
                "weights": records, "prepared_at": datetime.now(timezone.utc).isoformat(),
                "license_review": "private_prototype; CLIPtone text-adaptor authorization not established"}
    temporary = previous_path.with_name(".manifest-" + uuid.uuid4().hex + ".json")
    try:
        temporary.write_text(json.dumps(manifest, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
        temporary.replace(previous_path)
    finally:
        temporary.unlink(missing_ok=True)
    return manifest


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--download", action="store_true", help="explicitly permit official public source/weight downloads")
    parser.add_argument("--root", type=Path, default=Path(os.environ.get("CLIPTONE_ROOT", REPO / ".runtime/vendor/cliptone")))
    parser.add_argument("--model-root", type=Path, default=Path(os.environ.get("CLIPTONE_MODEL_ROOT", REPO / ".runtime/models/cliptone")))
    args = parser.parse_args()
    try:
        manifest = prepare(args.root.resolve(), args.model_root.resolve(), args.download)
    except Exception as exc:
        print(json.dumps({"engine": "cliptone", "status": "PREPARATION_FAILED", "error": type(exc).__name__, "reason": str(exc)[:500]}))
        return 1
    print(json.dumps({"engine": "cliptone", "status": "ARTIFACTS_VERIFIED", "revision": REVISION,
                      "weights": {name: {key: row[key] for key in ("size_bytes", "sha256")} for name, row in manifest["weights"].items()}}))
    return 0


if __name__ == "__main__":
    sys.exit(main())
