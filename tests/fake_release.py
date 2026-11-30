#!/usr/bin/env python3
"""Build a signed acme.sh release for the tests: the archive and the GitHub API
answers lib/acmeverify.py checks, signed with a throwaway SSH key.

  fake_release.py SOURCE_DIR VERSION KEY OUT [DEFECT]

writes OUT/acme-VERSION.tar.gz and OUT/git/{ref/tags/VERSION,tags/SHA,commits/SHA}.
DEFECT makes one part of the chain wrong."""
import hashlib
import io
import json
import os
import subprocess
import sys
import tarfile
import tempfile

src, version, key, out = sys.argv[1:5]
defect = sys.argv[5] if len(sys.argv) > 5 else ""


def git_hash(kind, data):
    return hashlib.sha1(b"%s %d\0" % (kind, len(data)) + data)


def sign(text):
    with tempfile.TemporaryDirectory() as tmp:
        path = os.path.join(tmp, "text")
        with open(path, "w") as f:
            f.write(text)
        subprocess.run(["ssh-keygen", "-q", "-Y", "sign", "-f", key, "-n", "git", path], check=True,
                       stderr=subprocess.DEVNULL)
        with open(path + ".sig") as f:
            return f.read()


def tree(path):
    entries = []
    for name in os.listdir(path):
        p = os.path.join(path, name)
        if os.path.isdir(p):
            entries.append((name.encode() + b"/", b"40000", name.encode(), tree(p)))
        else:
            with open(p, "rb") as f:
                mode = b"100755" if os.stat(p).st_mode & 0o100 else b"100644"
                entries.append((name.encode(), mode, name.encode(), git_hash(b"blob", f.read()).digest()))
    entries.sort()
    return git_hash(b"tree", b"".join(m + b" " + n + b"\0" + h for _s, m, n, h in entries)).digest()


def put(path, obj):
    path = os.path.join(out, "git", path)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        json.dump(obj, f)


who = "tester <tester@example.test> 1700000000 +0000"
body = "tree %s\nauthor %s\ncommitter %s\n" % (tree(src).hex(), who, who)
commit_sig = sign(body + "\nrelease\n").rstrip("\n")
raw = body + "gpgsig " + commit_sig.replace("\n", "\n ") + "\n\nrelease\n"
commit = git_hash(b"commit", raw.encode()).hexdigest()
name = "9.9.9" if defect == "other-version" else version
payload = "object %s\ntype commit\ntag %s\ntagger %s\n\nrelease\n" % (commit, name, who)
signature = sign(payload)
if defect == "altered-tag":
    payload = payload.replace("release\n", "Release\n")
tag = git_hash(b"tag", (payload + signature).encode()).hexdigest()
if defect == "wrong-tag-hash":
    payload = payload.replace("release\n", "Release\n")
put("ref/tags/" + version, {"object": {"type": "commit" if defect == "unsigned" else "tag",
                                       "sha": commit if defect == "unsigned" else tag}})
put("tags/" + tag, {"verification": {"verified": True, "payload": payload,
                                     "signature": None if defect == "no-signature" else signature}})
put("commits/" + commit, {"verification": {"payload": body.replace("tester", "t3ster", 1) + "\nrelease\n"
                                           if defect == "altered-commit" else body + "\nrelease\n",
                                           "signature": commit_sig}})
if defect == "broken-json":
    with open(os.path.join(out, "git", "tags", tag), "w") as f:
        f.write("{")

archive = os.path.join(out, "acme-%s.tar.gz" % version)
top = "acme.sh-" + version


def add(tar, name, data, mode=0o644, kind=tarfile.REGTYPE, link=""):
    m = tarfile.TarInfo(name)
    m.size, m.mode, m.type, m.linkname = len(data), mode, kind, link
    tar.addfile(m, io.BytesIO(data))


with tarfile.open(archive, "w:gz") as tar:
    for base, _dirs, files in os.walk(src):
        for f in files:
            p = os.path.join(base, f)
            rel = os.path.relpath(p, src)
            with open(p, "rb") as fh:
                data = fh.read()
            if defect == "changed-byte" and rel == "acme.sh":
                data = data.replace(b"VER=", b"VER= ", 1)
            if defect == "missing-file" and rel == "LICENSE.md":
                continue
            mode = 0o755 if os.stat(p).st_mode & 0o100 else 0o644
            if defect == "changed-mode" and rel == "LICENSE.md":
                mode = 0o755
            add(tar, top + "/" + rel, data, mode)
    evil = b"echo evil >>%s/evil\n" % out.encode()
    if defect == "added-file":
        add(tar, top + "/dnsapi/dns_new.sh", evil)
    elif defect == "duplicate-file":
        add(tar, top + "/acme.sh", evil, 0o755)
    elif defect == "other-top":
        add(tar, "other/acme.sh", evil, 0o755)
    elif defect == "parent-path":
        add(tar, top + "/../../escaped", evil)
    elif defect == "absolute-path":
        add(tar, "/tmp/escaped", evil)
    elif defect == "symlink":
        add(tar, top + "/link", b"", 0o777, tarfile.SYMTYPE, "/etc/passwd")
    elif defect == "hardlink":
        add(tar, top + "/link", b"", 0o644, tarfile.LNKTYPE, top + "/acme.sh")
    elif defect == "device":
        add(tar, top + "/dev", b"", 0o644, tarfile.CHRTYPE)
    elif defect == "file-as-folder":
        add(tar, top + "/acme.sh/x", evil)
if defect == "cut-off":
    with open(archive, "r+b") as f:
        f.truncate(os.path.getsize(archive) // 2)
elif defect == "error-page":
    with open(archive, "wb") as f:
        f.write(b"<html>502 Bad Gateway</html>")
elif defect == "bomb":
    with tarfile.open(archive, "w:gz") as tar:
        m = tarfile.TarInfo(top + "/big")
        m.size = 300 * 1024 * 1024
        tar.addfile(m, open("/dev/zero", "rb"))
