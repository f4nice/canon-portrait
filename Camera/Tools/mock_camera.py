#!/usr/bin/env python3
"""Loopback-only Canon CCAPI fixture server. Never connects to a camera.

The App uses /ccapi; a test driver uses /_fixture/photo, /batch, /config and /state.
Only five explicitly supplied synthetic JPEG fixtures can be served. Evidence
contains request metadata and fixture names, never JPEG bytes or HTTP headers.
"""

from __future__ import annotations

import argparse
from copy import deepcopy
from datetime import datetime, timezone
import json
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import re
import threading
import time
from urllib.parse import parse_qs, urlsplit


FIXTURES = frozenset({
    "color-original.jpg", "dark-original.jpg", "portrait-original.jpg", "large-original.jpg", "blue-original.jpg",
})
BASE = "/ccapi/ver100"
CONTENT = BASE + "/contents/sd/100CANON/"
MAX_BODY = 64 * 1024
MAX_LOG = 20_000
NAME = re.compile(r"[A-Za-z0-9][A-Za-z0-9_-]{0,79}(?:\.(?:JPG|JPEG|CR3))?", re.IGNORECASE)
ABILITIES = {
    "av": ["2.8", "4", "5.6", "8"],
    "tv": ["1/60", "1/125", "1/250"],
    "iso": ["100", "200", "400", "800"],
    "exposure": ["-3", "-2 2/3", "-2 1/3", "-2", "-1 2/3", "-1 1/3", "-1",
                 "-2/3", "-1/3", "0", "1/3", "2/3", "1", "1 1/3", "1 2/3",
                 "2", "2 1/3", "2 2/3", "3"],
    "wb": ["auto", "daylight", "cloudy", "shade", "tungsten", "fluorescent", "flash", "awbwhite"],
}


def utc_now():
    return datetime.now(timezone.utc).isoformat(timespec="milliseconds")


class FixtureError(Exception):
    def __init__(self, status, message):
        super().__init__(message)
        self.status = status


