"""HTTP boundary tests with injected engines; opt-in synthetic real-model integration."""

from __future__ import annotations

import base64
from concurrent.futures import ThreadPoolExecutor
import hashlib
import io
import json
import math
import os
import socket
import threading
import time
import unittest
from unittest.mock import patch
import warnings

from fastapi.testclient import TestClient
from PIL import Image, ImageCms

from Services.style_service import server

TOKEN = "unit-test-only-" + "x" * 40
AUTH = {"Authorization": "Bearer " + TOKEN}
PRIVATE_DIAGNOSTIC = "PRIVATE_DIAGNOSTIC_SENTINEL_C_USERS_ACCOUNT"


def image_bytes(image=None, *, format="PNG", **options):
    stream = io.BytesIO()
    (image or Image.new("RGB", (24, 16), (120, 80, 60))).save(stream, format=format, **options)
    return stream.getvalue()


def encoded(data):
    return base64.b64encode(data).decode("ascii")


class Engine:
    def __init__(self, name):
        self.name = name
        self.available = True
        self.reason = "not installed"
        self.failure = None
        self.bad_output = None
        self.calls = []
        self.status_failure = None
        self.entered = None
        self.release = None

    def status(self):
        if self.status_failure:
            raise RuntimeError(self.status_failure)
        return {"id": self.name, "available": self.available, "reason": self.reason,
                "revision": "fixture-revision", "implementation": "fixture"}

    def _record(self, image, **kwargs):
        self.calls.append({"pixels": image.tobytes(), "size": image.size, "mode": image.mode,
                           "info": dict(image.info), "exif": dict(image.getexif()), **kwargs})
        if self.entered:
            self.entered.set()
            if not self.release.wait(5):
                raise RuntimeError("test barrier was not released")
        if self.failure:
            raise RuntimeError(self.failure)

    def render(self, image, **kwargs):
        self._record(image, **kwargs)
        if self.bad_output is not None:
            return dict(self.bad_output)
        image.putpixel((0, 0), (255, 0, 0))  # A renderer must receive its own input copy.
        image.info["exif"] = b"private output metadata must be stripped"
        image.info["icc_profile"] = b"private output ICC must not survive"
        return {"image": image, "notes": ["fixture render"], "operations": [], "metadata": {"fixture": True}}

    def analyze(self, image, candidates):
        self._record(image, candidates=candidates)
        if self.bad_output is not None:
            return dict(self.bad_output)
        return {"rankings": [{**candidates[0], "score": -7.125}], "score_kind": "raw_logit",
                "notes": ["fixture ranking"], "metadata": {"fixture": True}}


