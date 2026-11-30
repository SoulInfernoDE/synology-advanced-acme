#!/usr/bin/env python3
"""Check that an acme.sh release archive is what its author signed, and unpack it.

No checksums are stored anywhere. The chain is computed from the author's
signature down to the content of every file:

  1. The release tag is signed with one of the SSH keys in the signers file.
  2. The tag names a commit, the commit names a tree (both by their hash).
  3. The tree hash is computed again from the files in the archive.

Any difference, a missing signature or data that cannot be read ends with an
error, and nothing is unpacked. Nothing from the archive is executed, and the
files written are exactly the bytes that were checked.

  acmeverify.py --tag 3.1.7 --ref ref.json --tag-json tag.json
                --commit-json commit.json --archive acme.tar.gz
                --signers acme.sh.signers [--out DIR]

The JSON files are GitHub API answers (git/ref/tags/<tag>, git/tags/<sha>,
git/commits/<sha>); they need no trust, every hash is computed again.
"--print tag" and "--print commit" only print the hash to ask for next.
"""
import argparse
import hashlib
import io
import json
import os
import re
import subprocess
import sys
import tarfile
import tempfile

PRINCIPAL = "acme.sh"
MAX_ARCHIVE = 20 * 1024 * 1024
MAX_CONTENT = 100 * 1024 * 1024
MAX_FILES = 5000
SHA1 = re.compile(r"[0-9a-f]{40}")


class Refused(Exception):
    pass


def load(path):
    with open(path, encoding="utf-8") as f:
        data = json.load(f)
    if not isinstance(data, dict):
        raise Refused("unexpected answer from GitHub")
    return data


def git_hash(kind, data):
    return hashlib.sha1(b"%s %d\0" % (kind, len(data)) + data)


def sha(value):
    if not isinstance(value, str) or not SHA1.fullmatch(value):
        raise Refused("unexpected answer from GitHub")
    return value


def tag_hash(ref):
    obj = ref.get("object") or {}
    if obj.get("type") != "tag":
        raise Refused("the release tag is not signed")
    return sha(obj.get("sha"))


def verification(answer):
    v = answer.get("verification") or {}
    payload, signature = v.get("payload"), v.get("signature")
    if not isinstance(payload, str) or not isinstance(signature, str):
        raise Refused("no signature")
    return payload, signature


def header(text, name):
    """Value of a header of a git object; it must occur exactly once."""
    values = [l[len(name) + 1:] for l in text.split("\n\n", 1)[0].split("\n") if l.startswith(name + " ")]
    if len(values) != 1:
        raise Refused("unexpected git object")
    return values[0]


def check_signature(payload, signature, signers, keygen):
    with tempfile.TemporaryDirectory() as tmp:
        sig = os.path.join(tmp, "sig")
        with open(sig, "w", encoding="utf-8") as f:
            f.write(signature)
        try:
            r = subprocess.run([keygen, "-Y", "verify", "-f", signers, "-I", PRINCIPAL, "-n", "git", "-s", sig],
                               input=payload.encode(), stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=60)
        except (OSError, subprocess.TimeoutExpired) as e:
            raise Refused("the signature cannot be checked on this system (%s)" % type(e).__name__)
    if r.returncode != 0:
        raise Refused("the signature is not from the author of acme.sh")


def commit_of_tag(tag_json, name, expected, signers, keygen):
    """Check the signed tag object and return the commit it names."""
    payload, signature = verification(tag_json)
    if git_hash(b"tag", (payload + signature).encode()).hexdigest() != expected and \
            git_hash(b"tag", (payload + signature.rstrip("\n") + "\n").encode()).hexdigest() != expected:
        raise Refused("the tag does not match its hash")
    check_signature(payload, signature, signers, keygen)
    if header(payload, "type") != "commit" or header(payload, "tag") != name:
        raise Refused("the signature belongs to another version")
    return sha(header(payload, "object"))


def tree_of_commit(commit_json, expected):
    """Rebuild the raw commit object, check its hash, return the tree."""
    payload, signature = verification(commit_json)
    head, sep, body = payload.partition("\n\n")
    if not sep:
        raise Refused("unexpected git object")
    folded = signature.rstrip("\n").replace("\n", "\n ")
    for end in ("\n ", "", "\n"):
        raw = (head + "\ngpgsig " + folded + end + "\n\n" + body).encode()
        if git_hash(b"commit", raw).hexdigest() == expected:
            return sha(header(payload, "tree"))
    raise Refused("the commit does not match its hash")


