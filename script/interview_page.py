#!/usr/bin/env python3
"""Sign interview slots on this Mac and render an offline example page."""
import argparse
import base64
from datetime import datetime, timedelta, timezone
import hashlib
import hmac
from html import escape
import json
import os
from pathlib import Path
import secrets
import stat
import sys
import tempfile
import unicodedata

SUPPORT = Path.home() / "Library/Application Support/会听面试"
EXAMPLE = Path(__file__).resolve().parents[1] / "examples/local-interview"
BEIJING = timezone(timedelta(hours=8))


def signing_key(support=SUPPORT):
    support.mkdir(mode=0o700, parents=True, exist_ok=True)
    path = support / "工作台密钥"
    try:
        descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW)
    except FileNotFoundError:
        # Publish only a complete key, including when two pages are generated together.
        with tempfile.NamedTemporaryFile(dir=support) as staged:
            staged.write(secrets.token_bytes(32))
            staged.flush()
            os.fsync(staged.fileno())
            try:
                os.link(staged.name, path)
            except FileExistsError:
                pass
        descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW)
    with os.fdopen(descriptor, "rb") as stream:
        info = os.fstat(stream.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
            raise ValueError("本机签名密钥须由当前用户独占，权限为 0600。")
        key = stream.read(33)
    if len(key) != 32:
        raise ValueError("已有签名密钥长度不符，请恢复原密钥。")
    return key


def normalize(slot):
    if not isinstance(slot, dict) or set(slot) != {"id", "name", "start", "end"}:
        raise ValueError("每场需要 id、name、start、end 四个字段。")
    if not all(isinstance(value, str) and value for value in slot.values()):
        raise ValueError("场次字段须为非空文本。")
    sid, name = slot["id"], slot["name"]
    if sid.startswith(".") or len(sid.encode()) > 240 or not all(c.isalnum() or c in "-_." for c in sid):
        raise ValueError("id 只能使用字母、数字、连字符、点和下划线，首字符不能是点。")
    if any(unicodedata.category(c).startswith("C") for c in name):
        raise ValueError("显示名称含控制字符。")
    result = dict(slot)
    for field in ("start", "end"):
        stamp = datetime.fromisoformat(slot[field].replace("Z", "+00:00"))
        if stamp.utcoffset() is None:
            raise ValueError("起止时间须带时区，例如 +08:00。")
        result[field] = stamp.astimezone(BEIJING).isoformat(timespec="seconds")
    if result["start"] >= result["end"]:
        raise ValueError("结束时间须晚于开始时间。")
    return result


def ticket_for(slot, key):
    payload = json.dumps(normalize(slot), ensure_ascii=False, separators=(",", ":")).encode()
    signature = hmac.digest(key, payload, hashlib.sha256)
    ticket = ".".join(base64.urlsafe_b64encode(part).rstrip(b"=").decode() for part in (payload, signature))
    if len(ticket) > 4096:
        raise ValueError("场次信息过长。")
    return ticket


def card_for(slot, key):
    slot = normalize(slot)
    template = (EXAMPLE / "card.html").read_text(encoding="utf-8")
    fields = dict(name=escape(slot["name"]), start=escape(slot["start"]), end=escape(slot["end"]),
                  ticket=ticket_for(slot, key), owner=escape(slot["name"], quote=True))
    return template.format_map(fields)


def render_page(slots, key):
    template = (EXAMPLE / "page.html").read_text(encoding="utf-8")
    controls = (EXAMPLE / "controls.js").read_text(encoding="utf-8")
    cards = "\n".join(card_for(s, key) for s in slots)
    # Replace controls before substituting user-provided names.
    return template.replace("<!-- CONTROLS -->", "<script>\n" + controls + "\n</script>").replace("<!-- CARDS -->", cards)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("slots", type=Path, help="UTF-8 JSON array of slots")
    output = parser.add_mutually_exclusive_group(required=True)
    output.add_argument("--output", type=Path, help="write a standalone local HTML file")
    output.add_argument("--ticket", action="store_true", help="print one slot ticket for an existing generator")
    args = parser.parse_args()
    slots = json.loads(args.slots.read_text(encoding="utf-8"))
    if not isinstance(slots, list) or not slots:
        raise ValueError("请提供至少一场的 JSON 数组。")
    slots = [normalize(slot) for slot in slots]
    if len({(s["id"], s["start"], s["end"]) for s in slots}) != len(slots):
        raise ValueError("同一页的 id 和起止时间不能重复。")
    key = signing_key()
    if args.ticket:
        if len(slots) != 1:
            raise ValueError("--ticket 每次接收一场。")
        print(ticket_for(slots[0], key))
        return
    result = render_page(slots, key)
    with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", dir=args.output.parent) as page:
        page.write(result)
        page.flush()
        os.fsync(page.fileno())
        os.link(page.name, args.output)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError) as error:
        sys.exit(str(error))