class ServerBoundaryTests(unittest.TestCase):
    def setUp(self):
        self.engines = {name: Engine(name) for name in server.ENGINE_IDS}
        self.app = server.create_app(engines=self.engines, token=TOKEN)
        self.client = TestClient(self.app, raise_server_exceptions=False)
        self.addCleanup(self.client.close)
        self.source = image_bytes()

    def body(self, **overrides):
        return {"request_id": "test-request", "image_base64": encoded(self.source), **overrides}

    def post(self, **overrides):
        return self.client.post("/v1/process", json=self.body(**overrides), headers=AUTH)

    def assert_no_inference(self):
        self.assertFalse(any(engine.calls for engine in self.engines.values()))

    def test_auth_covers_every_route_and_malformed_authorization_does_not_crash(self):
        for path in ("/health", "/v1/capabilities"):
            self.assertEqual(self.client.get(path).status_code, 401)
            self.assertEqual(self.client.get(path, headers={"Authorization": "Bearer wrong"}).status_code, 401)
            self.assertEqual(self.client.get(path, headers=AUTH).status_code, 200)
        self.assertEqual(self.client.post("/v1/process", json=self.body()).status_code, 401)
        malformed = self.client.get("/health", headers=[(b"authorization", b"Bearer " + b"\xff" * 32)])
        self.assertEqual(malformed.status_code, 401)
        self.assert_no_inference()

    def test_separate_phone_credential(self):
        from pathlib import Path
        from tempfile import TemporaryDirectory
        with TemporaryDirectory() as directory:
            phone = Path(directory) / "phone"
            phone.write_text("P" * 43)
            with patch.dict(os.environ, {"STYLE_PHONE_TOKEN_FILE": str(phone)}), patch.object(server, "load_token", return_value=TOKEN):
                with TestClient(server.create_app(engines=self.engines)) as client:
                    for value in (TOKEN, "P" * 43):
                        self.assertEqual(client.get("/v1/capabilities", headers={"Authorization": "Bearer " + value}).status_code, 200)
                    self.assertEqual(client.get("/v1/capabilities", headers={"Authorization": "Bearer invalid"}).status_code, 401)

    def test_tokenless_access_is_loopback_only_and_cli_refuses_external_bind(self):
        app = server.create_app(engines=self.engines, token="")
        with TestClient(app, client=("203.0.113.8", 5050)) as remote:
            self.assertEqual(remote.get("/health").status_code, 403)
        with TestClient(app, client=("127.0.0.1", 5050)) as local:
            self.assertEqual(local.get("/health").status_code, 200)
        with TestClient(self.app, client=("203.0.113.8", 5050)) as authenticated:
            self.assertEqual(authenticated.get("/health", headers=AUTH).status_code, 200)
        with patch.dict(os.environ, {"STYLE_LISTEN_HOST": "0.0.0.0"}), \
             patch.object(server, "load_token", return_value=""), patch("uvicorn.run") as run:
            with self.assertRaises(SystemExit):
                server.main()
            run.assert_not_called()

    def test_declared_and_chunked_body_limits_precede_json_and_inference(self):
        with patch.object(server, "MAX_BODY_BYTES", 1024):
            response = self.client.post("/v1/process", content=b"x", headers={**AUTH, "Content-Length": "1025"})
            self.assertEqual(response.status_code, 413)
            response = self.client.post("/v1/process", content=iter([b"x" * 700, b"x" * 700]),
                                        headers={**AUTH, "Content-Type": "application/json"})
            self.assertEqual(response.status_code, 413)
        self.assertEqual(self.client.get("/health", headers={**AUTH, "Content-Length": "not-a-number"}).status_code, 400)
        self.assert_no_inference()

    def test_bad_json_fields_images_and_reference_fail_without_engine_calls(self):
        self.assertEqual(self.client.post("/v1/process", content=b"{broken", headers=AUTH).status_code, 422)
        for override in ({"image_base64": "!!!!"}, {"image_base64": encoded(b"not an image")},
                         {"reference_base64": encoded(b"not an image")}, {"strength": 1.01},
                         {"engines": ["unknown"]}, {"image_url": "https://example.invalid/image.jpg"},
                         {"english_prompt": "暖调人像"}, {"request_id": "../invalid"}):
            with self.subTest(override=override):
                self.assertEqual(self.post(**override).status_code, 422)
        with patch.object(server, "MAX_IMAGE_BYTES", len(self.source) - 1):
            self.assertEqual(self.post().status_code, 422)
        self.assert_no_inference()

    def test_invalid_numeric_json_and_missing_fields_do_not_echo_private_request_data(self):
        body = self.body(strength=0.5, instruction=PRIVATE_DIAGNOSTIC)
        for literal in ("NaN", "Infinity", "-Infinity"):
            raw = json.dumps(body).replace('"strength": 0.5', '"strength": ' + literal)
            response = self.client.post("/v1/process", content=raw,
                                        headers={**AUTH, "Content-Type": "application/json"})
            self.assertEqual(response.status_code, 422)
            self.assertNotIn(PRIVATE_DIAGNOSTIC, response.text)
            self.assertNotIn(body["image_base64"], response.text)
        del body["request_id"]
        response = self.client.post("/v1/process", json=body, headers=AUTH)
        self.assertEqual(response.status_code, 422)
        self.assertNotIn(PRIVATE_DIAGNOSTIC, response.text)
        self.assertNotIn(body["image_base64"], response.text)
        self.assert_no_inference()

    def test_pixel_limit_and_decompression_bombs_are_rejected(self):
        with patch.object(Image, "MAX_IMAGE_PIXELS", 100), warnings.catch_warnings():
            warnings.simplefilter("ignore", Image.DecompressionBombWarning)
            for size in ((11, 10), (20, 20)):
                self.assertEqual(self.post(image_base64=encoded(image_bytes(Image.new("RGB", size)))).status_code, 422)
        self.assert_no_inference()

    def test_incompatible_icc_profile_is_a_client_error_not_a_server_crash(self):
        profile = ImageCms.ImageCmsProfile(ImageCms.createProfile("sRGB")).tobytes()
        bad = image_bytes(Image.new("CMYK", (24, 16)), format="JPEG", icc_profile=profile)
        self.assertEqual(self.post(image_base64=encoded(bad)).status_code, 422)
        self.assert_no_inference()

    def test_orientation_srgb_metadata_stripping_and_independent_engine_inputs(self):
        exif = Image.Exif()
        exif[274] = 6
        exif[315] = PRIVATE_DIAGNOSTIC
        exif[37510] = PRIVATE_DIAGNOSTIC.encode()
        profile = ImageCms.ImageCmsProfile(ImageCms.createProfile("sRGB")).tobytes()
        data = image_bytes(Image.new("RGB", (80, 40), (30, 90, 160)), format="JPEG", exif=exif, icc_profile=profile)
        before = hashlib.sha256(data).hexdigest()
        response = self.post(image_base64=encoded(data), reference_base64=encoded(data))
        self.assertEqual(response.status_code, 200)
        payload = response.json()
        self.assertEqual(payload["image_sha256"], before)
        self.assertEqual(hashlib.sha256(data).hexdigest(), before)
        original_pixels = self.engines["irodori"].calls[0]["pixels"]
        for engine in self.engines.values():
            seen = engine.calls[0]
            self.assertEqual(seen["size"], (40, 80))
            self.assertEqual(seen["mode"], "RGB")
            self.assertEqual(seen["info"], {})
            self.assertEqual(seen["exif"], {})
            self.assertEqual(seen["pixels"], original_pixels)
        for result in payload["results"]:
            self.assertEqual(result["status"], "ready")
            if "image_base64" in result:
                returned = base64.b64decode(result["image_base64"])
                self.assertNotIn(PRIVATE_DIAGNOSTIC.encode(), returned)
                with Image.open(io.BytesIO(returned)) as image:
                    self.assertEqual(image.size, (40, 80))
                    self.assertEqual(dict(image.getexif()), {})
                    self.assertNotIn("icc_profile", image.info)
        self.assertNotIn(PRIVATE_DIAGNOSTIC, response.text)

    def test_partial_failure_has_no_fallback_or_exception_details(self):
        self.engines["irodori"].failure = PRIVATE_DIAGNOSTIC
        self.engines["cliptone"].available = False
        response = self.post()
        self.assertEqual(response.status_code, 200)
        results = {result["engine"]: result for result in response.json()["results"]}
        self.assertEqual(results["irodori"]["status"], "failed")
        self.assertEqual(results["cliptone"]["status"], "unavailable")
        self.assertEqual(results["siglip"]["status"], "ready")
        self.assertEqual(results["siglip"]["score_kind"], "raw_logit")
        for name in ("irodori", "cliptone"):
            self.assertNotIn("image_base64", results[name])
            self.assertEqual(results[name]["rankings"], [])
            self.assertEqual(results[name]["operations"], [])
            self.assertEqual(results[name]["metadata"], {})
        self.assertNotIn(PRIVATE_DIAGNOSTIC, response.text)

    def test_failed_output_encoding_does_not_publish_partial_metadata_or_rankings(self):
        self.engines["irodori"].bad_output = {
            "image": object(), "metadata": {"diagnostic": PRIVATE_DIAGNOSTIC},
            "rankings": [{"score": 99.9}], "operations": [{"name": "uncommitted"}], "notes": [],
        }
        response = self.post(engines=["irodori", "siglip"])
        self.assertEqual(response.status_code, 200)
        result = response.json()["results"][0]
        self.assertEqual(result["status"], "failed")
        self.assertEqual(result["metadata"], {})
        self.assertEqual(result["rankings"], [])
        self.assertEqual(result["operations"], [])
        self.assertNotIn("image_base64", result)
        self.assertNotIn(PRIVATE_DIAGNOSTIC, response.text)

    def test_nonfinite_rankings_fail_only_that_engine_and_remain_valid_json(self):
        for bad in (float("nan"), float("inf"), float("-inf")):
            self.engines["siglip"].bad_output = {"rankings": [{"id": "bad", "score": bad}],
                                                "score_kind": "raw_logit", "notes": [], "metadata": {}}
            response = self.post(engines=["irodori", "siglip"])
            self.assertEqual(response.status_code, 200)
            payload = json.loads(response.text, parse_constant=lambda value: self.fail("Non-JSON numeric constant: " + value))
            self.assertEqual([item["status"] for item in payload["results"]], ["ready", "failed"])
            self.assertEqual(payload["results"][1]["rankings"], [])

    def test_escaped_unpaired_unicode_surrogate_cannot_crash_response_encoding(self):
        # Irodori preserves unknown instruction clauses in metadata. A raw JSON
        # escape can reach Python as a lone surrogate even though the wire is ASCII.
        self.engines["irodori"].bad_output = {"image": Image.new("RGB", (24, 16)),
            "notes": [], "operations": [], "metadata": {"unrecognized_clauses": ["\ud800"]}}
        raw = json.dumps(self.body(engines=["irodori"], instruction="\ud800"))
        response = self.client.post("/v1/process", content=raw,
                                    headers={**AUTH, "Content-Type": "application/json"})
        self.assertIn(response.status_code, (200, 422))
        payload = response.json()
        if response.status_code == 200:
            self.assertEqual(payload["results"][0]["status"], "failed")
            self.assertEqual(payload["results"][0]["metadata"], {})

    def test_request_identity_echo_and_input_hash_make_reused_ids_detectable_by_client(self):
        first = self.post(engines=["siglip"], request_id="same-client-id").json()
        other = image_bytes(Image.new("RGB", (24, 16), (0, 0, 220)))
        second = self.post(engines=["siglip"], request_id="same-client-id", image_base64=encoded(other)).json()
        self.assertEqual(first["request_id"], second["request_id"])
        self.assertEqual(first["image_sha256"], hashlib.sha256(self.source).hexdigest())
        self.assertEqual(second["image_sha256"], hashlib.sha256(other).hexdigest())
        self.assertNotEqual(first["image_sha256"], second["image_sha256"])
        self.assertEqual(len(self.engines["siglip"].calls), 2)

    def test_busy_process_is_rejected_before_another_image_is_decoded(self):
        blocked = self.engines["irodori"]
        blocked.entered, blocked.release = threading.Event(), threading.Event()
        with ThreadPoolExecutor(max_workers=1) as pool:
            first = pool.submit(self.post, engines=["irodori"])
            try:
                self.assertTrue(blocked.entered.wait(3), "first request never entered engine")
                with patch.object(server, "decode_image", wraps=server.decode_image) as decode:
                    with TestClient(self.app, raise_server_exceptions=False) as another:
                        second = another.post("/v1/process", json=self.body(engines=["siglip"]), headers=AUTH)
                    self.assertEqual(second.status_code, 429)
                    decode.assert_not_called()
                self.assertEqual(self.engines["siglip"].calls, [])
            finally:
                blocked.release.set()
            self.assertEqual(first.result(timeout=5).status_code, 200)

    def test_capability_initialization_failure_does_not_expose_trace(self):
        self.engines["cliptone"].status_failure = PRIVATE_DIAGNOSTIC
        response = self.client.get("/v1/capabilities", headers=AUTH)
        self.assertEqual(response.status_code, 200)
        cliptone = next(item for item in response.json()["engines"] if item["id"] == "cliptone")
        self.assertFalse(cliptone["available"])
        self.assertNotIn(PRIVATE_DIAGNOSTIC, response.text)

    def test_saved_unavailable_reason_is_not_an_http_diagnostic_channel(self):
        self.engines["cliptone"].available = False
        self.engines["cliptone"].reason = PRIVATE_DIAGNOSTIC
        for response in (self.client.get("/v1/capabilities", headers=AUTH),
                         self.post(engines=["cliptone"])):
            self.assertEqual(response.status_code, 200)
            self.assertNotIn(PRIVATE_DIAGNOSTIC, response.text)
        result = self.post(engines=["cliptone"]).json()["results"][0]
        self.assertEqual(result["status"], "unavailable")
        self.assertNotIn("image_base64", result)


