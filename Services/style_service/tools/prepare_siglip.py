"""Explicitly fetch and verify one official SigLIP snapshot; never downloads .bin."""

from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import sys
import time
import urllib.error
import urllib.request

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from engines.siglip import (  # noqa: E402
    MANIFEST_NAME, MODEL_ID, MODEL_REVISION, MODEL_SHA256, REQUIRED_FILES,
    default_model_root, sha256_file, verify_local_model,
)

ORIGIN = "https://huggingface.co"
USER_AGENT = "YiPhotography-SigLIP-Preparation/1"


def _open(url: str, **headers: str):
    request = urllib.request.Request(url, headers={"User-Agent": USER_AGENT, **headers})
    return urllib.request.urlopen(request, timeout=90)


def _verified(path: Path, record: dict) -> bool:
    if not path.is_file() or path.stat().st_size != record["size"]:
        return False
    if record.get("lfs"):
        return sha256_file(path) == record["lfs"]["sha256"]
    digest = hashlib.sha1(f"blob {record['size']}\0".encode())
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest() == record["blobId"]


def prepare(model_root: Path) -> dict:
    with _open(f"{ORIGIN}/api/models/{MODEL_ID}/revision/{MODEL_REVISION}?blobs=true") as response:
        metadata = json.load(response)
    if metadata.get("sha") != MODEL_REVISION or metadata.get("cardData", {}).get("license") != "apache-2.0":
        raise RuntimeError("官方模型 revision 或许可元数据与预期不符，已停止。")
    siblings = {item["rfilename"]: item for item in metadata["siblings"]}
    if any(name not in siblings for name in REQUIRED_FILES):
        raise RuntimeError("官方模型快照缺少约定文件，已停止。")
    if siblings["model.safetensors"].get("lfs", {}).get("sha256") != MODEL_SHA256:
        raise RuntimeError("官方 safetensors 校验值与约定 checkpoint 不符，已停止。")
    model_root.mkdir(parents=True, exist_ok=True)
    files: dict[str, dict] = {}
    for name in REQUIRED_FILES:
        record = siblings[name]
        path = model_root / name
        partial = model_root / (name + ".part")
        if not _verified(path, record):
            for attempt in range(3):
                if partial.is_file() and partial.stat().st_size >= record["size"]:
                    if _verified(partial, record):
                        os.replace(partial, path)
                        break
                    partial.unlink()
                offset = partial.stat().st_size if partial.is_file() else 0
                headers = {"Range": f"bytes={offset}-"} if offset else {}
                try:
                    with _open(f"{ORIGIN}/{MODEL_ID}/resolve/{MODEL_REVISION}/{name}", **headers) as response:
                        resumed = offset > 0 and response.status == 206
                        if resumed:
                            expected = f"bytes {offset}-"
                            if not response.headers.get("Content-Range", "").startswith(expected):
                                raise RuntimeError("下载续传范围不符，已停止。")
                        count = offset if resumed else 0
                        next_progress = count + 64 * 1024 * 1024
                        with partial.open("ab" if resumed else "wb") as stream:
                            while chunk := response.read(1024 * 1024):
                                count += len(chunk)
                                if count > record["size"]:
                                    raise RuntimeError("下载文件超过官方声明大小，已停止。")
                                stream.write(chunk)
                                if count >= next_progress:
                                    print(f"{name}: {count}/{record['size']} bytes", flush=True)
                                    next_progress = count + 64 * 1024 * 1024
                    if not _verified(partial, record):
                        partial.unlink(missing_ok=True)
                        raise RuntimeError("下载文件校验失败，未启用。")
                    os.replace(partial, path)
                    break
                except (OSError, urllib.error.URLError):
                    if attempt == 2:
                        raise RuntimeError(f"{name} 下载失败；保留部分文件供显式重试，不输出重定向地址。") from None
                    time.sleep(attempt + 1)
            if not _verified(path, record):
                raise RuntimeError(f"{name} 未完成下载或校验。")
        files[name] = {"size": path.stat().st_size, "sha256": sha256_file(path)}
        print(f"verified {name}: {files[name]['size']} bytes", flush=True)
    manifest = {
        "schema": "yi-photography-siglip-snapshot/v1", "model_id": MODEL_ID,
        "revision": MODEL_REVISION, "license": "apache-2.0", "files": files,
        "source": f"{ORIGIN}/{MODEL_ID}/tree/{MODEL_REVISION}",
    }
    pending = model_root / (MANIFEST_NAME + ".part")
    pending.write_text(json.dumps(manifest, indent=2, ensure_ascii=True) + "\n", encoding="utf-8")
    os.replace(pending, model_root / MANIFEST_NAME)
    verify_local_model(model_root)
    return manifest


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--model-root", type=Path,
                        default=Path(os.environ.get("SIGLIP_MODEL_ROOT", str(default_model_root()))))
    parser.add_argument("--verify-only", action="store_true", help="Only verify local files; no network")
    args = parser.parse_args()
    try:
        manifest = verify_local_model(args.model_root) if args.verify_only else prepare(args.model_root)
        print(json.dumps({"available": True, "model": manifest["model_id"], "revision": manifest["revision"],
                          "bytes": sum(record["size"] for record in manifest["files"].values())}))
        return 0
    except Exception as error:
        # Do not print urllib exceptions: redirects can contain temporary signed URLs.
        message = str(error) if isinstance(error, (RuntimeError, ValueError)) else type(error).__name__
        print(json.dumps({"available": False, "reason": message}, ensure_ascii=True), file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