class CameraFixture:
    def __init__(self, fixtures: Path, evidence: Path):
        self.fixtures = fixtures.resolve(strict=True)
        self.evidence = evidence.resolve()
        self.evidence.mkdir(parents=True, exist_ok=True)
        if not self.fixtures.is_dir():
            raise ValueError("fixtures must be a directory")
        for name in FIXTURES:
            path = self.fixture_path(name)
            if not path.is_file() or not 4 <= path.stat().st_size <= 128 * 1024 * 1024:
                raise ValueError("all five fixture JPEGs must exist and be at most 128 MiB")
        self.lock = threading.RLock()
        self.settings = {"av": "4", "tv": "1/125", "iso": "100", "exposure": "0", "wb": "auto"}
        self.config = {"poll_failure": False, "download_delay": 0.0,
                       "readback_failure_after_put": False, "liveview": False}
        self.events = []
        self.photos = {}
        self.event_history = []
        self.downloads = []
        self.puts = []
        self.shutters = 0
        self.shutter_events = []
        self.requestlog = []
        self.requests_dropped = 0
        self.liveview_active = False
        self.readback_pending = set()
        self.shutter_sequence = 0
        self.persist()

    def fixture_path(self, name):
        if not isinstance(name, str) or name not in FIXTURES:
            raise FixtureError(400, "fixture is not on the five-file allowlist")
        path = (self.fixtures / name).resolve(strict=True)
        if path.parent != self.fixtures:
            raise FixtureError(400, "fixture must remain inside the fixture directory")
        return path

    def snapshot(self):
        with self.lock:
            return deepcopy({"schema": "portrait-camera-fixture-state/v1", "at": utc_now(),
                    "settings": dict(self.settings), "abilities": ABILITIES,
                    "config": dict(self.config), "events": list(self.events),
                    "photos": dict(self.photos), "event_history": list(self.event_history),
                    "downloads": list(self.downloads), "puts": list(self.puts),
                    "shutters": self.shutters, "shutter_events": list(self.shutter_events),
                    "liveview_active": self.liveview_active, "requestlog": list(self.requestlog),
                    "requests_dropped": self.requests_dropped})

    def persist(self):
        with self.lock:
            temporary = self.evidence / "state.json.tmp"
            temporary.write_text(json.dumps(self.snapshot(), ensure_ascii=False, indent=2), encoding="utf-8")
            temporary.replace(self.evidence / "state.json")

    def record(self, method, path, query, status):
        # Do not retain arbitrary URLs, request bodies, Authorization or other headers.
        known = path in {"/ccapi", BASE + "/deviceinformation", BASE + "/devicestatus/battery",
                         BASE + "/event/polling", BASE + "/shooting/control/shutterbutton",
                         BASE + "/shooting/liveview", BASE + "/shooting/liveview/flip",
                         "/_fixture/photo", "/_fixture/batch", "/_fixture/config", "/_fixture/state"}
        known = known or path in {BASE + "/shooting/settings/" + name for name in ABILITIES}
        known = known or (path.startswith(CONTENT) and NAME.fullmatch(path[len(CONTENT):]) is not None)
        entry = {"at": utc_now(), "method": method, "path": path if known else "<unrecognized>",
                 "status": status}
        allowed_query = {key: values for key, values in parse_qs(query).items()
                         if key in {"continue", "kind"} and all(v in {"on", "off", "display", "original"} for v in values)}
        if allowed_query:
            entry["query"] = allowed_query
        with self.lock:
            if len(self.requestlog) < MAX_LOG:
                self.requestlog.append(entry)
            else:
                self.requests_dropped += 1
            with (self.evidence / "requests.jsonl").open("a", encoding="utf-8") as handle:
                handle.write(json.dumps(entry, ensure_ascii=False) + "\n")
            self.persist()

    def add_photos(self, specifications):
        if not isinstance(specifications, list) or not 1 <= len(specifications) <= 64:
            raise FixtureError(400, "photos must contain between one and 64 objects")
        with self.lock:
            # Validate the whole batch against a copy before publishing any event.
            photos = dict(self.photos)
            additions = []
            for spec in specifications:
                if not isinstance(spec, dict) or set(spec) - {"name", "fixture", "raw_only", "repeat"}:
                    raise FixtureError(400, "invalid photo fields")
                name, fixture = spec.get("name"), spec.get("fixture")
                if not isinstance(name, str) or not NAME.fullmatch(name):
                    raise FixtureError(400, "name must be a short ASCII photo name without directories")
                self.fixture_path(fixture)
                raw_only = spec.get("raw_only", False)
                if type(raw_only) is not bool:
                    raise FixtureError(400, "raw_only must be boolean")
                stem = name.rsplit(".", 1)[0] if "." in name else name
                filename = stem + (".CR3" if raw_only else ".JPG")
                repeated = spec.get("repeat", False)
                if type(repeated) is bool:
                    count = 1
                    allow_existing = repeated
                elif type(repeated) is int and 1 <= repeated <= 64:
                    count, allow_existing = repeated, True
                else:
                    raise FixtureError(400, "repeat must be boolean or an integer from one to 64")
                photo = {"fixture": fixture, "raw_only": raw_only}
                if filename in photos and (not allow_existing or photos[filename] != photo):
                    raise FixtureError(409, "photo name already exists; repeat requires the same fixture and media type")
                photos[filename] = photo
                additions.extend([CONTENT + filename] * count)
            self.photos = photos
            self.events.extend(additions)
            self.event_history.append({"at": utc_now(), "locators": additions})
            self.persist()
            return additions

    def configure(self, values):
        if not isinstance(values, dict) or set(values) - set(self.config) - {"exposure", "wb"}:
            raise FixtureError(400, "invalid config fields")
        with self.lock:
            configured = dict(self.config)
            settings = dict(self.settings)
            for key, value in values.items():
                if key == "poll_failure":
                    if type(value) is not bool and not (type(value) is int and 400 <= value <= 599):
                        raise FixtureError(400, "poll_failure must be boolean or HTTP status 400 through 599")
                elif key == "download_delay":
                    if type(value) not in {int, float} or not 0 <= value <= 60:
                        raise FixtureError(400, "download_delay must be between zero and 60 seconds")
                elif key in {"readback_failure_after_put", "liveview"}:
                    if type(value) is not bool:
                        raise FixtureError(400, "this config field must be boolean")
                elif key in {"exposure", "wb"}:
                    if value not in ABILITIES[key]:
                        raise FixtureError(400, "setting is outside the advertised ability")
                    settings[key] = value
                    continue
                configured[key] = value
            self.config, self.settings = configured, settings
            if not configured["readback_failure_after_put"]:
                self.readback_pending.clear()
            self.persist()
            return {"config": dict(self.config), "settings": dict(self.settings)}


