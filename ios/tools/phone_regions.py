"""Build the public offline index or sync the owner's local ColorOS index over USB."""
import argparse
import array
import base64
import hashlib
import json
from pathlib import Path
import re
import struct
import subprocess
import sys
import tempfile
import urllib.request
import xml.etree.ElementTree as ET

HERE = Path(__file__).resolve().parents[1]
PUBLIC = HERE / "CellBridgeApp/Resources"
REV = "ab26fc93529a2ed465456ea565f01aeeeca11bb4"
FILES = {
    "resources/geocoding/zh/86.txt": "84f2a61d97fff3e7da010957c831837ce85c9a0a4fdba66fa422d1fde040d34b",
    "resources/PhoneNumberMetadata.xml": "b6fc0945c4e1bf7c95e79ff3086c4a853bb5cd52d167283bdd9c5a18b82f82dd",
    "LICENSE": "a6cba85bc92e0cff7a450b1d873c0eaa2e9fc96bf472df0247a26bec77bf3ff9",
}
PRIVATE_FILE = "OnePlusRegions.idx"
GROUP = "group.ai.infinimesh.cellbridge"


def label(value):
    parts = value.strip().split("、")[0].split()
    s = re.sub(r"(?:壮族|维吾尔|回族)?自治区", "", " ".join(parts))
    s = s.replace("省", " ").replace("市", "")
    for prefix in ("内蒙古", "新疆", "广西", "西藏", "宁夏"):
        if s.startswith(prefix):
            s = prefix + " " + s[len(prefix):]
            break
    return " ".join(dict.fromkeys(s.split()))


def index(version, mobile, landlines, countries=None, nanp=None):
    # One UInt16 city ID per seven-digit mobile prefix. Direct indexing avoids
    # a large dictionary and string parsing in the notification extension.
    places = {"": 0}
    slots = array.array("H", [0]) * 700_000
    for prefix, city in mobile.items():
        n = int(prefix) - 1_300_000
        if not 0 <= n < len(slots) or len(prefix) != 7:
            raise ValueError("Invalid mobile prefix")
        city = label(city)
        slots[n] = places.setdefault(city, len(places))
    if sys.byteorder != "little":
        slots.byteswap()
    area = {k[1:]: label(v) for k, v in landlines.items() if re.fullmatch(r"0[1-9][0-9]{1,2}", k)}
    header = json.dumps(dict(version=version, places=list(places), areas=area,
                             countries=countries or {}, nanp=nanp or {}),
                        ensure_ascii=False, separators=(",", ":"), sort_keys=True).encode()
    print(f"{version}: {sum(bool(n) for n in slots)} mobile prefixes, {len(area)} area codes")
    return b"ACR1" + struct.pack("<I", len(header)) + header + slots.tobytes()


def public(cache):
    source = {}
    for path, digest in FILES.items():
        url = f"https://raw.githubusercontent.com/google/libphonenumber/{REV}/{path}"
        data = (cache / Path(path).name).read_bytes() if cache else urllib.request.urlopen(url, timeout=30).read()
        if hashlib.sha256(data).hexdigest() != digest:
            raise ValueError(f"Unexpected source file {path}")
        source[Path(path).name] = data.decode()
    mobile, areas, countries, nanp = {}, {}, {}, {}
    rows = [line.split("|", 1) for line in source["86.txt"].splitlines() if re.match(r"^86[0-9]+\|", line)]
    for code, city in sorted(rows, key=lambda row: len(row[0])):
        prefix = code[2:]
        if len(prefix) <= 3:
            areas["0" + prefix] = city
        elif re.fullmatch(r"1[3-9][0-9]{2,5}", prefix):
            start = int(prefix.ljust(7, "0"))
            for i in range(start, start + 10 ** (7 - len(prefix))):
                mobile[str(i)] = city

    for t in ET.fromstring(source["PhoneNumberMetadata.xml"]).iter("territory"):
        iso, code = t.get("id"), t.get("countryCode")
        if iso == "001":
            continue
        if code == "1":
            fixed = "".join(t.findtext("fixedLine/nationalNumberPattern", "").split())
            if fixed:
                for n in range(200, 1000):
                    if re.fullmatch(fixed, f"{n}5550123"):
                        nanp[str(n)] = iso
        elif code not in countries or t.get("mainCountryForCode") == "true":
            countries[code] = iso

    (PUBLIC / "PhoneRegions.idx").write_bytes(index(REV, mobile, areas, countries, nanp))
    notice = f"""PhoneRegions.idx
Derived and reformatted from Google libphonenumber {REV}
https://github.com/google/libphonenumber
resources/geocoding/zh/86.txt Copyright (C) 2011 The Libphonenumber Authors
resources/PhoneNumberMetadata.xml Copyright (C) 2009 The Libphonenumber Authors
Chinese fixed line mappings generated from internal statistical data (2011-06-01).
Mobile mappings contributed by farmer1992@gmail.com.

"""
    (PUBLIC / "PhoneRegions-LICENSE.txt").write_text(notice + source["LICENSE"])


