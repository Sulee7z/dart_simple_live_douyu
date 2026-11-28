#!/usr/bin/env python3
"""斗鱼接口参考实现（对照 docs/douyu_api.md）。

用途：验证 APK 里那套直播/房间/弹幕能力在不依赖 native 签名的前提下可复现，
并作为 dart_simple_live 斗鱼实现的“可执行规格”。

用法：
    python douyu_ref.py room 138243
    python douyu_ref.py play 138243                 # 全部清晰度 + 全部线路
    python douyu_ref.py play 138243 --rate 4 --cdn hw-h5
    python douyu_ref.py danmaku 138243 --seconds 20
    python douyu_ref.py play 138243 --cookie "acf_auth=...; acf_jwt_token=..."

依赖：requests
"""

from __future__ import annotations

import argparse
import hashlib
import json
import random
import socket
import struct
import sys
import time
from dataclasses import dataclass, field
from typing import Any

import requests

DESKTOP_UA = (
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
    "(KHTML, like Gecko) Chrome/128.0.0.0 Safari/537.36"
)
ORIGIN = "https://www.douyu.com"


def md5_hex(value: str) -> str:
    return hashlib.md5(value.encode()).hexdigest()


def random_did() -> str:
    return "".join(random.choice("0123456789abcdef") for _ in range(32))


def parse_cookie(raw: str) -> dict[str, str]:
    out: dict[str, str] = {}
    for part in (raw or "").split(";"):
        name, sep, value = part.strip().partition("=")
        if sep and name.strip() and value.strip():
            out[name.strip()] = value.strip()
    return out


@dataclass
class Encryption:
    key: str
    rand_str: str
    enc_time: int
    enc_data: str
    is_special: int
    expire_at: int
    fetched_at: float = field(default_factory=time.time)

    def valid(self, did: str, cached_did: str) -> bool:
        return (
            cached_did == did
            and time.time() - self.fetched_at < 300
            and self.expire_at > time.time() + 30
            and 1 <= self.enc_time <= 16
            and bool(self.key and self.rand_str and self.enc_data)
        )


