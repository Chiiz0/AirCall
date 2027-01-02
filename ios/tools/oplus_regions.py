"""Read an OPlus 3.1.0 geographic table supplied by the caller. No file I/O."""

import struct
from datetime import datetime


def load_tables(data: bytes, cities: bytes) -> tuple[dict[str, str], dict[str, str]]:
    """Return mainland 7-digit mobile prefixes and 0-prefixed landline area codes."""
    # The 16-byte header contains 4 version digits, YYYYMMDD and 4 reserved bytes.
    # Footer: row count, 400 ASCII area codes, 400 GBK short names, extra prefixes.
    if len(data) < 16 + 12002 or not data[:12].isdigit() or data[12:16] != bytes(4):
        raise ValueError("Invalid OPlus phone data header")
    datetime.strptime(data[4:12].decode("ascii"), "%Y%m%d")
    body, footer = memoryview(data)[16:-12002], data[-12002:]
    count = int.from_bytes(footer[:2], "big")
    names = [line.strip() for line in cities.decode("utf-8-sig").splitlines()]
    if not 1 < count <= 400 or len(names) != count or not all(names):
        raise ValueError("City list does not match phone data")

    # Legacy blocks precede the explicit index. Later blocks replace earlier
    # ones with the same prefix. Five-digit heads need nine digits to resolve.
    heads = [*range(130, 140), *range(150, 160), 188, 189]
    extra = struct.unpack_from(">1000H", footer, 10002)
    used = extra.index(0) if 0 in extra else len(extra)
    if any(extra[used:]):
        raise ValueError("Invalid phone prefix index padding")
    heads.extend(extra[:used])
    block_size = 10000 * 3 // 2
    if len(body) != len(heads) * block_size:
        raise ValueError("Phone prefix index and data length disagree")
    blocks = {}
    for index, head in enumerate(heads):
        if 130 <= head < 200:
            blocks[head] = index
        elif not 10000 <= head < 20000:
            raise ValueError("Invalid phone prefix")

    landline = {}
    for row, name in enumerate(names):
        code = footer[2 + row * 5:7 + row * 5].rstrip(b"\0").decode("ascii")
        if (row == 0) != (code == "0000"):
            raise ValueError("Missing or misplaced unknown city")
        if code in ("0000", "9999"):  # unknown or no standalone area code
            continue
        if len(code) not in (3, 4) or code[0] != "0" or code[1] == "0" or not code.isdigit():
            raise ValueError("Invalid landline area code")
        # Some area codes cover several cities. Keep all distinct labels.
        previous = landline.setdefault(code, name)
        if name != previous:
            province, _, city = name.partition(" ")
            suffix = city if previous.startswith(province + " ") else name
            landline[code] = previous + "/" + suffix

    mobile = {}
    for block, head in enumerate(heads):
        chunk = body[block * block_size:(block + 1) * block_size]
        selected = blocks.get(head) == block
        # Two zero-based 12-bit city indices per triple, most significant bits first.
        for offset, (a, b, c) in enumerate(struct.iter_unpack("BBB", chunk)):
            even, odd = (a << 4) | (b >> 4), ((b & 15) << 8) | c
            if even >= count or odd >= count:
                raise ValueError("Phone prefix points outside city list")
            if selected:
                prefix = head * 10000 + 2 * offset
                if even:
                    mobile[str(prefix)] = names[even]
                if odd:
                    mobile[str(prefix + 1)] = names[odd]
    return mobile, landline