def sync(android, iphone):
    from oplus_regions import load_tables
    # Read only these two system geographic tables. No SMS, call logs or contacts.
    def read(name):
        path = "/data/user_de/0/com.oplus.phonenoareainquire/databases/" + name
        # Some root managers use a terminal that expands LF to CRLF.
        cmd = ["adb", "-s", android, "exec-out", "su", "-c"]
        encoded = subprocess.check_output(cmd + ["base64 " + path], timeout=30)
        data = base64.b64decode(b"".join(encoded.split()), validate=True)
        checksum = subprocess.check_output(cmd + ["sha256sum " + path], timeout=10).decode().split()[0]
        if hashlib.sha256(data).hexdigest() != checksum:
            raise ValueError("Source table changed during transfer")
        return data
    raw, locations = read("PhoneNumberData_3_1_0.dat"), read("city_name_table.txt")
    mobile, areas = load_tables(raw, locations)
    if mobile.get("1380013", "").strip() != "北京" or "上海" not in areas.get("021", ""):
        raise ValueError("Unexpected OnePlus geography index")
    data = index(raw[:12].decode("ascii"), mobile, areas)
    with tempfile.TemporaryDirectory() as folder:
        path = Path(folder) / PRIVATE_FILE
        path.write_bytes(data)
        domain = ["--device", iphone, "--domain-type", "appGroupDataContainer", "--domain-identifier", GROUP]
        command = ["xcrun", "devicectl", "device", "copy"]
        # devicectl treats --destination as the exact target, even for a single
        # file. Never pass a directory, the container root, or an arbitrary path.
        target = "Library/OnePlusRegions.idx"
        if target != "Library/" + path.name or not path.is_file():
            raise ValueError("Invalid private index target")
        previous = Path(folder) / "previous.idx"
        result = subprocess.run(command + ["from", *domain, "--source", target, "--destination", str(previous)],
                                capture_output=True)
        if result.returncode == 0:
            if not previous.is_file() or previous.read_bytes()[:4] != b"ACR1":
                raise ValueError("Unrecognized destination, refusing to replace it")
            if previous.read_bytes() == data:
                print("Verified existing iPhone index. Already up to date.")
                return
        elif b"7005" not in result.stderr:
            raise RuntimeError("Cannot verify iPhone index destination")
        subprocess.run(command + ["to", *domain, "--source", str(path), "--destination", target], check=True)
        check = Path(folder) / "readback.idx"
        subprocess.run(command + ["from", *domain, "--source", target, "--destination", str(check)], check=True)
        if check.read_bytes() != data:
            raise ValueError("Transferred file changed")


if __name__ == "__main__":
    args = argparse.ArgumentParser(description=__doc__)
    commands = args.add_subparsers(dest="command", required=True)
    commands.add_parser("public").add_argument("--cache", type=Path)
    device = commands.add_parser("sync")
    device.add_argument("--android", required=True)
    device.add_argument("--iphone", required=True)
    options = args.parse_args()
    if options.command == "public":
        public(options.cache)
    else:
        sync(options.android, options.iphone)
