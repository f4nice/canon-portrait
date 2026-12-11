"""Explicitly prepare all three engines, or verify their local assets offline."""
from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys

REPO_ROOT = Path(__file__).resolve().parents[3]
IRODORI_REVISION = "cd35ad2bb4d79df0c9cff05f0aeabe6a9b127c39"
IRODORI_HASHES = {
    "photostyle/pipeline.py": "3cd5a27fcc3e74d388e82a07219fe7aad6c89a077d49fb45b345ad78563a58bf",
    "LICENSE": "ba01daede64493816ff8e44698f0a8d6b065ab1c9c579974d28918d5ae3f80dd",
}


def verify_irodori(root: Path) -> dict:
    for name, expected in IRODORI_HASHES.items():
        actual = hashlib.sha256((root / name).read_bytes().replace(b"\r\n", b"\n")).hexdigest()
        if actual != expected:
            raise ValueError(f"Irodori pinned {name} hash mismatch")
    return {"revision": IRODORI_REVISION, "license": "MIT", "learned_weights": False}


def prepare_irodori(root: Path) -> dict:
    if root.exists():
        # Preserve any existing checkout; never reset, clean or overwrite it.
        return verify_irodori(root)
    root.parent.mkdir(parents=True, exist_ok=True)
    subprocess.run(["git", "clone", "--filter=blob:none", "--no-checkout",
                    "https://github.com/kyleyhw/image_editing.git", str(root)], check=True)
    subprocess.run(["git", "-C", str(root), "sparse-checkout", "set", "--no-cone",
                    "/photostyle/pipeline.py", "/LICENSE"], check=True)
    subprocess.run(["git", "-C", str(root), "checkout", "--detach", IRODORI_REVISION], check=True)
    return verify_irodori(root)


def verify_cliptone(root: Path, model_root: Path) -> dict:
    from Services.style_service.engines.cliptone import REVISION, _SOURCE_SHA256, _WEIGHT_SHA256, _sha256

    manifest = json.loads((model_root / "manifest.json").read_text(encoding="utf-8"))
    if not isinstance(manifest, dict) or manifest.get("source_revision") != REVISION:
        raise ValueError("CLIPtone manifest revision mismatch")
    sources, weights = manifest.get("source_sha256"), manifest.get("weights")
    if not isinstance(sources, dict) or not isinstance(weights, dict):
        raise ValueError("CLIPtone manifest is incomplete")
    for name, expected in _SOURCE_SHA256.items():
        digest = hashlib.sha256((root / name).read_bytes().replace(b"\r\n", b"\n")).hexdigest()
        if digest != expected or sources.get(name) != expected:
            raise ValueError(f"CLIPtone source fingerprint mismatch: {name}")
    total = 0
    for name, expected in _WEIGHT_SHA256.items():
        record = weights.get(name)
        path = model_root / name
        if not isinstance(record, dict) or record.get("sha256") != expected or _sha256(path) != expected:
            raise ValueError(f"CLIPtone checkpoint fingerprint mismatch: {name}")
        total += path.stat().st_size
    return {"revision": REVISION, "bytes": total, "license_review": "private prototype; text-adaptor authorization unresolved"}


def run(*, verify_only: bool) -> dict:
    # No Git process, downloader, model load or network API is used by this mode.
    if verify_only:
        os.environ["HF_HUB_OFFLINE"] = "1"
        os.environ["TRANSFORMERS_OFFLINE"] = "1"
    irodori = Path(os.environ.get("IRODORI_ROOT", REPO_ROOT / ".runtime/vendor/irodori")).resolve()
    cliptone = Path(os.environ.get("CLIPTONE_ROOT", REPO_ROOT / ".runtime/vendor/cliptone")).resolve()
    cliptone_models = Path(os.environ.get("CLIPTONE_MODEL_ROOT", REPO_ROOT / ".runtime/models/cliptone")).resolve()
    siglip_models = Path(os.environ.get("SIGLIP_MODEL_ROOT", REPO_ROOT / ".runtime/models/siglip")).resolve()
    results = []
    for name in ("irodori", "cliptone", "siglip"):
        try:
            if name == "irodori":
                result = verify_irodori(irodori) if verify_only else prepare_irodori(irodori)
            elif name == "cliptone":
                if not verify_only:
                    from Services.style_service.tools.prepare_cliptone import prepare
                    prepare(cliptone, cliptone_models, True)
                result = verify_cliptone(cliptone, cliptone_models)
            else:
                from Services.style_service.engines.siglip import verify_local_model
                if not verify_only:
                    from Services.style_service.tools.prepare_siglip import prepare
                    prepare(siglip_models)
                manifest = verify_local_model(siglip_models)
                result = {"revision": manifest["revision"], "license": manifest["license"],
                          "bytes": sum(record["size"] for record in manifest["files"].values())}
            results.append({"engine": name, "status": "VERIFIED", **result})
        except Exception as error:
            # Download exceptions may contain transient signed URLs. Report the
            # failed engine and controlled error category, never raw exceptions.
            results.append({"engine": name, "status": "FAILED", "error": type(error).__name__,
                            "reason": "local assets missing, inconsistent, or official preparation failed; no fallback enabled"})
    return {"schema": "yi-photography-runtime-preparation/v1", "mode": "offline_verify" if verify_only else "explicit_download",
            "available": all(item["status"] == "VERIFIED" for item in results), "engines": results}


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    action = parser.add_mutually_exclusive_group(required=True)
    action.add_argument("--download", action="store_true", help="explicitly allow official source and model downloads")
    action.add_argument("--verify-only", action="store_true", help="only hash local assets; no network or Git invocation")
    args = parser.parse_args()
    report = run(verify_only=args.verify_only)
    print(json.dumps(report, ensure_ascii=True))
    return 0 if report["available"] else 1


if __name__ == "__main__":
    # Support direct invocation as well as python -m from the repository root.
    sys.path.insert(0, str(REPO_ROOT))
    raise SystemExit(main())