def read_archive(path):
    """Return {relative path: (git mode, bytes)} of a release archive."""
    if os.path.getsize(path) > MAX_ARCHIVE:
        raise Refused("the archive is too large")
    files, dirs, total, top = {}, set(), 0, None
    with tarfile.open(path, "r:gz") as tar:
        for n, m in enumerate(tar):
            if n > MAX_FILES:
                raise Refused("the archive has too many files")
            parts = m.name.rstrip("/").split("/")
            if top is None:
                top = parts[0]
            if parts[0] != top or any(p in ("", ".", "..") for p in parts):
                raise Refused("unexpected path in the archive")
            rel = "/".join(parts[1:])
            if m.isdir():
                dirs.add(rel)
                continue
            if not rel or rel in files or rel in dirs:
                raise Refused("unexpected path in the archive")
            if m.issym():
                files[rel] = (b"120000", os.fsencode(m.linkname))
            elif m.isfile():
                total += m.size
                if total > MAX_CONTENT:
                    raise Refused("the archive is too large")
                data = tar.extractfile(m).read()
                if len(data) != m.size:
                    raise Refused("the archive is incomplete")
                files[rel] = (b"100755" if m.mode & 0o100 else b"100644", data)
            else:
                raise Refused("unexpected entry in the archive")
    for rel in files:
        parent = rel
        while "/" in parent:
            parent = parent.rsplit("/", 1)[0]
            if parent in files:
                raise Refused("unexpected path in the archive")
    return files


def tree_hash(files):
    root = {}
    for rel, (mode, data) in files.items():
        parts = rel.split("/")
        node = root
        for p in parts[:-1]:
            node = node.setdefault(p, {})
        node[parts[-1]] = (mode, git_hash(b"blob", data).digest())

    def build(node):
        entries = []
        for name, value in node.items():
            if isinstance(value, dict):
                entries.append((os.fsencode(name), b"40000", build(value).digest()))
            else:
                entries.append((os.fsencode(name),) + value)
        entries.sort(key=lambda e: e[0] + (b"/" if e[1] == b"40000" else b""))
        return git_hash(b"tree", b"".join(mode + b" " + name + b"\0" + h for name, mode, h in entries))

    return build(root).hexdigest()


def unpack(files, out):
    """Write the checked files (no links) into the new folder out."""
    os.mkdir(out, 0o700)
    for rel, (mode, data) in files.items():
        if mode == b"120000":
            continue
        path = os.path.join(out, *rel.split("/"))
        os.makedirs(os.path.dirname(path), exist_ok=True)
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o755 if mode == b"100755" else 0o644)
        with io.open(fd, "wb") as f:
            f.write(data)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--tag", required=True)
    ap.add_argument("--ref", required=True)
    ap.add_argument("--tag-json")
    ap.add_argument("--commit-json")
    ap.add_argument("--archive")
    ap.add_argument("--signers", required=True)
    ap.add_argument("--ssh-keygen", default="ssh-keygen")
    ap.add_argument("--print", choices=("tag", "commit"), dest="show")
    ap.add_argument("--out")
    a = ap.parse_args()
    try:
        tag = tag_hash(load(a.ref))
        if a.show == "tag":
            print(tag)
            return 0
        commit = commit_of_tag(load(a.tag_json), a.tag, tag, a.signers, a.ssh_keygen)
        if a.show == "commit":
            print(commit)
            return 0
        tree = tree_of_commit(load(a.commit_json), commit)
        files = read_archive(a.archive)
        if tree_hash(files) != tree:
            raise Refused("the archive differs from what the author signed")
        if a.out:
            unpack(files, a.out)
    except Refused as e:
        print("Refused: %s." % e)
        return 1
    except Exception as e:  # broken JSON, broken archive, full disk, ...
        print("Refused: the release cannot be read (%s)." % type(e).__name__)
        return 1
    print("Verified: signed by the author of acme.sh, commit %s, tree %s." % (commit, tree))
    return 0


if __name__ == "__main__":
    sys.exit(main())
