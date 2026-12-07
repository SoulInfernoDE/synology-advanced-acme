#!/usr/bin/env python3
"""Sign an SPK for DSM 6 the way Synology's package signing works (and
SynoCommunity's spkrepo does it): a detached GPG signature over the package
files, timestamped by Synology's timestamp server, added as syno_signature.asc.

DSM 6 checks the signature when Package Center's trust level is "Synology Inc.
and trusted publishers" and the publisher's public key was imported under
Package Center > Settings > Certificate. DSM 7 does not use it.

Usage: sign-spk.py [--gnupghome DIR] [--key ID] [--timestamp-url URL] SPK...
The SPK files are signed in place; an existing signature is replaced.
"""
import argparse
import io
import os
import re
import subprocess
import sys
import tarfile
import tempfile
import time
import urllib.request
import uuid

SIGNATURE = "syno_signature.asc"
ICON_RE = re.compile(r"^PACKAGE_ICON(?:_(?:120|256))?\.PNG$")
WIZARD_RE = re.compile(r"^WIZARD_UIFILES/(?:install|upgrade|uninstall)_uifile(?:_[a-z]{3})?(?:\.sh)?$")
CONF_RE = re.compile(r"^conf/.+$")
SCRIPT_RE = re.compile(r"^scripts/.+$")


def signed_data(spk):
    """The bytes the signature covers, in the order DSM expects."""
    names = sorted(spk.getnames())
    out = io.BytesIO()

    def add(name):
        member = spk.extractfile(name)
        if member is not None:
            out.write(member.read())

    for name in ("INFO", "LICENSE"):
        if name in names:
            add(name)
    for regex in (ICON_RE, WIZARD_RE, CONF_RE):
        for name in names:
            if regex.match(name):
                add(name)
    if "package.tgz" in names:
        add("package.tgz")
    for name in names:
        if SCRIPT_RE.match(name):
            add(name)
    return out.getvalue()


def gpg_sign(data, gnupghome, key):
    cmd = ["gpg", "--batch", "--yes", "--armor", "--detach-sign"]
    if key:
        cmd += ["--local-user", key]
    env = dict(os.environ, GNUPGHOME=gnupghome) if gnupghome else None
    return subprocess.run(cmd, input=data, capture_output=True, check=True, env=env).stdout


def timestamp(signature, url):
    """Have Synology's timestamp server countersign the signature."""
    boundary = uuid.uuid4().hex
    body = (b"--%s\r\nContent-Disposition: form-data; name=\"file\"; filename=\"file\"\r\n"
            b"Content-Type: application/octet-stream\r\n\r\n" % boundary.encode()
            + signature + b"\r\n--%s--\r\n" % boundary.encode())
    req = urllib.request.Request(url, data=body, headers={"Content-Type": "multipart/form-data; boundary=" + boundary})
    with urllib.request.urlopen(req, timeout=30) as resp:
        answer = resp.read()
    if not answer.startswith(b"-----BEGIN PGP MESSAGE-----"):
        raise RuntimeError("unexpected answer from the timestamp server")
    return answer


def sign(path, gnupghome, key, url):
    with open(path, "rb") as f:
        raw = f.read()
    with tarfile.open(fileobj=io.BytesIO(raw), mode="r:") as spk:
        members = [m for m in spk.getmembers() if m.name != SIGNATURE]
        data = signed_data(spk)
        files = {m.name: spk.extractfile(m).read() for m in members if m.isfile()}
    stamped = timestamp(gpg_sign(data, gnupghome, key), url)
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(os.path.abspath(path)), suffix=".spk")
    os.close(fd)
    with tarfile.open(tmp, mode="w:", format=tarfile.GNU_FORMAT) as out:
        for m in members:
            out.addfile(m, io.BytesIO(files[m.name]) if m.isfile() else None)
        info = tarfile.TarInfo(SIGNATURE)
        info.size, info.mtime, info.mode = len(stamped), int(time.time()), 0o644
        out.addfile(info, io.BytesIO(stamped))
    os.replace(tmp, path)


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--gnupghome", default=os.environ.get("GNUPGHOME"))
    ap.add_argument("--key", help="signing key (fingerprint or id)")
    ap.add_argument("--timestamp-url", default="http://timestamp.synology.com/timestamp.php")
    ap.add_argument("spk", nargs="+")
    args = ap.parse_args()
    for path in args.spk:
        sign(path, args.gnupghome, args.key, args.timestamp_url)
        print("signed", path)
    return 0


if __name__ == "__main__":
    sys.exit(main())
