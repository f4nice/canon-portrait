#!/usr/bin/env python3
"""One ordered CCAPI read using a shared libcurl connection cache."""
import argparse
import ctypes as c
import ctypes.util
import ipaddress
import json
import re
import sys
from pathlib import Path
from urllib.parse import urlsplit

PATHS = ("/ccapi", *(f"/ccapi/ver{n}/deviceinformation" for n in (130, 120, 110, 100)))

# Stable libcurl ABI values from curl/curl.h.
LONG_OPTIONS = {"timeout": 13, "verbose": 41, "followlocation": 52,
                "verifypeer": 64, "verifyhost": 81, "nosignal": 99, "httpauth": 107}
STRING_OPTIONS = {"url": 10002, "proxy": 10004, "cainfo": 10065,
                  "username": 10173, "password": 10174, "pinnedpublickey": 10230}
WRITE = c.CFUNCTYPE(c.c_size_t, c.c_void_p, c.c_size_t, c.c_size_t, c.c_void_p)
DEBUG = c.CFUNCTYPE(c.c_int, c.c_void_p, c.c_int, c.c_void_p, c.c_size_t, c.c_void_p)
AUTH_FIELD = re.compile(rb'(?:^|,\s*)(uri|algorithm|qop|nc)=(?:"([^"]*)"|([^\s,]+))', re.I)


class Transfer:
    def __init__(self, path):
        self.path = path
        self.statuses = []
        self.digest_challenges = 0
        self.byte_count = 0
        self.body = bytearray()
        self.answers = []
        self.on_body = WRITE(self._body)
        self.on_header = WRITE(self._header)
        self.on_debug = DEBUG(self._debug)

    def _body(self, ptr, size, count, _):
        n = size * count
        self.byte_count += n
        remaining = 65536 - len(self.body)
        if remaining > 0:
            self.body.extend(c.string_at(ptr, min(n, remaining)))
        return n

    def _header(self, ptr, size, count, _):
        n = size * count
        line = c.string_at(ptr, n)
        if match := re.match(rb"HTTP/\S+ (\d{3})", line):
            self.statuses.append(int(match[1]))
            self.byte_count = 0
            self.body.clear()
        elif line.lower().startswith(b"www-authenticate:") and re.search(rb"\bdigest\b", line, re.I):
            self.digest_challenges += 1
        return n

    def _debug(self, _easy, kind, ptr, count, _):
        if kind == 2:  # CURLINFO_HEADER_OUT
            for line in c.string_at(ptr, count).splitlines():
                prefix = b"authorization: digest "
                if not line.lower().startswith(prefix):
                    continue
                fields = {key.lower(): quoted or token for key, quoted, token
                          in AUTH_FIELD.findall(line[len(prefix):])}
                uri = fields.get(b"uri")
                algorithm = fields.get(b"algorithm", b"").upper()
                qop = fields.get(b"qop", b"").lower()
                nc = fields.get(b"nc", b"")
                self.answers.append((
                    self.path if uri == self.path.encode() else "other",
                    algorithm.decode() if algorithm in {b"MD5", b"MD5-SESS", b"SHA-256", b"SHA-256-SESS"} else "",
                    qop.decode() if qop in {b"auth", b"auth-int"} else "",
                    nc.decode() if re.fullmatch(rb"[0-9a-fA-F]{8}", nc) else "",
                ))
        return 0

    def products(self, secrets):
        try:
            result = json.loads(self.body)
        except (ValueError, UnicodeError):
            return []
        if not isinstance(result, dict):
            return []
        visible = []
        for key in ("productname", "message"):
            value = result.get(key)
            if isinstance(value, str):
                for secret in secrets:
                    value = value.replace(secret, "[已脱敏]")
                visible.append(f"{key}=" + " ".join(value[:160].splitlines()))
        return visible