class CameraHTTPServer(ThreadingHTTPServer):
    daemon_threads = True

    def __init__(self, address, fixture):
        if address[0] != "127.0.0.1":
            raise ValueError("mock camera may bind only IPv4 loopback")
        self.fixture = fixture
        super().__init__(address, CameraHandler)


class CameraHandler(BaseHTTPRequestHandler):
    server_version = "PortraitCameraFixture/1"

    def log_message(self, *_args):
        pass

    def do_GET(self):
        self.handle_request()

    def do_POST(self):
        self.handle_request()

    def do_PUT(self):
        self.handle_request()

    def do_DELETE(self):
        self.handle_request()

    def body(self):
        try:
            size = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            raise FixtureError(400, "invalid content length") from None
        if not 0 < size <= MAX_BODY or self.headers.get("Transfer-Encoding"):
            raise FixtureError(400, "a bounded JSON body with content length is required")
        try:
            value = json.loads(self.rfile.read(size))
        except (ValueError, UnicodeError):
            raise FixtureError(400, "invalid JSON") from None
        if not isinstance(value, dict):
            raise FixtureError(400, "JSON body must be an object")
        return value

    def handle_request(self):
        parsed = urlsplit(self.path)
        path = parsed.path
        status, payload, content_type = 500, {"message": "fixture internal error"}, "application/json"
        try:
            if self.client_address[0] != "127.0.0.1":
                raise FixtureError(403, "loopback only")
            if parsed.scheme or parsed.netloc or "%" in path or "\\" in path:
                raise FixtureError(400, "invalid fixture request path")
            status, payload, content_type = self.route(path, parsed.query)
        except FixtureError as error:
            status, payload = error.status, {"message": str(error)}
        except (OSError, ValueError, TypeError, KeyError):
            status, payload = 500, {"message": "fixture internal error"}
        data = payload if isinstance(payload, bytes) else json.dumps(payload, ensure_ascii=False).encode("utf-8")
        self.server.fixture.record(self.command, path, parsed.query, status)
        try:
            self.send_response(status)
            self.send_header("Content-Type", content_type)
            self.send_header("Content-Length", str(len(data)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(data)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def route(self, path, query):
        state = self.server.fixture
        if path == "/_fixture/state" and self.command == "GET":
            return 200, state.snapshot(), "application/json"
        if path == "/_fixture/photo" and self.command == "POST":
            return 200, {"addedcontents": state.add_photos([self.body()])}, "application/json"
        if path == "/_fixture/batch" and self.command == "POST":
            body = self.body()
            if set(body) != {"photos"}:
                raise FixtureError(400, "batch requires only photos")
            return 200, {"addedcontents": state.add_photos(body["photos"])}, "application/json"
        if path == "/_fixture/config" and self.command == "POST":
            return 200, state.configure(self.body()), "application/json"
        if path == "/ccapi" and self.command == "GET":
            return 200, {"ver100": [{"url": BASE + "/deviceinformation"}]}, "application/json"
        if path == BASE + "/deviceinformation" and self.command == "GET":
            return 200, {"productname": "Portrait Camera LOOPBACK FIXTURE", "firmwareversion": "fixture-1"}, "application/json"
        if path == BASE + "/devicestatus/battery" and self.command == "GET":
            return 200, {"batterylist": [{"level": "80"}]}, "application/json"
        if path == BASE + "/event/polling" and self.command == "GET":
            if parse_qs(query).get("continue") != ["off"]:
                raise FixtureError(400, "fixture requires continue=off")
            with state.lock:
                failure = state.config["poll_failure"]
                if failure:
                    raise FixtureError(503 if failure is True else failure, "fixture polling failure")
                events, state.events = list(state.events), []
            return 200, {"addedcontents": events}, "application/json"
        if path.startswith(BASE + "/shooting/settings/"):
            name = path[len(BASE + "/shooting/settings/"):]
            if name not in ABILITIES:
                raise FixtureError(404, "unknown setting")
            with state.lock:
                if self.command == "GET":
                    if state.config["readback_failure_after_put"] and name in state.readback_pending:
                        state.readback_pending.remove(name)
                        raise FixtureError(503, "fixture readback failure after accepted PUT")
                    return 200, {"value": state.settings[name], "ability": ABILITIES[name]}, "application/json"
                if self.command == "PUT":
                    body = self.body()
                    if set(body) != {"value"} or body["value"] not in ABILITIES[name]:
                        raise FixtureError(400, "setting is outside the advertised ability")
                    previous, state.settings[name] = state.settings[name], body["value"]
                    state.puts.append({"at": utc_now(), "name": name, "previous": previous, "value": body["value"]})
                    state.readback_pending.add(name)
                    return 200, {}, "application/json"
        if path == BASE + "/shooting/control/shutterbutton" and self.command == "POST":
            body = self.body()
            if body != {"af": True}:
                raise FixtureError(400, "fixture shutter requires af=true")
            with state.lock:
                state.shutters += 1
                while True:
                    state.shutter_sequence += 1
                    name = "APP_%06d" % state.shutter_sequence
                    if name + ".JPG" not in state.photos:
                        break
                added = state.add_photos([{"name": name, "fixture": "color-original.jpg"}])
                state.shutter_events.append({"at": utc_now(), "locators": added})
            return 200, {}, "application/json"
        if path == BASE + "/shooting/liveview" and self.command in {"POST", "DELETE"}:
            active = False
            if self.command == "POST":
                body = self.body()
                if body.get("liveviewsize") not in {"small", "medium", "large", "off"}:
                    raise FixtureError(400, "unknown fixture live view size")
                active = body["liveviewsize"] != "off"
            with state.lock:
                state.liveview_active = active
            return 200, {}, "application/json"
        if path == BASE + "/shooting/liveview/flip" and self.command == "GET":
            with state.lock:
                if not state.config["liveview"] or not state.liveview_active:
                    raise FixtureError(404, "fixture live view disabled")
            return 200, state.fixture_path("color-original.jpg").read_bytes(), "image/jpeg"
        if path.startswith(CONTENT) and self.command == "GET":
            filename = path[len(CONTENT):]
            if not NAME.fullmatch(filename):
                raise FixtureError(404, "unknown content")
            with state.lock:
                photo = state.photos.get(filename)
                download = {"at": utc_now(), "name": filename, "fixture": photo["fixture"] if photo else None,
                            "display_requested": "kind=display" in query}
                state.downloads.append(download)
                state.persist()
                if photo is None or photo["raw_only"]:
                    raise FixtureError(404, "no JPEG at this content locator")
                delay = state.config["download_delay"]
                fixture_name = photo["fixture"]
            if delay:
                time.sleep(delay)
            data = state.fixture_path(fixture_name).read_bytes()
            with state.lock:
                download["completed_at"] = utc_now()
                download["bytes"] = len(data)
            return 200, data, "image/jpeg"
        raise FixtureError(404, "unknown fixture endpoint or method")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--fixtures", type=Path, required=True, help="directory containing the five synthetic JPEG fixtures")
    parser.add_argument("--evidence", type=Path, required=True, help="directory for metadata-only state.json and requests.jsonl")
    parser.add_argument("--port", type=int, default=18080, help="IPv4 loopback port (default: 18080)")
    args = parser.parse_args()
    if not 1 <= args.port <= 65535:
        parser.error("port must be between one and 65535")
    try:
        state = CameraFixture(args.fixtures, args.evidence)
        server = CameraHTTPServer(("127.0.0.1", args.port), state)
    except (OSError, ValueError, FixtureError):
        parser.error("could not validate fixture files, evidence directory or loopback port")
    print("Loopback camera fixture listening on 127.0.0.1:%d; stop with Ctrl+C." % args.port, flush=True)
    try:
        server.serve_forever(poll_interval=0.2)
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
        state.persist()


if __name__ == "__main__":
    main()
