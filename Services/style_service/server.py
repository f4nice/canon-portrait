"""Bounded, authenticated HTTP access to actual upstream photo engines.

No camera commands, external image URLs, request body logging, or implicit model
downloads. The default CLI is loopback-only; non-loopback binding needs a token.
"""

from __future__ import annotations

import base64
import binascii
import hashlib
import hmac
import io
import json
import os
import threading
import time
from pathlib import Path
from typing import Literal

from fastapi import Body, FastAPI, HTTPException, Request, Response
from fastapi.exceptions import RequestValidationError
from PIL import Image, ImageCms, ImageOps, UnidentifiedImageError
from pydantic import BaseModel, ConfigDict, Field, field_validator

from .prompts import CANDIDATES, PROMPT_REVISION, target_prompt

MAX_IMAGE_BYTES = 8 * 1024 * 1024
MAX_BODY_BYTES = 24 * 1024 * 1024
MAX_PREVIEW_PIXELS = 24_000_000
MAX_EXPORT_BYTES = 128 * 1024 * 1024
MAX_EXPORT_HEADER = 8 * 1024 * 1024
MAX_EXPORT_PIXELS = 128_000_000
Image.MAX_IMAGE_PIXELS = MAX_EXPORT_PIXELS
ENGINE_IDS = ("irodori", "cliptone", "siglip")
REPO_ROOT = Path(__file__).resolve().parents[2]