class DouyuClient:
    """只做三件事：房间信息、取流、弹幕。"""

    def __init__(self, cookie: str = "", did: str = "") -> None:
        self.cookie_raw = cookie or ""
        fields = parse_cookie(self.cookie_raw)
        self.did = did or fields.get("dy_did") or fields.get("acf_did") or random_did()
        self.session = requests.Session()
        self._enc: Encryption | None = None
        self._enc_did = ""

    # ---------------------------------------------------------------- 头 / Cookie
    def headers(self, room_id: str = "") -> dict[str, str]:
        return {
            "user-agent": DESKTOP_UA,
            "accept": "application/json, text/plain, */*",
            "origin": ORIGIN,
            "referer": f"{ORIGIN}/{room_id}" if room_id else f"{ORIGIN}/",
            "cookie": self.request_cookie(),
        }

    def request_cookie(self) -> str:
        """H5 会话只发 acf_*；否则只发 dy_auth；did 强制对齐。"""
        fields = parse_cookie(self.cookie_raw)
        fields.pop("LTP0", None)
        h5 = bool(fields.get("acf_auth")) and bool(fields.get("acf_jwt_token"))

        out = [f"dy_did={self.did}", f"acf_did={self.did}"]
        if h5:
            order = [
                "acf_auth",
                "acf_jwt_token",
                "acf_uid",
                "acf_stk",
                "acf_username",
                "acf_nickname",
            ]
            for name in order:
                value = fields.get(name, "")
                if value:
                    out.append(f"{name}={value}")
                    fields.pop(name, None)
            for name in sorted(k for k in fields if k.startswith("acf_")):
                value = fields.get(name, "")
                if value:
                    out.append(f"{name}={value}")
        else:
            if fields.get("dy_auth"):
                out.append(f"dy_auth={fields['dy_auth']}")
        return "; ".join(out)

    # ---------------------------------------------------------------- 房间信息
    def room_info(self, room_id: str) -> dict[str, Any]:
        resp = self.session.get(
            f"{ORIGIN}/betard/{room_id}",
            headers=self.headers(room_id),
            timeout=20,
        )
        payload = resp.json()
        return payload.get("room") or payload

    # ---------------------------------------------------------------- 取流
    def _ensure_encryption(self, force: bool = False) -> Encryption:
        if (
            not force
            and self._enc is not None
            and self._enc.valid(self.did, self._enc_did)
        ):
            return self._enc

        resp = self.session.get(
            f"{ORIGIN}/wgapi/livenc/liveweb/websec/getEncryption",
            params={"did": self.did},
            headers=self.headers(),
            timeout=20,
        )
        payload = resp.json()
        if payload.get("error") != 0 or not payload.get("data"):
            raise RuntimeError(f"签名接口异常: {payload.get('error')} {payload.get('msg')}")

        data = payload["data"]
        enc = Encryption(
            key=data["key"],
            rand_str=data["rand_str"],
            enc_time=int(data["enc_time"]),
            enc_data=data["enc_data"],
            is_special=int(data.get("is_special") or 0),
            expire_at=int(data.get("expire_at") or 0),
        )
        self._enc = enc
        self._enc_did = self.did
        return enc

    def _sign_form(self, room_id: str, rate: int, cdn: str, enc: Encryption) -> dict[str, str]:
        ts = int(time.time())
        suffix = "" if enc.is_special == 1 else f"{room_id}{ts}"
        secret = enc.rand_str
        for _ in range(enc.enc_time):
            secret = md5_hex(secret + enc.key)
        return {
            "enc_data": enc.enc_data,
            "tt": str(ts),
            "did": self.did,
            "auth": md5_hex(secret + enc.key + suffix),
            "cdn": cdn,
            "rate": str(rate),
            "hevc": "0",
            "fa": "0",
            "ive": "0",
            "ver": "Douyu_new",
            "iar": "0",
        }

    def play_data(self, room_id: str, rate: int = -1, cdn: str = "") -> dict[str, Any]:
        last: Exception | None = None
        for attempt in range(2):
            try:
                enc = self._ensure_encryption(force=attempt > 0)
                form = self._sign_form(room_id, rate, cdn, enc)
                resp = self.session.post(
                    f"{ORIGIN}/lapi/live/getH5PlayV1/{room_id}",
                    data=form,
                    headers=self.headers(room_id),
                    timeout=20,
                )
                payload = resp.json()
                code = payload.get("error", payload.get("code", -1))
                if code != 0 or not isinstance(payload.get("data"), dict):
                    last = RuntimeError(
                        f"取流失败 code={code} msg={payload.get('msg')} rate={rate} cdn={cdn}"
                    )
                    continue
                return payload["data"]
            except Exception as exc:  # noqa: BLE001
                last = exc
        raise last or RuntimeError("取流失败")

    @staticmethod
    def play_url(data: dict[str, Any]) -> str:
        live = (data.get("rtmp_live") or "").replace("&amp;", "&").strip()
        base = (data.get("rtmp_url") or "").replace("&amp;", "&").strip()
        if live.startswith("http://") or live.startswith("https://"):
            return live
        if not base or not live:
            return ""
        return base.rstrip("/") + "/" + live.lstrip("/")

    @staticmethod
    def cdns(data: dict[str, Any]) -> list[str]:
        names: list[str] = []
        for item in data.get("cdnsWithName") or []:
            cdn = (item.get("cdn") or "").strip()
            if cdn and cdn not in names:
                names.append(cdn)
        current = (data.get("rtmp_cdn") or "").strip()
        if current and current not in names:
            names.insert(0, current)
        names.sort(key=lambda c: c.lower().startswith("scdn"))
        return names

    def qualities(self, room_id: str) -> tuple[list[dict[str, Any]], list[str]]:
        data = self.play_data(room_id, -1, "")
        return data.get("multirates") or [], self.cdns(data)

    def play_urls(self, room_id: str, rate: int, cdns: list[str]) -> dict[str, Any]:
        groups: dict[int, list[str]] = {}
        matched: list[str] = []
        for cdn in cdns or [""]:
            data = self.play_data(room_id, rate, cdn)
            url = self.play_url(data)
            if not url:
                continue
            applied = data.get("rate")
            applied = int(applied) if str(applied).isdigit() else -2
            if applied == rate:
                matched.append(url)
                if len(matched) >= 2:
                    break
            else:
                groups.setdefault(applied, []).append(url)
        if matched:
            return {"applied": rate, "urls": matched}
        for applied, urls in groups.items():
            return {"applied": applied, "urls": urls}
        return {"applied": None, "urls": []}