def curl_api():
    curl = c.CDLL(ctypes.util.find_library("curl") or "libcurl.dylib")
    curl.curl_easy_init.restype = c.c_void_p
    curl.curl_easy_reset.argtypes = [c.c_void_p]
    curl.curl_easy_cleanup.argtypes = [c.c_void_p]
    curl.curl_easy_perform.argtypes = [c.c_void_p]
    curl.curl_easy_setopt.argtypes = [c.c_void_p, c.c_int]
    curl.curl_easy_getinfo.argtypes = [c.c_void_p, c.c_int]
    curl.curl_easy_strerror.argtypes = [c.c_int]
    curl.curl_easy_strerror.restype = c.c_char_p
    return curl


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("origin")
    parser.add_argument("camera_ca", nargs="?")
    parser.add_argument("public_key_pin", nargs="?")
    parser.add_argument("--fixture", action="store_true")
    args = parser.parse_args()
    origin = urlsplit(args.origin)
    if origin.path or origin.query or origin.fragment or origin.username or origin.password:
        parser.error("Supply one camera origin without credentials or a path")
    host = ipaddress.IPv4Address(origin.hostname or "")
    if args.fixture:
        if origin.scheme != "http" or host != ipaddress.IPv4Address("127.0.0.1"):
            parser.error("Fixture must be an HTTP listener on 127.0.0.1")
    elif (origin.scheme != "https" or not args.camera_ca or not Path(args.camera_ca).is_file()
          or not args.public_key_pin
          or not re.fullmatch(r"sha256//[A-Za-z0-9+/]{43}=", args.public_key_pin)):
        parser.error("A real run needs HTTPS, the verified camera CA and the verified public-key pin")
    login = json.load(sys.stdin)
    user, password = (login[field] for field in ("username", "password"))
    if not all(isinstance(value, str) and value and "\0" not in value for value in (user, password)):
        parser.error("Supply nonempty username and password through standard input")
    curl = curl_api()
    handle = curl.curl_easy_init()
    if not handle:
        raise SystemExit("Unable to initialize libcurl")

    def setopt(key, value):
        if curl.curl_easy_setopt(handle, key, value) != 0:
            raise RuntimeError(f"libcurl option {key} rejected")

    try:
        for number, path in enumerate(PATHS, 1):
            # Reset per-request options while retaining the open connection cache.
            curl.curl_easy_reset(handle)
            exchange = Transfer(path)
            values = {"url": args.origin + path, "proxy": "", "username": user, "password": password}
            if not args.fixture:
                values.update(cainfo=args.camera_ca, pinnedpublickey=args.public_key_pin)
            for name, value in values.items():
                setopt(STRING_OPTIONS[name], c.c_char_p(value.encode()))
            for name, value in {"timeout": 15, "verbose": 1, "followlocation": 0, "verifypeer": 1,
                                "verifyhost": 2, "nosignal": 1, "httpauth": 2}.items():
                setopt(LONG_OPTIONS[name], c.c_long(value))  # 2 is CURLAUTH_DIGEST.
            setopt(20011, exchange.on_body)
            setopt(20079, exchange.on_header)
            setopt(20094, exchange.on_debug)
            code = curl.curl_easy_perform(handle)
            if code:
                print(f"curl: ({code}) {curl.curl_easy_strerror(code).decode('ascii', errors='replace')}", flush=True)
            connections = c.c_long()
            if curl.curl_easy_getinfo(handle, 0x200000 + 26, c.byref(connections)) != 0:
                raise RuntimeError("Unable to read CURLINFO_NUM_CONNECTS")
            for uri, algorithm, qop, nc in exchange.answers:
                print(f"curl 发出的应答: uri={uri} algorithm={algorithm} qop={qop} nc={nc}", flush=True)
            status = exchange.statuses[-1] if exchange.statuses else 0
            extra = " ".join(exchange.products((user, password)))
            print(f"请求 {number}: 路径={path} 状态码序列={' '.join(map(str, exchange.statuses))} "
                  f"最终状态={status} 新建连接数={connections.value} "
                  f"正文字节数={exchange.byte_count} {extra}", flush=True)
            if code:
                return code
            if number < len(PATHS) and status == 403 and not exchange.digest_challenges:
                print("停止: 请求 1–4 收到未经 Digest 挑战的 403", flush=True)
                return 0
    finally:
        curl.curl_easy_cleanup(handle)
    return 0


if __name__ == "__main__":
    sys.exit(main())