class ProcessInput(BaseModel):
    model_config = ConfigDict(extra="forbid")
    request_id: str = Field(min_length=1, max_length=80, pattern=r"^[A-Za-z0-9_-]+$")
    image_base64: str = Field(min_length=4, max_length=MAX_IMAGE_BYTES * 4 // 3 + 8)
    reference_base64: str | None = Field(default=None, max_length=MAX_IMAGE_BYTES * 4 // 3 + 8)
    engines: list[Literal["irodori", "cliptone", "siglip"]] = Field(default_factory=lambda: list(ENGINE_IDS), min_length=1, max_length=3)
    preset: Literal["optimized", "natural", "warm", "clean", "moody"] = "natural"
    instruction: str = Field(default="", max_length=600)
    english_prompt: str = Field(default="", max_length=240)
    strength: float = Field(default=0.7, ge=0, le=1, allow_inf_nan=False)

    @field_validator("instruction", "english_prompt")
    @classmethod
    def valid_unicode(cls, value: str) -> str:
        try:
            value.encode("utf-8", errors="strict")
        except UnicodeEncodeError as exc:
            raise ValueError("Text contains an invalid Unicode sequence.") from exc
        return value


class ExportPlan(BaseModel):
    model_config = ConfigDict(extra="forbid")
    engine: Literal["cliptone", "irodori"]
    preset: Literal["optimized", "natural", "warm", "clean", "moody"]
    instruction: str = Field(max_length=600)
    preview: str = Field(min_length=4, max_length=MAX_EXPORT_HEADER)
    strength: float = Field(ge=0, le=1, allow_inf_nan=False)


def decode_image(encoded: str) -> tuple[Image.Image, str]:
    try:
        data = base64.b64decode(encoded, validate=True)
        if not data or len(data) > MAX_IMAGE_BYTES:
            raise ValueError("图片需小于 8 MiB。")
        digest = hashlib.sha256(data).hexdigest()
        with Image.open(io.BytesIO(data)) as opened:
            if opened.width * opened.height > min(MAX_PREVIEW_PIXELS, Image.MAX_IMAGE_PIXELS):
                raise ValueError("图片像素过大，请先发送缩小预览。")
            opened.load()
            image = ImageOps.exif_transpose(opened)
            profile = opened.info.get("icc_profile")
            if profile:
                image = ImageCms.profileToProfile(image, ImageCms.ImageCmsProfile(io.BytesIO(profile)), ImageCms.createProfile("sRGB"), outputMode="RGB")
            else:
                image = image.convert("RGB")
            image.thumbnail((2000, 2000), Image.Resampling.LANCZOS)
            # Only pixel data survives. Personal EXIF, GPS and filenames are discarded.
            clean = Image.frombytes("RGB", image.size, image.tobytes())
            return clean, digest
    except (ValueError, binascii.Error, UnidentifiedImageError, OSError, ImageCms.PyCMSError, Image.DecompressionBombError) as exc:
        raise HTTPException(422, "图片无效、过大或色彩配置无法读取。") from exc


def encode_image(image: Image.Image) -> str:
    output = io.BytesIO()
    clean = Image.frombytes("RGB", image.size, image.convert("RGB").tobytes())
    clean.save(output, format="JPEG", quality=92)
    return base64.b64encode(output.getvalue()).decode("ascii")


def load_token() -> str:
    token_file = os.environ.get("STYLE_API_TOKEN_FILE", "")
    if token_file:
        value = Path(token_file).read_text(encoding="utf-8").strip()
    else:
        value = os.environ.get("STYLE_API_TOKEN", "").strip()
    if value and len(value) < 32:
        raise RuntimeError("Service token must contain at least 32 characters.")
    return value


def build_engines() -> dict:
    from .engines.irodori import IrodoriEngine
    from .engines.cliptone import CLIPtoneEngine
    from .engines.siglip import SigLIPEngine
    return {"irodori": IrodoriEngine(), "cliptone": CLIPtoneEngine(), "siglip": SigLIPEngine()}


def create_app(engines: dict | None = None, token: str | None = None) -> FastAPI:
    app = FastAPI(title="易摄影风格服务", version="0.2.0", docs_url=None, redoc_url=None, openapi_url=None)
    access_token = load_token() if token is None else token
    bearer_tokens = [access_token] if access_token else []
    phone_path = os.environ.get("STYLE_PHONE_TOKEN_FILE") if token is None else None
    if phone_path:
        phone_token = Path(phone_path).read_text(encoding="utf-8").strip()
        if not access_token or len(phone_token) < 32:
            raise RuntimeError("Both server and phone credentials must be configured.")
        bearer_tokens.append(phone_token)
    registry = engines if engines is not None else build_engines()
    inference_lock = threading.Lock()
    export_upload = threading.Lock()

    @app.exception_handler(RequestValidationError)
    async def validation_error(request: Request, error: RequestValidationError):
        from starlette.responses import JSONResponse
        # Never echo image bytes, private descriptions, tokens or invalid NaN inputs.
        return JSONResponse({"detail": "请求格式无效，请检查图片、文本长度和处理强度。"}, status_code=422)

    @app.middleware("http")
    async def limits_and_auth(request: Request, call_next):
        from starlette.responses import JSONResponse
        if request.method not in {"GET", "POST"}:
            return JSONResponse({"detail": "Method not allowed"}, status_code=405)
        try:
            length = int(request.headers.get("content-length", "0"))
        except ValueError:
            return JSONResponse({"detail": "Invalid Content-Length"}, status_code=400)
        is_export = request.url.path == "/v1/export" and request.method == "POST"
        limit = MAX_EXPORT_BYTES + MAX_EXPORT_HEADER + 4 if is_export else MAX_BODY_BYTES
        if length < 0 or length > limit:
            return JSONResponse({"detail": "Request too large"}, status_code=413)
        if bearer_tokens:
            supplied = request.headers.get("authorization", "")
            if not any(hmac.compare_digest(supplied.encode("utf-8"), ("Bearer " + value).encode("utf-8")) for value in bearer_tokens):
                return JSONResponse({"detail": "需要有效的服务访问令牌。"}, status_code=401)
        elif request.client and request.client.host not in {"127.0.0.1", "::1", "testclient"}:
            return JSONResponse({"detail": "非本机访问需要配置服务令牌。"}, status_code=403)
        if is_export and not export_upload.acquire(blocking=False):
            return JSONResponse({"detail": "已有全尺寸导出正在进行。"}, status_code=429)
        try:
            # Streaming/chunked clients cannot evade the body limit.
            consumed = 0
            chunks = []
            async for chunk in request.stream():
                consumed += len(chunk)
                if consumed > limit:
                    return JSONResponse({"detail": "Request too large"}, status_code=413)
                chunks.append(chunk)
            request._body = b"".join(chunks)
            return await call_next(request)
        finally:
            if is_export:
                export_upload.release()

    @app.get("/health")
    def health():
        return {"service": "yi-photography-style", "version": "0.2.0", "protocol": 1}

    @app.get("/v1/capabilities")
    def capabilities():
        items = []
        with inference_lock:
            for name, engine in registry.items():
                try:
                    state = engine.status()
                    available = bool(state.get("available", False))
                    items.append({"id": name, "available": available,
                                  "revision": state.get("revision", ""),
                                  "implementation": state.get("implementation", ""),
                                  "reason": "已就绪" if available else "引擎尚未就绪；请在服务器核对源码、权重和运行环境。"})
                except Exception:
                    items.append({"id": name, "available": False, "reason": "引擎初始化失败；请查看服务器本地诊断。"})
        return {"service": "yi-photography-style", "protocol": 1, "engines": items, "prompt_set_revision": PROMPT_REVISION}

    @app.post("/v1/process")
    def process(body: ProcessInput):
        results = []
        # One request uses the model set at a time, preventing uncontrolled GPU/RAM growth.
        if not inference_lock.acquire(blocking=False):
            raise HTTPException(429, "模型正在处理另一张照片，请稍后重试。")
        try:
            image, digest = decode_image(body.image_base64)
            reference = decode_image(body.reference_base64)[0] if body.reference_base64 else None
            try:
                english, prompt_notes = target_prompt(body.preset, body.english_prompt)
            except ValueError as exc:
                raise HTTPException(422, str(exc)) from exc
            for name in dict.fromkeys(body.engines):
                engine = registry[name]
                started = time.monotonic()
                result = {"engine": name, "status": "unavailable", "notes": [], "operations": [], "rankings": [], "metadata": {}}
                try:
                    state = engine.status()
                    result["revision"] = state.get("revision", "")
                    if not state.get("available", False):
                        result["notes"] = ["引擎尚未就绪；请在服务器核对源码、权重和运行环境。"]
                    elif name == "siglip":
                        output = engine.analyze(image, CANDIDATES)
                        json.dumps(output, allow_nan=False, ensure_ascii=False).encode("utf-8")
                        result.update(output)
                        result["status"] = "ready"
                    else:
                        output = engine.render(image.copy(), prompt=body.instruction if name == "irodori" else english, preset=body.preset, reference=reference, strength=body.strength)
                        rendered = output.pop("image")
                        encoded = encode_image(rendered)
                        if name == "cliptone":
                            output["notes"] = prompt_notes + output.get("notes", [])
                            output["metadata"]["actual_english_prompt"] = english
                        json.dumps(output, allow_nan=False, ensure_ascii=False).encode("utf-8")
                        result.update(output)
                        result["image_base64"] = encoded
                        result["status"] = "ready"
                except Exception:
                    # Do not return local paths, user account names, secrets or full traces.
                    result = {"engine": name, "status": "failed", "operations": [], "rankings": [], "metadata": {},
                              "notes": ["本次引擎处理失败，已保留原片；没有用本地预设冒充模型结果。"]}
                result["elapsed_ms"] = round((time.monotonic() - started) * 1000)
                results.append(result)
        finally:
            inference_lock.release()
        return {"request_id": body.request_id, "image_sha256": digest, "prompt_set_revision": PROMPT_REVISION, "results": results,
                "notes": ["结果为预览，不改变原片或相机设置。", "SigLIP 只对固定候选英文描述排序，分数不是摄影风格准确率。"]}

    @app.post("/v1/export")
    def export(body: bytes = Body(media_type="application/octet-stream")):
        # Four big-endian bytes delimit the JSON look/conditioning preview; the
        # rest is a single full-size, upright, sRGB JPEG generated by the phone.
        n = int.from_bytes(body[:4], "big")
        if not 1 <= n <= MAX_EXPORT_HEADER or not 0 < len(body) - 4 - n <= MAX_EXPORT_BYTES:
            raise HTTPException(422, "无效的导出输入。")
        if not inference_lock.acquire(blocking=False):
            raise HTTPException(429, "服务器忙，请重试导出。")
        try:
            try:
                plan = ExportPlan.model_validate_json(body[4:4+n])
                proxy, _ = decode_image(plan.preview)
                english, _ = target_prompt(plan.preset, "")
                with Image.open(io.BytesIO(body[4+n:])) as opened:
                    if opened.format != "JPEG" or opened.width * opened.height > MAX_EXPORT_PIXELS:
                        raise ValueError("invalid source")
                    if opened.getexif().get(274, 1) != 1 or opened.mode != "RGB":
                        raise ValueError("expected upright sRGB JPEG")
                    opened.load()
                    size = opened.size
                    result = registry[plan.engine].render(proxy,
                        prompt=english if plan.engine == "cliptone" else plan.instruction,
                        preset=plan.preset, strength=plan.strength, full_image=opened)["image"]
                if result.size != size:
                    raise RuntimeError("export dimension mismatch")
                out = io.BytesIO()
                result.save(out, format="JPEG", quality=96, subsampling=0)
                return Response(out.getvalue(), media_type="image/jpeg", headers={"Cache-Control": "no-store"})
            except (ValueError, OSError, Image.DecompressionBombError) as exc:
                raise HTTPException(422, "无法读取全尺寸照片或导出设置。") from exc
            except HTTPException:
                raise
            except Exception as exc:
                raise HTTPException(503, "所选风格暂时无法全尺寸导出。") from exc
        finally:
            inference_lock.release()

    return app


def main():
    import uvicorn
    host = os.environ.get("STYLE_LISTEN_HOST", "127.0.0.1")
    token = load_token()
    if host not in {"127.0.0.1", "::1", "localhost"} and not token:
        raise SystemExit("Non-loopback binding requires STYLE_API_TOKEN_FILE or STYLE_API_TOKEN.")
    uvicorn.run(create_app(), host=host, port=int(os.environ.get("STYLE_PORT", "8766")), access_log=False)


if __name__ == "__main__":
    main()