# -------------------------------------------------------------------- 弹幕
class Danmaku:
    SERVERS = ["danmuproxy.douyu.com:8601", "danmuproxy.douyu.com:8602"]

    @staticmethod
    def encode(body: str) -> bytes:
        raw = body.encode()
        declared = len(raw) + 9
        return struct.pack("<IIHBB", declared, declared, 689, 0, 0) + raw + b"\x00"

    @staticmethod
    def parse(body: str) -> dict[str, str]:
        out: dict[str, str] = {}
        for item in body.split("/"):
            key, sep, value = item.partition("@=")
            if sep and key:
                out[key] = value.replace("@S", "/").replace("@A", "@")
        return out

    def run(self, room_id: str, seconds: int) -> None:
        sock = None
        for server in self.SERVERS:
            host, _, port = server.partition(":")
            try:
                sock = socket.create_connection((host, int(port)), timeout=8)
                print(f"[danmaku] connected {server}")
                break
            except OSError as exc:
                print(f"[danmaku] {server} 连接失败: {exc}")
        if sock is None:
            raise RuntimeError("没有可用的弹幕服务器")

        sock.sendall(self.encode(f"type@=loginreq/roomid@={room_id}/"))
        sock.sendall(self.encode(f"type@=joingroup/rid@={room_id}/gid@=1/"))

        sock.settimeout(5)
        deadline = time.time() + seconds
        buf = b""
        last_beat = time.time()

        while time.time() < deadline:
            if time.time() - last_beat >= 40:
                sock.sendall(self.encode("type@=mrkl/"))
                last_beat = time.time()
            try:
                chunk = sock.recv(65536)
            except socket.timeout:
                continue
            if not chunk:
                break
            buf += chunk
            while len(buf) >= 4:
                declared = struct.unpack("<I", buf[:4])[0]
                if declared < 8 or len(buf) < declared + 4:
                    break
                packet, buf = buf[: declared + 4], buf[declared + 4 :]
                body = packet[12:-1].decode("utf-8", "ignore")
                msg = self.parse(body)
                kind = msg.get("type")
                if kind == "pingreq":
                    sock.sendall(self.encode("type@=mrkl/"))
                elif kind == "chatmsg":
                    print(f"{msg.get('nn', ''):>16}: {msg.get('txt', '')}")
                elif kind in ("loginres", "error"):
                    print(f"[danmaku] {body[:160]}")
        sock.close()


def main() -> int:
    parser = argparse.ArgumentParser(description="斗鱼接口参考实现")
    parser.add_argument("action", choices=["room", "play", "danmaku"])
    parser.add_argument("room_id")
    parser.add_argument("--rate", type=int, default=-1)
    parser.add_argument("--cdn", default="")
    parser.add_argument("--cookie", default="")
    parser.add_argument("--seconds", type=int, default=20)
    parser.add_argument("--json", action="store_true")
    args = parser.parse_args()

    sys.stdout.reconfigure(encoding="utf-8")
    client = DouyuClient(cookie=args.cookie)

    if args.action == "room":
        room = client.room_info(args.room_id)
        print(
            json.dumps(
                {
                    "room_id": room.get("room_id"),
                    "title": room.get("room_name"),
                    "anchor": room.get("owner_name"),
                    "avatar": room.get("owner_avatar"),
                    "cover": room.get("room_pic"),
                    "show_status": room.get("show_status"),
                    "video_loop": room.get("videoLoop"),
                    "show_time": room.get("show_time"),
                    "hot": (room.get("room_biz_all") or {}).get("hot"),
                },
                ensure_ascii=False,
                indent=2,
            )
        )
        return 0

    if args.action == "play":
        rates, cdns = client.qualities(args.room_id)
        print(
            "清晰度:",
            ", ".join(f"{r.get('name')}(rate={r.get('rate')},bit={r.get('bit')})" for r in rates),
        )
        print("线路:", ", ".join(cdns) or "(默认)")

        targets = [args.rate] if args.rate >= 0 else [int(r["rate"]) for r in rates]
        for rate in targets:
            result = client.play_urls(args.room_id, rate, cdns)
            name = next((r["name"] for r in rates if int(r["rate"]) == result["applied"]), "?")
            print(f"\n== 请求 rate={rate} -> 服务端 rate={result['applied']} ({name})")
            for url in result["urls"]:
                print("  ", url)
        return 0

    Danmaku().run(args.room_id, args.seconds)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