@unittest.skipUnless(os.environ.get("STYLE_SERVER_REAL_TEST") == "1", "Opt-in three-engine local integration")
class RealServerIntegrationTests(unittest.TestCase):
    def test_full_pixel_export_uses_preview_look_and_keeps_detail_across_strips(self):
        import numpy as np
        import torch
        torch.set_num_threads(4)
        h, w = 416, 2049
        y, x = np.indices((h, w))
        src = np.stack((32 + 175 * x / w, 60 + 135 * y / h, 110 + 20 * y / h), axis=-1).astype("uint8")
        src[80:160, 650:950, 2] += (42 * ((x + y)[80:160, 650:950] % 2)).astype("uint8")
        image = Image.fromarray(src)
        original = image_bytes(image, format="JPEG", quality=98, subsampling=0)
        full = Image.open(io.BytesIO(original)).convert("RGB")
        preview = full.resize((321, 65), Image.Resampling.LANCZOS)
        proxy_bytes = image_bytes(preview, format="JPEG", quality=90)
        engines = server.build_engines()
        with TestClient(server.create_app(engines=engines, token=TOKEN)) as client:
            for name in ("irodori", "cliptone"):
                plan = json.dumps({"engine": name, "instruction": "胶片", "preset": "warm", "strength": 0.7,
                                   "preview": encoded(proxy_bytes)}).encode()
                wire = len(plan).to_bytes(4, "big") + plan + original
                reply = client.post("/v1/export", headers={**AUTH, "Content-Type":"application/octet-stream"}, content=wire)
                self.assertEqual(reply.status_code, 200, reply.content[:300])
                exported = Image.open(io.BytesIO(reply.content))
                self.assertEqual(exported.size, (w, h))
                pixels = np.array(exported, dtype=float)
                self.assertGreater(np.abs(np.diff(pixels[85:155, 655:945, 2], axis=1)).mean(), 10)
                prompt = "胶片" if name == "irodori" else server.target_prompt("warm", "")[0]
                thumbnail = engines[name].render(Image.open(io.BytesIO(proxy_bytes)).convert("RGB"),
                                                  preset="warm", prompt=prompt, strength=0.7)["image"]
                error = np.abs(np.array(exported.resize(thumbnail.size, Image.Resampling.LANCZOS), dtype=float)
                               - np.array(thumbnail, dtype=float)).mean()
                self.assertLess(error, 3.0, name)
                if name == "irodori":
                    expected = engines[name].render(full, preset="warm", prompt=prompt, strength=0.7)["image"]
                    self.assertLess(np.abs(pixels - np.array(expected)).mean(), 2)
            invalid = client.post("/v1/export", headers={**AUTH, "Content-Type":"application/octet-stream"}, content=b"bad")
            self.assertEqual(invalid.status_code, 422)

    def test_all_three_real_adapters_use_synthetic_images_and_local_artifacts(self):
        import torch
        import numpy as np
        old_threads = torch.get_num_threads()
        self.addCleanup(torch.set_num_threads, old_threads)
        torch.set_num_threads(4)
        rgb = np.zeros((64, 96, 3), dtype=np.uint8)
        rgb[:, :, 0] = np.linspace(35, 230, 96, dtype=np.uint8)
        rgb[:, :, 1] = np.linspace(40, 200, 64, dtype=np.uint8)[:, None]
        rgb[:, :, 2] = np.linspace(210, 30, 96, dtype=np.uint8)
        data = image_bytes(Image.fromarray(rgb), format="JPEG", quality=95)
        reference = image_bytes(Image.new("RGB", (64, 64), (170, 130, 105)), format="JPEG")
        with patch.dict(os.environ, {"STYLE_DEVICE": "cpu", "HF_HUB_OFFLINE": "1", "TRANSFORMERS_OFFLINE": "1"}):
            engines = server.build_engines()
            # Start the portal before blocking sockets: Windows asyncio uses a loopback
            # socketpair for its own wakeup pipe. Model loading/inference itself stays guarded.
            with TestClient(server.create_app(engines=engines, token=TOKEN)) as client, \
                 patch.object(socket.socket, "connect", side_effect=AssertionError("Real integration may not use network")):
                started = time.perf_counter()
                response = client.post("/v1/process", headers=AUTH, json={
                    "request_id": "synthetic-three-engines", "image_base64": encoded(data),
                    "reference_base64": encoded(reference), "preset": "warm",
                    "instruction": "暖色，低饱和，不改脸", "english_prompt": "a warm soft portrait photo", "strength": 0.4,
                })
                total = time.perf_counter() - started
                self.assertEqual(response.status_code, 200)
                payload = response.json()
                self.assertEqual(payload["request_id"], "synthetic-three-engines")
                self.assertEqual(payload["image_sha256"], hashlib.sha256(data).hexdigest())
                self.assertEqual([item["engine"] for item in payload["results"]], list(server.ENGINE_IDS))
                evidence = []
                for item in payload["results"]:
                    self.assertEqual(item["status"], "ready", (item["engine"], item["notes"]))
                    record = {key: item[key] for key in ("engine", "status", "elapsed_ms", "revision", "metadata")}
                    if item["engine"] == "siglip":
                        self.assertEqual(item["score_kind"], "raw_logit")
                        self.assertNotIn("image_base64", item)
                        self.assertTrue(all(math.isfinite(row["score"]) for row in item["rankings"]))
                        record["rankings"] = [{"id": row["id"], "score": row["score"]} for row in item["rankings"]]
                    else:
                        returned = base64.b64decode(item["image_base64"], validate=True)
                        record.update(output_bytes=len(returned), output_sha256=hashlib.sha256(returned).hexdigest())
                        with Image.open(io.BytesIO(returned)) as image:
                            image.load()
                            self.assertEqual(image.size, (96, 64))
                            self.assertEqual(dict(image.getexif()), {})
                            self.assertNotIn("icc_profile", image.info)
                    evidence.append(record)
                print(json.dumps({"real_http_integration": "three-local-engines", "total_seconds": round(total, 3),
                                  "image_sha256": payload["image_sha256"], "results": evidence}, ensure_ascii=True), flush=True)


if __name__ == "__main__":
    unittest.main()
