#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Independent reference verifier for the vkpkg/0.1 Knowledge Package format.

Phase B / W4 of P0: a second implementation, written from the spec text
(KNOWLEDGE_PACKAGE_SPEC.md v0.3.2, three-stage validation §5) in the Python
standard library only.  It deliberately does not import the fixture builder
(tools/golden/build_fixtures.py) and does not use any third-party module:
Ed25519 verification, RFC 8785 canonicalisation and the ZIP rules are
implemented here from their specifications, so a misreading shared with the
Swift Package Core cannot hide behind a shared library.

Usage:
    python3 tools/vkpkg-verify.py <package.vkpkg>     verify one package (JSON to stdout)
    python3 tools/vkpkg-verify.py --golden           run the whole golden corpus
    python3 tools/vkpkg-verify.py --vectors          run the RFC 8785 vectors
    python3 tools/vkpkg-verify.py --all              golden + vectors

Exit code: 0 when everything passed, 1 otherwise.
"""
from __future__ import annotations

import base64
import binascii
import hashlib
import io
import json
import re
import sys
import zipfile
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]
GOLDEN_DIR = REPO_ROOT / "tools" / "golden"
VECTORS = REPO_ROOT / "tools" / "vectors" / "canonical-json" / "vectors.json"

SPEC_MAJOR = 0

FIXED_FILES = frozenset(
    {
        "manifest.json",
        "overview.md",
        "knowledge/nodes.ndjson",
        "knowledge/relations.ndjson",
        "knowledge/briefs.ndjson",
        "provenance/sources.ndjson",
        "provenance/evidence.ndjson",
        "policy/permissions.json",
        "integrity/checksums.json",
        "integrity/signature.json",
    }
)
INTEGRITY_FILES = frozenset({"integrity/checksums.json", "integrity/signature.json"})

MAX_ENTRIES = 5000
MAX_TOTAL_BYTES = 64 * 1024 * 1024
MAX_LINE_BYTES = 1024 * 1024

ATTACHMENT_PATH = re.compile(r"^attachments/([0-9a-f]{64})/([A-Za-z0-9][A-Za-z0-9._-]*)$")
PATH_RE = re.compile(r"^[A-Za-z0-9._/-]+$")
HEX64 = re.compile(r"^[0-9a-f]{64}$")
NODE_ID = re.compile(r"^n_[a-z0-9]{8,32}$")
RELATION_ID = re.compile(r"^r_[0-9a-f]{64}$")
SOURCE_ID = re.compile(r"^src_[a-z0-9]{16}$")
EVIDENCE_ID = re.compile(r"^ev_[a-z0-9]{4,16}$")
BRIEF_ID = re.compile(r"^b_[a-z0-9]{2,16}$")
SPEC_VERSION = re.compile(r"^vkpkg/(\d+)\.(\d+)$")
PACKAGE_NAME = re.compile(r"^[a-z0-9][a-z0-9._-]{2,63}$")
SEMVER = re.compile(
    r"^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)"
    r"(?:-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?$"
)
DATE = re.compile(r"^\d{4}-\d{2}-\d{2}$")
DATETIME = re.compile(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$")
KEY_ID = re.compile(r"^sha256:[A-Za-z0-9_-]{43}$")
LINEAGE_ID = re.compile(r"^kpl:[0-9a-f]{64}$")
PACKAGE_ID = re.compile(r"^kp:[0-9a-f]{64}$")

NODE_TYPES = {
    "fact", "observation", "conclusion", "rule", "experience",
    "procedure", "question", "explanation", "condition", "topic",
}
EPISTEMIC = {"fact", "claim", "inference", "disputed", "superseded"}
RELATION_KINDS = {
    "derived_from", "supports", "conflicts_with", "supplements", "supersedes",
    "depends_on", "applies_under", "exception_to", "part_of", "same_topic", "qualifies",
}
SYMMETRIC = {"conflicts_with", "supplements", "same_topic"}
BOUNDARIES = {"in_package", "external_package", "undisclosed_private", "unverifiable"}
ROLES = {"from", "to"}
SOURCE_KINDS = {
    "personal_observation", "conversation", "settlement_record", "public_document",
    "public_url", "attached_file", "knowledge_package", "other",
}
DISCLOSURES = {"full", "partial", "withheld"}
ATTESTATIONS = {"publisher_attested", "publicly_sourced", "evidence_attached"}
EVIDENCE_KINDS = {"quote", "observation", "test_result", "review_record", "dataset", "attachment"}
REVIEW_LEVELS = {"independently_reviewed", "reproducibly_verified"}
ATTACHMENT_SCANS = {"scanned", "unscanned_waived"}
PERMISSION_KEYS = {
    "discover", "read", "use", "cite", "derive", "redistribute",
    "commercial_use", "external_model_processing", "model_training",
}
RESTRICTION_KEYS = PERMISSION_KEYS


# ---------------------------------------------------------------------------
# 1. RFC 8785 canonical JSON (own implementation, stdlib only)
# ---------------------------------------------------------------------------

class CanonError(ValueError):
    """KP-JSON-001."""


_SHORT = {'"': '\\"', "\\": "\\\\", "\b": "\\b", "\t": "\\t", "\n": "\\n", "\f": "\\f", "\r": "\\r"}


def _quote_string(value: str) -> str:
    pieces = ['"']
    for ch in value:
        short = _SHORT.get(ch)
        if short is not None:
            pieces.append(short)
        elif ord(ch) < 0x20:
            pieces.append("\\u%04x" % ord(ch))
        else:
            pieces.append(ch)
    pieces.append('"')
    return "".join(pieces)


def canonical_json(value) -> str:
    """RFC 8785 (JCS) for the JSON subset the vkpkg schema uses."""
    if value is None:
        return "null"
    if value is True:
        return "true"
    if value is False:
        return "false"
    if isinstance(value, int):
        return str(value)
    if isinstance(value, float):
        raise CanonError("KP-JSON-001: floating point numbers are not allowed")
    if isinstance(value, str):
        return _quote_string(value)
    if isinstance(value, list):
        return "[" + ",".join(canonical_json(item) for item in value) + "]"
    if isinstance(value, dict):
        for key in value:
            if not isinstance(key, str):
                raise CanonError("KP-JSON-001: object keys must be strings")
        parts = []
        for key in sorted(value, key=lambda k: k.encode("utf-16-be")):
            parts.append(_quote_string(key) + ":" + canonical_json(value[key]))
        return "{" + ",".join(parts) + "}"
    raise CanonError("KP-JSON-001: unsupported JSON value %r" % type(value).__name__)


def canonical_bytes(value) -> bytes:
    return canonical_json(value).encode("utf-8")


def sha256_hex(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def _no_float(_text: str):
    raise CanonError("KP-JSON-001: float literal in a schema that defines no float")


def _no_constant(name: str):
    raise CanonError("KP-JSON-001: JSON constant %s is not allowed" % name)


def _pairs(pairs):
    out = {}
    for key, value in pairs:
        if key in out:
            raise CanonError("KP-JSON-001: duplicate object key %r" % key)
        out[key] = value
    return out


def parse_json(data: bytes, *, require_object: bool = True):
    """Strict JSON: UTF-8, no BOM, no duplicate keys, no NaN/Infinity, no floats."""
    if data.startswith(b"\xef\xbb\xbf"):
        raise CanonError("KP-JSON-001: UTF-8 BOM")
    try:
        text = data.decode("utf-8")
    except UnicodeDecodeError:
        raise CanonError("KP-JSON-001: invalid UTF-8")
    try:
        value = json.loads(
            text, object_pairs_hook=_pairs, parse_float=_no_float, parse_constant=_no_constant
        )
    except CanonError:
        raise
    except Exception as exc:  # ValueError / json.JSONDecodeError
        raise CanonError("KP-JSON-001: %s" % exc)
    if require_object and not isinstance(value, dict):
        raise CanonError("KP-JSON-001: top-level value must be an object")
    return value


# ---------------------------------------------------------------------------
# 2. Ed25519 verification (RFC 8032, pure Python, stdlib only)
# ---------------------------------------------------------------------------

_ED_P = 2 ** 255 - 19
_ED_L = 2 ** 252 + 27742317777372353535851937790883648493
_ED_D = -121665 * pow(121666, _ED_P - 2, _ED_P) % _ED_P
_ED_I = pow(2, (_ED_P - 1) // 4, _ED_P)


def _ed_xrecover(y: int) -> int:
    xx = (y * y - 1) * pow(_ED_D * y * y + 1, _ED_P - 2, _ED_P) % _ED_P
    x = pow(xx, (_ED_P + 3) // 8, _ED_P)
    if (x * x - xx) % _ED_P != 0:
        x = x * _ED_I % _ED_P
    if (x * x - xx) % _ED_P != 0:
        raise ValueError("not a point")
    if x % 2 != 0:
        x = _ED_P - x
    return x


_ED_BY = 4 * pow(5, _ED_P - 2, _ED_P) % _ED_P
_ED_B = (_ed_xrecover(_ED_BY), _ED_BY)


def _ed_add(p, q):
    x1, y1 = p
    x2, y2 = q
    x3 = (x1 * y2 + x2 * y1) * pow(1 + _ED_D * x1 * x2 * y1 * y2, _ED_P - 2, _ED_P) % _ED_P
    y3 = (y1 * y2 + x1 * x2) * pow(1 - _ED_D * x1 * x2 * y1 * y2, _ED_P - 2, _ED_P) % _ED_P
    return (x3, y3)


def _ed_mul(p, n: int):
    q = (0, 1)
    while n:
        if n & 1:
            q = _ed_add(q, p)
        p = _ed_add(p, p)
        n >>= 1
    return q


def _ed_decode_point(b: bytes):
    if len(b) != 32:
        raise ValueError("bad point length")
    y = int.from_bytes(b, "little") & ((1 << 255) - 1)
    if y >= _ED_P:
        raise ValueError("bad y")
    x = _ed_xrecover(y)
    sign = b[31] >> 7
    if x % 2 != sign:
        x = _ED_P - x
    if (-x * x + y * y - 1 - _ED_D * x * x * y * y) % _ED_P != 0:
        raise ValueError("not on the curve")
    return (x, y)


def ed25519_verify(public_key: bytes, message: bytes, signature: bytes) -> bool:
    if len(public_key) != 32 or len(signature) != 64:
        return False
    try:
        a = _ed_decode_point(public_key)
        r = _ed_decode_point(signature[:32])
    except ValueError:
        return False
    s = int.from_bytes(signature[32:], "little")
    if s >= _ED_L:
        return False
    h = int.from_bytes(hashlib.sha512(signature[:32] + public_key + message).digest(), "little") % _ED_L
    lhs = _ed_mul(_ED_B, s)
    rhs = _ed_add(r, _ed_mul(a, h))
    return lhs == rhs


def sha_bytes(data: bytes) -> bytes:
    return hashlib.sha256(data).digest()


def b64url_nopad(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).decode("ascii").rstrip("=")


# ---------------------------------------------------------------------------
# 3. Result plumbing
# ---------------------------------------------------------------------------

class Reject(Exception):
    def __init__(self, code: str, detail: str = ""):
        super().__init__(code)
        self.code = code
        self.detail = detail


_CURRENT_STAGE = "bootstrap"


def fail(code: str, detail: str = ""):
    raise Reject(code, detail)


def _enum_check(value, allowed, at: str, what: str):
    if not isinstance(value, str):
        fail("KP-SCHEMA-001", "%s: %s must be a string" % (at, what))
    if value not in allowed:
        fail("KP-SCHEMA-002", "%s: %s %r is not in the vocabulary" % (at, what, value))


# ---------------------------------------------------------------------------
# 4. Stage 1 — container (bootstrap)
# ---------------------------------------------------------------------------

def _valid_path(name: str) -> bool:
    raw = name
    if raw.endswith("/"):
        raw = raw[:-1]  # directory entry: the trailing slash is allowed
        if raw == "":
            return False
    if not raw or not PATH_RE.match(raw):
        return False
    parts = raw.split("/")
    if any(part in ("", ".", "..") for part in parts):
        return False
    return True


class Archive:
    """The validated byte image of a package: path -> bytes."""

    def __init__(self, files: dict, attachments: list):
        self.files = files
        self.attachments = attachments  # sorted list of attachment paths


def read_archive(data: bytes) -> Archive:
    if data[:4] != b"PK\x03\x04" and data[:4] != b"PK\x05\x06":
        fail("KP-STRUCT-001", "not a ZIP archive")
    try:
        zf = zipfile.ZipFile(io.BytesIO(data))
    except Exception as exc:
        fail("KP-STRUCT-001", "ZIP cannot be opened: %s" % exc)
    with zf:
        infos = zf.infolist()

        if len(infos) > MAX_ENTRIES:
            fail("KP-STRUCT-003", "entry count %d exceeds %d" % (len(infos), MAX_ENTRIES))
        if sum(info.file_size for info in infos) > MAX_TOTAL_BYTES:
            fail("KP-STRUCT-003", "total uncompressed size exceeds 64 MiB")

        seen = {}
        for info in infos:
            name = info.filename
            if not _valid_path(name):
                fail("KP-STRUCT-002", "illegal entry path %r" % name)
            low = name.lower()
            if low in seen:
                fail("KP-STRUCT-002", "duplicate entry (case-insensitive) %r" % name)
            seen[low] = name
            if info.flag_bits & 0x1:
                fail("KP-STRUCT-001", "encrypted entry %r" % name)

        files = {}
        attachments = []
        for info in infos:
            name = info.filename
            if name.endswith("/"):
                continue  # directory entry: allowed, not part of checksums
            try:
                payload = zf.read(info)
            except zipfile.BadZipFile as exc:
                text = str(exc)
                if "CRC" in text or "header" in text or "directory" in text:
                    fail("KP-STRUCT-006", "%s: %s" % (name, text))
                fail("KP-STRUCT-001", "%s: %s" % (name, text))
            except Exception as exc:
                fail("KP-STRUCT-001", "%s: %s" % (name, exc))
            if len(payload) != info.file_size:
                fail("KP-STRUCT-006", "%s: actual size %d != declared %d" % (name, len(payload), info.file_size))
            m = ATTACHMENT_PATH.match(name)
            if name in FIXED_FILES:
                pass
            elif m:
                if sha256_hex(payload) != m.group(1):
                    fail("KP-STRUCT-005", "%s: sha256 segment does not match the bytes" % name)
                attachments.append(name)
            else:
                fail("KP-STRUCT-004", "path outside the whitelist: %r" % name)
            if name.endswith(".ndjson"):
                longest = max((len(line) for line in payload.split(b"\n")), default=0)
                if longest > MAX_LINE_BYTES:
                    fail("KP-STRUCT-003", "%s: line of %d bytes exceeds 1 MiB" % (name, longest))
            files[name] = payload

        for name in FIXED_FILES:
            if name not in files:
                fail("KP-STRUCT-004", "required file missing: %s" % name)
        return Archive(files, sorted(attachments))


# ---------------------------------------------------------------------------
# 5. Stage 2 — integrity, digest, signature, lineage identity
# ---------------------------------------------------------------------------

def _as_dict(value, code, what):
    if not isinstance(value, dict):
        fail(code, "%s must be an object" % what)
    return value


def _as_list(value, code, what):
    if not isinstance(value, list):
        fail(code, "%s must be an array" % what)
    return value


def _as_str(value, code, what, *, nullable=False):
    if value is None and nullable:
        return None
    if not isinstance(value, str):
        fail(code, "%s must be a string" % what)
    return value


def _as_bool(value, code, what):
    if not isinstance(value, bool):
        fail(code, "%s must be a boolean" % what)
    return value


def _as_int(value, code, what):
    if isinstance(value, bool) or not isinstance(value, int):
        fail(code, "%s must be an integer" % what)
    return value


def is_strict_semver(text: str) -> bool:
    if not SEMVER.match(text):
        return False
    # no leading zeros are already enforced by the regex; reject empty parts
    return True


class Bootstrap:
    def __init__(self, archive: Archive):
        self.archive = archive
        self.manifest = {}
        self.checksums = {}
        self.signature = {}
        self.digest_hex = ""
        self.key_id = ""
        self.public_key = b""


def stage_bootstrap(archive: Archive) -> Bootstrap:
    boot = Bootstrap(archive)

    # --- manifest.json (bootstrap reads only the fields it needs) ---
    try:
        manifest = parse_json(archive.files["manifest.json"])
    except CanonError as exc:
        fail("KP-JSON-001", "manifest.json: %s" % exc)
    boot.manifest = manifest

    sv = manifest.get("spec_version")
    if not isinstance(sv, str):
        fail("KP-SCHEMA-001", "manifest.spec_version missing")
    m = SPEC_VERSION.match(sv)
    if not m:
        fail("KP-SCHEMA-005", "unrecognised spec_version %r" % sv)
    if int(m.group(1)) != SPEC_MAJOR:
        fail("KP-SCHEMA-005", "spec_version major %s is not supported (only 0.x)" % m.group(1))

    publisher = manifest.get("publisher")
    if not isinstance(publisher, dict):
        fail("KP-SCHEMA-001", "manifest.publisher missing")
    key_id = publisher.get("key_id")
    pub_b64 = publisher.get("public_key")
    if not isinstance(key_id, str) or not isinstance(pub_b64, str):
        fail("KP-SCHEMA-001", "manifest.publisher.key_id / public_key missing")
    try:
        public_key = base64.b64decode(pub_b64.encode("ascii"), validate=True)
    except (binascii.Error, ValueError):
        fail("KP-SIG-003", "publisher.public_key is not valid base64")
    if len(public_key) != 32:
        fail("KP-SIG-003", "publisher.public_key is not a 32-byte Ed25519 key")
    boot.key_id = key_id
    boot.public_key = public_key

    return boot


def stage_integrity(archive: Archive, boot: Bootstrap) -> None:
    # --- integrity files ---
    try:
        checksums = parse_json(archive.files["integrity/checksums.json"])
    except CanonError as exc:
        fail("KP-JSON-001", "integrity/checksums.json: %s" % exc)
    try:
        signature = parse_json(archive.files["integrity/signature.json"])
    except CanonError as exc:
        fail("KP-JSON-001", "integrity/signature.json: %s" % exc)
    boot.checksums = checksums
    boot.signature = signature

    # --- checksums cover exactly the non-integrity files ---
    if checksums.get("algorithm") != "sha256":
        fail("KP-INTEGRITY-001", "checksums.algorithm must be sha256")
    files = checksums.get("files")
    if not isinstance(files, dict):
        fail("KP-INTEGRITY-001", "checksums.files missing")
    covered = set(archive.files) - INTEGRITY_FILES
    if set(files) != covered:
        missing = covered - set(files)
        extra = set(files) - covered
        fail(
            "KP-INTEGRITY-001",
            "checksums set mismatch (missing=%s extra=%s)" % (sorted(missing), sorted(extra)),
        )
    for path, expected_hex in files.items():
        if not isinstance(expected_hex, str) or not HEX64.match(expected_hex):
            fail("KP-INTEGRITY-001", "checksums entry for %s is not 64 hex" % path)
        if sha256_hex(archive.files[path]) != expected_hex:
            fail("KP-INTEGRITY-001", "%s: sha256 differs from checksums" % path)

    # --- package digest = sha256(RFC8785(checksums object)) ---
    boot.digest_hex = sha256_hex(canonical_bytes(checksums))

    # --- signature.json ---
    sig = signature
    if sig.get("alg") != "ed25519":
        fail("KP-SIG-001", "signature.alg is not ed25519")
    if sig.get("signed_digest") != "sha256:" + boot.digest_hex:
        fail("KP-INTEGRITY-002", "signature.signed_digest does not match the recomputed digest")
    if sig.get("key_id") != boot.key_id:
        fail("KP-SIG-003", "signature.key_id differs from manifest.publisher.key_id")
    fingerprint = "sha256:" + b64url_nopad(hashlib.sha256(boot.public_key).digest())
    if boot.key_id != fingerprint:
        fail("KP-SIG-003", "key_id is not the fingerprint of publisher.public_key")
    try:
        sig_bytes = base64.b64decode(sig.get("signature", "").encode("ascii"), validate=True)
    except Exception:
        fail("KP-SIG-002", "signature is not valid base64")
    if len(sig_bytes) != 64:
        fail("KP-SIG-002", "signature is not 64 bytes")
    message = ("vkpkg/0.1\nsha256:" + boot.digest_hex).encode("utf-8")
    if not ed25519_verify(boot.public_key, message, sig_bytes):
        fail("KP-SIG-002", "Ed25519 signature verification failed")

    # --- lineage identity (KP-SCHEMA-008 lives in this stage) ---
    root_key = (boot.manifest.get("publisher") or {}).get("lineage_root_key_id")
    if root_key is not None:
        fail("KP-SCHEMA-006", "publisher.lineage_root_key_id must not appear in P0")
    if not isinstance(boot.manifest.get("package_name"), str) or not PACKAGE_NAME.match(boot.manifest["package_name"]):
        fail("KP-SCHEMA-001", "manifest.package_name is missing or malformed")
    lineage = boot.manifest.get("package_lineage_id")
    if not isinstance(lineage, str):
        fail("KP-SCHEMA-001", "manifest.package_lineage_id missing")
    expected_lineage = "kpl:" + sha256_hex(
        ("vkpkg-lineage\n" + boot.key_id + "\n" + boot.manifest["package_name"]).encode("utf-8")
    )
    if lineage != expected_lineage:
        fail("KP-SCHEMA-008", "package_lineage_id does not match lineage_root_key_id + package_name")


# ---------------------------------------------------------------------------
# 6. Stage 3 — business schema
# ---------------------------------------------------------------------------

def _reject_unknown(obj: dict, allowed: set, where: str):
    for key in obj:
        if key in allowed:
            continue
        if key.startswith("x_"):
            continue
        fail("KP-SCHEMA-006", "%s: unknown field %r" % (where, key))


def _ndjson(data: bytes, where: str):
    """Parse an NDJSON payload: LF-terminated lines, no blank lines, one object each."""
    if data and not data.endswith(b"\n"):
        fail("KP-SCHEMA-001", "%s: last line is not LF-terminated" % where)
    if b"\r" in data:
        fail("KP-SCHEMA-001", "%s: CR is not allowed in NDJSON" % where)
    rows = []
    if not data:
        return rows
    for index, line in enumerate(data.split(b"\n")[:-1]):
        if line == b"":
            fail("KP-SCHEMA-001", "%s: blank line at %d" % (where, index + 1))
        try:
            value = parse_json(line)
        except CanonError as exc:
            fail("KP-SCHEMA-001", "%s:%d: %s" % (where, index + 1, exc))
        rows.append(value)
    return rows


def _len_le(text: str, limit: int):
    return len(text.encode("utf-8")) <= limit


def _check_nodes(rows, where="nodes"):
    out = []
    for index, node in enumerate(rows):
        at = "%s[%d]" % (where, index)
        _reject_unknown(
            node,
            {
                "node_id", "revision", "node_type", "title", "content", "epistemic_status",
                "applicability", "keywords", "provenance_refs", "evidence_refs",
                "parent_topic", "conflict", "withheld_basis", "created_at", "updated_at",
                "content_sha256",
            },
            at,
        )
        for required in ("node_id", "revision", "node_type", "title", "content",
                         "epistemic_status", "content_sha256"):
            if required not in node or node[required] is None:
                fail("KP-SCHEMA-001", "%s: missing required field %s" % (at, required))
        node_id = _as_str(node["node_id"], "KP-SCHEMA-001", at + ".node_id")
        if not NODE_ID.match(node_id):
            fail("KP-SCHEMA-001", "%s: malformed node_id %r" % (at, node_id))
        _as_int(node["revision"], "KP-SCHEMA-001", at + ".revision")
        if node["revision"] < 1:
            fail("KP-SCHEMA-001", "%s: revision must be >= 1" % at)
        _enum_check(node["node_type"], NODE_TYPES, at, "node_type")
        _enum_check(node["epistemic_status"], EPISTEMIC, at, "epistemic_status")
        title = _as_str(node["title"], "KP-SCHEMA-001", at + ".title")
        content = _as_str(node["content"], "KP-SCHEMA-001", at + ".content")
        if not _len_le(title, 512):
            fail("KP-SCHEMA-001", "%s: title exceeds 512 bytes" % at)
        if content == "" or not _len_le(content, 65536):
            fail("KP-SCHEMA-001", "%s: content empty or exceeds 65536 bytes" % at)
        app = node.get("applicability")
        if app is not None:
            _as_dict(app, "KP-SCHEMA-001", at + ".applicability")
            _reject_unknown(app, {"domain", "conditions", "exclusions"}, at + ".applicability")
        for key in ("keywords", "provenance_refs", "evidence_refs"):
            if key in node and node[key] is not None:
                _as_list(node[key], "KP-SCHEMA-001", at + "." + key)
        for key in ("conflict", "withheld_basis"):
            if key in node and node[key] is not None:
                _as_bool(node[key], "KP-SCHEMA-001", at + "." + key)
        parent = node.get("parent_topic")
        if parent is not None:
            _as_str(parent, "KP-SCHEMA-001", at + ".parent_topic")
        cs = _as_str(node["content_sha256"], "KP-SCHEMA-001", at + ".content_sha256")
        if not HEX64.match(cs):
            fail("KP-SCHEMA-001", "%s: content_sha256 is not 64 hex" % at)
        body = {
            "node_type": node["node_type"],
            "title": title,
            "content": content,
            "epistemic_status": node["epistemic_status"],
            "applicability": app,
        }
        if sha256_hex(canonical_bytes(body)) != cs:
            fail("KP-SCHEMA-001", "%s: content_sha256 does not match the node fields" % at)
        out.append(node)
    return out


def _check_relations(rows, node_ids, where="relations"):
    out = []
    for index, rel in enumerate(rows):
        at = "%s[%d]" % (where, index)
        _reject_unknown(
            rel,
            {"relation_id", "kind", "from", "to", "external", "unresolved", "boundary",
             "evidence", "x_local_kind"},
            at,
        )
        for required in ("relation_id", "kind", "boundary"):
            if required not in rel or rel[required] is None:
                fail("KP-SCHEMA-001", "%s: missing required field %s" % (at, required))
        rid = _as_str(rel["relation_id"], "KP-SCHEMA-001", at + ".relation_id")
        if not RELATION_ID.match(rid):
            fail("KP-SCHEMA-001", "%s: malformed relation_id" % at)
        kind = rel["kind"]
        _enum_check(kind, RELATION_KINDS, at, "kind")
        boundary = rel["boundary"]
        _enum_check(boundary, BOUNDARIES, at, "boundary")
        frm = rel.get("from")
        to = rel.get("to")
        external = rel.get("external")
        unresolved = rel.get("unresolved")
        if frm is not None:
            frm = _as_str(frm, "KP-SCHEMA-001", at + ".from")
        if to is not None:
            to = _as_str(to, "KP-SCHEMA-001", at + ".to")
        evidence = rel.get("evidence")
        if evidence is not None:
            evidence = _as_str(evidence, "KP-SCHEMA-001", at + ".evidence")
            if not _len_le(evidence, 2000):
                fail("KP-SCHEMA-001", "%s: evidence exceeds 2000 bytes" % at)

        if boundary == "in_package":
            if frm is None or to is None:
                fail("KP-REL-003", "%s: in_package needs both endpoints" % at)
            if external is not None or unresolved is not None:
                fail("KP-REL-003", "%s: in_package cannot carry external/unresolved" % at)
            if frm == to:
                fail("KP-REL-005", "%s: self-loop" % at)
            if frm not in node_ids or to not in node_ids:
                fail("KP-SCHEMA-003", "%s: endpoint is not a node of this package" % at)
            if kind in SYMMETRIC and to.encode("utf-8") < frm.encode("utf-8"):
                fail("KP-REL-005", "%s: symmetric relation not normalised (from > to)" % at)
            if frm == to:
                fail("KP-REL-005", "%s: self-loop" % at)
        elif boundary == "external_package":
            if (frm is None) == (to is None):
                fail("KP-REL-003", "%s: external_package needs exactly one null endpoint" % at)
            if unresolved is not None:
                fail("KP-REL-003", "%s: external_package cannot carry unresolved" % at)
            if not isinstance(external, dict):
                fail("KP-REL-003", "%s: external_package needs external" % at)
            role = external.get("role")
            if role not in ROLES:
                fail("KP-REL-003", "%s: external.role %r" % (at, role))
            expect_role = "from" if frm is None else "to"
            if role != expect_role:
                fail("KP-REL-003", "%s: external.role %r does not match the null endpoint" % (at, role))
            target_ref = external.get("target_ref")
            if not isinstance(target_ref, str) or not _len_le(target_ref, 200):
                fail("KP-REL-003", "%s: external.target_ref missing or too long" % at)
            if not target_ref.startswith("kp:") or "#" not in target_ref:
                fail("KP-REL-003", "%s: external.target_ref must be kp:<digest>#<node>@<rev>" % at)
            present = frm if frm is not None else to
            if present not in node_ids:
                fail("KP-SCHEMA-003", "%s: present endpoint is not a package node" % at)
        else:  # undisclosed_private | unverifiable
            if (frm is None) == (to is None):
                fail("KP-REL-003", "%s: %s needs exactly one null endpoint" % (at, boundary))
            if external is not None:
                fail("KP-REL-003", "%s: %s cannot carry external" % (at, boundary))
            if not isinstance(unresolved, dict) or unresolved.get("role") not in ROLES:
                fail("KP-REL-003", "%s: %s needs unresolved.role" % (at, boundary))
            expect_role = "from" if frm is None else "to"
            if unresolved.get("role") != expect_role:
                fail("KP-REL-003", "%s: unresolved.role does not match the null endpoint" % at)
            present = frm if frm is not None else to
            if present not in node_ids:
                fail("KP-SCHEMA-003", "%s: present endpoint is not a package node" % at)
            rel["_hidden_key"] = (present, kind, unresolved["role"])
        out.append(rel)

    # duplicate relations: relation_id, (from,to,kind) in_package, hidden dedup key
    seen_ids = set()
    seen_inpackage = set()
    seen_hidden = set()
    for rel in out:
        rid = rel["relation_id"]
        if rid in seen_ids:
            fail("KP-SCHEMA-004", "duplicate relation_id %s" % rid)
        seen_ids.add(rid)
        if rel["boundary"] == "in_package":
            key = (rel["from"], rel["to"], rel["kind"])
            if key in seen_inpackage:
                fail("KP-SCHEMA-004", "duplicate in_package relation %r" % (key,))
            seen_inpackage.add(key)
        elif "_hidden_key" in rel:
            key = rel.pop("_hidden_key")
            if key in seen_hidden:
                fail("KP-REL-004", "duplicate hidden relation %r" % (key,))
            seen_hidden.add(key)
    return out


def _check_sources(rows, where="sources"):
    out = []
    for index, src in enumerate(rows):
        at = "%s[%d]" % (where, index)
        _reject_unknown(
            src,
            {"source_id", "source_kind", "title", "locator", "disclosure", "attestation",
             "observed_at", "sha256", "note"},
            at,
        )
        for required in ("source_id", "source_kind", "title", "disclosure", "attestation"):
            if required not in src or src[required] is None:
                fail("KP-SCHEMA-001", "%s: missing required field %s" % (at, required))
        sid = _as_str(src["source_id"], "KP-SCHEMA-001", at + ".source_id")
        if not SOURCE_ID.match(sid):
            fail("KP-SCHEMA-001", "%s: malformed source_id %r" % (at, sid))
        _enum_check(src["source_kind"], SOURCE_KINDS, at, "source_kind")
        _enum_check(src["disclosure"], DISCLOSURES, at, "disclosure")
        _enum_check(src["attestation"], ATTESTATIONS, at, "attestation")
        for key, limit in (("title", 512), ("locator", 2048), ("note", 1024)):
            value = src.get(key)
            if value is not None:
                value = _as_str(value, "KP-SCHEMA-001", at + "." + key)
                if not _len_le(value, limit):
                    fail("KP-SCHEMA-001", "%s: %s exceeds %d bytes" % (at, key, limit))
        if src["disclosure"] == "withheld":
            for key in ("locator", "sha256", "note"):
                if src.get(key) is not None:
                    fail("KP-SCHEMA-001", "%s: disclosure=withheld requires %s to be null" % (at, key))
        observed = src.get("observed_at")
        if observed is not None and not (isinstance(observed, str) and DATE.match(observed)):
            fail("KP-SCHEMA-001", "%s: observed_at must be YYYY-MM-DD" % at)
        out.append(src)
    return out


def _check_evidence(rows, source_ids, archive_files, where="evidence"):
    out = []
    for index, ev in enumerate(rows):
        at = "%s[%d]" % (where, index)
        _reject_unknown(
            ev,
            {"evidence_id", "source_id", "kind", "claim", "quote", "quote_sha256", "locator",
             "recorded_at", "method", "attachment", "attachment_scan", "reviews"},
            at,
        )
        for required in ("evidence_id", "source_id", "kind", "claim", "recorded_at"):
            if required not in ev or ev[required] is None:
                fail("KP-SCHEMA-001", "%s: missing required field %s" % (at, required))
        eid = _as_str(ev["evidence_id"], "KP-SCHEMA-001", at + ".evidence_id")
        if not EVIDENCE_ID.match(eid):
            fail("KP-SCHEMA-001", "%s: malformed evidence_id %r" % (at, eid))
        _enum_check(ev["kind"], EVIDENCE_KINDS, at, "kind")
        if ev["source_id"] not in source_ids:
            fail("KP-SCHEMA-003", "%s: source_id %r is not in sources" % (at, ev["source_id"]))
        claim = _as_str(ev["claim"], "KP-SCHEMA-001", at + ".claim")
        if not _len_le(claim, 1024):
            fail("KP-SCHEMA-001", "%s: claim exceeds 1024 bytes" % at)
        quote = ev.get("quote")
        if quote is not None:
            quote = _as_str(quote, "KP-SCHEMA-001", at + ".quote")
            if not _len_le(quote, 8192):
                fail("KP-SCHEMA-001", "%s: quote exceeds 8192 bytes" % at)
        qsha = ev.get("quote_sha256")
        if quote:
            if not isinstance(qsha, str) or not HEX64.match(qsha):
                fail("KP-SCHEMA-001", "%s: quote_sha256 is required when quote is set" % at)
            if sha256_hex(quote.encode("utf-8")) != qsha:
                fail("KP-SCHEMA-001", "%s: quote_sha256 does not match quote" % at)
        elif qsha is not None:
            fail("KP-SCHEMA-001", "%s: quote_sha256 must be null when quote is null" % at)
        recorded = ev["recorded_at"]
        if not (isinstance(recorded, str) and DATE.match(recorded)):
            fail("KP-SCHEMA-001", "%s: recorded_at must be YYYY-MM-DD" % at)

        attachment = ev.get("attachment")
        scan = ev.get("attachment_scan")
        if attachment is not None:
            attachment = _as_str(attachment, "KP-SCHEMA-001", at + ".attachment")
            if attachment not in archive_files:
                fail("KP-SCHEMA-003", "%s: attachment %r is not in the archive" % (at, attachment))
            if scan not in ATTACHMENT_SCANS:
                fail("KP-SCHEMA-001", "%s: attachment_scan must be scanned|unscanned_waived" % at)
        elif scan is not None:
            fail("KP-SCHEMA-001", "%s: attachment_scan must be null when attachment is null" % at)

        reviews = ev.get("reviews", [])
        _as_list(reviews, "KP-SCHEMA-001", at + ".reviews")
        if len(reviews) > 16:
            fail("KP-SCHEMA-001", "%s: too many reviews" % at)
        for review in reviews:
            _as_dict(review, "KP-SCHEMA-001", at + ".reviews[]")
            _reject_unknown(review, {"level", "by", "scope", "at"}, at + ".reviews[]")
            for key in ("level", "by", "scope", "at"):
                if key not in review or review[key] is None:
                    fail("KP-SCHEMA-001", "%s: review missing %s" % (at, key))
            _enum_check(review["level"], REVIEW_LEVELS, at, "review.level")
        out.append(ev)
    return out


def _check_briefs(rows, node_ids, where="briefs"):
    out = []
    for index, brief in enumerate(rows):
        at = "%s[%d]" % (where, index)
        _reject_unknown(brief, {"brief_id", "node_refs", "text", "lang"}, at)
        for required in ("brief_id", "node_refs", "text", "lang"):
            if required not in brief or brief[required] is None:
                fail("KP-SCHEMA-001", "%s: missing required field %s" % (at, required))
        bid = _as_str(brief["brief_id"], "KP-SCHEMA-001", at + ".brief_id")
        if not BRIEF_ID.match(bid):
            fail("KP-SCHEMA-001", "%s: malformed brief_id %r" % (at, bid))
        refs = _as_list(brief["node_refs"], "KP-SCHEMA-001", at + ".node_refs")
        if len(refs) > 8:
            fail("KP-SCHEMA-001", "%s: node_refs has %d entries (max 8)" % (at, len(refs)))
        for ref in refs:
            if ref not in node_ids:
                fail("KP-SCHEMA-003", "%s: node_refs %r is not a package node" % (at, ref))
        text = _as_str(brief["text"], "KP-SCHEMA-001", at + ".text")
        if not _len_le(text, 1024):
            fail("KP-SCHEMA-001", "%s: text exceeds 1024 bytes" % at)
        out.append(brief)
    return out


def _check_policy(policy: dict, where="policy/permissions.json"):
    _reject_unknown(
        policy,
        {"policy_version", "permissions", "citation_required", "attribution_text",
         "terms_text", "expires_at", "inherited_restrictions"},
        where,
    )
    for required in ("policy_version", "permissions", "citation_required", "attribution_text"):
        if required not in policy or policy[required] is None:
            fail("KP-POLICY-001", "%s: missing required field %s" % (where, required))
    if isinstance(policy["policy_version"], bool) or policy["policy_version"] != 1:
        fail("KP-POLICY-001", "%s: policy_version must be 1" % where)
    perms = policy["permissions"]
    if not isinstance(perms, dict):
        fail("KP-POLICY-001", "%s: permissions must be an object" % where)
    if set(perms) != PERMISSION_KEYS:
        fail("KP-POLICY-001", "%s: permissions must have exactly the 9 keys" % where)
    for key, value in perms.items():
        if not isinstance(value, bool):
            fail("KP-POLICY-001", "%s: permissions.%s must be boolean" % (where, key))
    _as_bool(policy["citation_required"], "KP-POLICY-001", where + ".citation_required")
    attribution = _as_str(policy["attribution_text"], "KP-POLICY-001", where + ".attribution_text")
    if not _len_le(attribution, 512):
        fail("KP-POLICY-001", "%s: attribution_text exceeds 512 bytes" % where)
    terms = policy.get("terms_text")
    if terms is not None:
        terms = _as_str(terms, "KP-POLICY-001", where + ".terms_text")
        if not _len_le(terms, 32 * 1024):
            fail("KP-POLICY-001", "%s: terms_text exceeds 32 KiB" % where)
    expires = policy.get("expires_at")
    if expires is not None and not (isinstance(expires, str) and DATETIME.match(expires)):
        fail("KP-POLICY-001", "%s: expires_at must be RFC3339 UTC" % where)
    restrictions = policy.get("inherited_restrictions", [])
    _as_list(restrictions, "KP-POLICY-001", where + ".inherited_restrictions")
    for item in restrictions:
        _as_dict(item, "KP-POLICY-001", where + ".inherited_restrictions[]")
        _reject_unknown(item, {"source_ref", "restriction", "value"}, where + ".inherited_restrictions[]")
        if not isinstance(item.get("source_ref"), str) or not item.get("source_ref"):
            fail("KP-POLICY-001", "%s: restriction source_ref missing" % where)
        restriction = item.get("restriction")
        if restriction not in RESTRICTION_KEYS:
            fail("KP-POLICY-001", "%s: restriction %r" % (where, restriction))
        if item.get("value") is not False:
            fail("KP-POLICY-001", "%s: restriction value must be false" % where)
        if perms.get(restriction) is True:
            fail("KP-POLICY-002", "%s: %s=true contradicts an inherited restriction" % (where, restriction))
    if perms.get("read") is False:
        fail("KP-POLICY-003", "the publisher did not grant read (permissions.read=false)")
    return policy


def stage_schema(archive: Archive, boot: Bootstrap) -> dict:
    manifest = boot.manifest

    # manifest fields the schema stage owns
    _reject_unknown(
        manifest,
        {"spec_version", "package_name", "package_version", "package_lineage_id", "title",
         "summary", "language", "created_at", "publisher", "lineage", "counts", "withheld",
         "retracted_nodes", "entry", "policy_ref", "x_extensions"},
        "manifest",
    )
    if not isinstance(manifest.get("package_version"), str) or not SEMVER.match(manifest["package_version"]):
        fail("KP-SCHEMA-001", "manifest.package_version is not SemVer")
    for key in ("title", "summary", "language", "created_at"):
        if not isinstance(manifest.get(key), str) or not manifest[key]:
            fail("KP-SCHEMA-001", "manifest.%s missing" % key)
    if manifest["created_at"] and not DATETIME.match(manifest["created_at"]):
        fail("KP-SCHEMA-001", "manifest.created_at is not RFC3339 UTC")

    publisher = manifest.get("publisher") or {}
    _reject_unknown(publisher, {"key_id", "public_key", "display_name", "contact", "lineage_root_key_id"}, "publisher")

    nodes_rows = _ndjson(archive.files["knowledge/nodes.ndjson"], "knowledge/nodes.ndjson")
    relations_rows = _ndjson(archive.files["knowledge/relations.ndjson"], "knowledge/relations.ndjson")
    briefs_rows = _ndjson(archive.files["knowledge/briefs.ndjson"], "knowledge/briefs.ndjson")
    sources_rows = _ndjson(archive.files["provenance/sources.ndjson"], "provenance/sources.ndjson")
    evidence_rows = _ndjson(archive.files["provenance/evidence.ndjson"], "provenance/evidence.ndjson")

    nodes = _check_nodes(nodes_rows)
    node_ids = set()
    for node in nodes:
        if node["node_id"] in node_ids:
            fail("KP-SCHEMA-004", "duplicate node_id %s" % node["node_id"])
        node_ids.add(node["node_id"])
    for node in nodes:
        parent = node.get("parent_topic")
        if parent is not None:
            if parent not in node_ids:
                fail("KP-SCHEMA-003", "parent_topic %r is not a package node" % parent)
            if next(n for n in nodes if n["node_id"] == parent)["node_type"] != "topic":
                fail("KP-SCHEMA-003", "parent_topic %r is not a topic node" % parent)

    sources = _check_sources(sources_rows)
    source_ids = set()
    for source in sources:
        if source["source_id"] in source_ids:
            fail("KP-SCHEMA-004", "duplicate source_id %s" % source["source_id"])
        source_ids.add(source["source_id"])

    evidence = _check_evidence(evidence_rows, source_ids, set(archive.files))
    evidence_ids = set()
    for ev in evidence:
        if ev["evidence_id"] in evidence_ids:
            fail("KP-SCHEMA-004", "duplicate evidence_id %s" % ev["evidence_id"])
        evidence_ids.add(ev["evidence_id"])

    for node in nodes:
        for ref in node.get("provenance_refs") or []:
            if ref not in source_ids:
                fail("KP-SCHEMA-003", "node %s: provenance_ref %r is not in sources" % (node["node_id"], ref))
        for ref in node.get("evidence_refs") or []:
            if ref not in evidence_ids:
                fail("KP-SCHEMA-003", "node %s: evidence_ref %r is not in evidence" % (node["node_id"], ref))

    # retracted nodes must not also be present
    retracted = manifest.get("retracted_nodes") or []
    _as_list(retracted, "KP-SCHEMA-001", "manifest.retracted_nodes")
    retracted_ids = set()
    for item in retracted:
        _as_dict(item, "KP-SCHEMA-001", "manifest.retracted_nodes[]")
        _reject_unknown(item, {"node_id", "last_revision", "reason"}, "manifest.retracted_nodes[]")
        node_id = item.get("node_id")
        if not isinstance(node_id, str) or not NODE_ID.match(node_id):
            fail("KP-SCHEMA-001", "retracted_nodes[].node_id malformed")
        if node_id in node_ids:
            fail("KP-SCHEMA-001", "retracted node %s still appears in nodes.ndjson" % node_id)
        retracted_ids.add(node_id)

    # a relation endpoint is a node of this release: present, or declared retracted (tombstone)
    relations = _check_relations(relations_rows, node_ids | retracted_ids)
    briefs = _check_briefs(briefs_rows, node_ids)

    try:
        policy = parse_json(archive.files["policy/permissions.json"])
    except CanonError as exc:
        fail("KP-JSON-001", "policy/permissions.json: %s" % exc)
    _check_policy(policy)

    counts = manifest.get("counts")
    if counts is not None:
        _as_dict(counts, "KP-SCHEMA-001", "manifest.counts")

    return {
        "nodes": nodes,
        "relations": relations,
        "sources": sources,
        "evidence": evidence,
        "briefs": briefs,
        "policy": policy,
    }


# ---------------------------------------------------------------------------
# 7. The verifier entry point
# ---------------------------------------------------------------------------

def verify_bytes(data: bytes) -> dict:
    """Run the three stages; return a JSON-serialisable verdict."""
    global _CURRENT_STAGE
    result = {"verdict": "reject", "errors": [], "stage": None}
    _CURRENT_STAGE = "bootstrap"
    try:
        archive = read_archive(data)
        boot = stage_bootstrap(archive)
        _CURRENT_STAGE = "integrity-signature"
        stage_integrity(archive, boot)
        result.update(
            {
                "package_digest": boot.digest_hex,
                "package_id": "kp:" + boot.digest_hex,
                "package_lineage_id": boot.manifest.get("package_lineage_id"),
                "package_name": boot.manifest.get("package_name"),
                "package_version": boot.manifest.get("package_version"),
                "key_id": boot.key_id,
            }
        )
        _CURRENT_STAGE = "schema"
        schema = stage_schema(archive, boot)
        result["verdict"] = "accept"
        result["node_ids"] = sorted(n["node_id"] for n in schema["nodes"])
        result["relation_ids"] = sorted(r["relation_id"] for r in schema["relations"])
        result["counts"] = {
            "nodes": len(schema["nodes"]),
            "relations": len(schema["relations"]),
            "sources": len(schema["sources"]),
            "evidence": len(schema["evidence"]),
            "attachments": len(archive.attachments),
        }
        result["attachments"] = archive.attachments
        scans = [e.get("attachment_scan") for e in schema["evidence"] if e.get("attachment")]
        if scans:
            result["attachment_scan"] = scans[0] if len(set(scans)) == 1 else "mixed"
        permissions = schema["policy"]["permissions"]
        result["permissions"] = permissions
        result["inherited_restrictions"] = schema["policy"].get("inherited_restrictions", [])
        manifest = boot.manifest
        result["retracted_nodes"] = manifest.get("retracted_nodes") or []
        result["withheld"] = bool(manifest.get("withheld", False))
        result["supersedes_packages"] = (manifest.get("lineage") or {}).get("supersedes_packages", [])
    except Reject as exc:
        result["errors"] = [exc.code]
        result["stage"] = _CURRENT_STAGE
        result["detail"] = exc.detail
    except Exception as exc:  # never let a malformed package crash the verifier
        result["errors"] = ["KP-STRUCT-001"]
        result["stage"] = _CURRENT_STAGE
        result["detail"] = "unexpected: %r" % (exc,)
    return result


# ---------------------------------------------------------------------------
# 8. Self-checks: RFC 8785 vectors and the golden corpus
# ---------------------------------------------------------------------------

def check_vectors() -> list:
    problems = []
    doc = json.loads(VECTORS.read_text(encoding="utf-8"))
    for case in doc["valid"]:
        try:
            parsed = parse_json(case["input"].encode("utf-8"))
            text = canonical_json(parsed)
        except CanonError as exc:
            problems.append("valid vector %s rejected: %s" % (case["name"], exc))
            continue
        if text != case["canonical"]:
            problems.append("valid vector %s canonical differs: %r" % (case["name"], text))
        if sha256_hex(text.encode("utf-8")) != case["sha256"]:
            problems.append("valid vector %s sha256 differs" % case["name"])
    for case in doc["invalid"]:
        data = case["input"].encode("utf-8") if "input" in case else bytes.fromhex(case["input_hex"])
        try:
            parse_json(data)
        except CanonError:
            continue
        problems.append("invalid vector %s was accepted" % case["name"])
    return problems


def check_golden() -> list:
    problems = []
    for expected_path in sorted(GOLDEN_DIR.rglob("expected.json")):
        exp = json.loads(expected_path.read_text(encoding="utf-8"))
        package = expected_path.parent / "package.vkpkg"
        res = verify_bytes(package.read_bytes())
        name = exp.get("fixture", expected_path.parent.name)

        if res["verdict"] != exp["verdict"]:
            problems.append("%s: verdict %s != expected %s (errors=%s)" % (
                name, res["verdict"], exp["verdict"], res["errors"]))
            continue
        if exp["verdict"] == "reject":
            want = set(exp.get("expect_errors") or [])
            got = set(res["errors"])
            if not (want & got):
                problems.append("%s: errors %s not in expected %s" % (name, sorted(got), sorted(want)))
            if exp.get("stage") and res.get("stage") != exp["stage"]:
                problems.append("%s: stage %s != expected %s" % (name, res.get("stage"), exp["stage"]))
            continue

        # accepted packages: compare everything the expectation pins
        if exp.get("package_digest") and res.get("package_digest") != exp["package_digest"]:
            problems.append("%s: digest %s != %s" % (name, res.get("package_digest"), exp["package_digest"]))
        for key in ("package_id", "package_lineage_id", "package_name", "package_version",
                    "key_id", "spec_version"):
            if key in exp and key in res and res[key] != exp[key]:
                problems.append("%s: %s %r != %r" % (name, key, res[key], exp[key]))
        if "node_ids" in exp and sorted(exp["node_ids"]) != sorted(res.get("node_ids", [])):
            problems.append("%s: node_ids differ" % name)
        if "relation_ids" in exp and sorted(exp["relation_ids"]) != sorted(res.get("relation_ids", [])):
            problems.append("%s: relation_ids differ" % name)
        if "counts" in exp and exp["counts"] != res.get("counts"):
            problems.append("%s: counts %r != %r" % (name, res.get("counts"), exp["counts"]))
        if "permissions" in exp and exp["permissions"] != res.get("permissions"):
            problems.append("%s: permissions differ" % name)
        if "inherited_restrictions" in exp and exp["inherited_restrictions"] != res.get("inherited_restrictions"):
            problems.append("%s: inherited_restrictions differ" % name)
        if "attachments" in exp and sorted(exp["attachments"]) != sorted(res.get("attachments", [])):
            problems.append("%s: attachments differ" % name)
        if "attachment_scan" in exp and exp["attachment_scan"] != res.get("attachment_scan"):
            problems.append("%s: attachment_scan %r != %r" % (name, res.get("attachment_scan"), exp["attachment_scan"]))
        if "retracted_nodes" in exp and exp["retracted_nodes"] != res.get("retracted_nodes"):
            problems.append("%s: retracted_nodes differ" % name)
        if "supersedes_packages" in exp and exp["supersedes_packages"] != res.get("supersedes_packages"):
            problems.append("%s: supersedes_packages differ" % name)
        if "withheld" in exp and bool(exp["withheld"]) != bool(res.get("withheld")):
            problems.append("%s: withheld differs" % name)
    return problems


def main(argv=None) -> int:
    argv = list(sys.argv[1:] if argv is None else argv)
    if not argv:
        print(__doc__)
        return 2
    if argv[0] in ("--golden", "--vectors", "--all"):
        problems = []
        if argv[0] in ("--golden", "--all"):
            problems += check_golden()
        if argv[0] in ("--vectors", "--all"):
            problems += check_vectors()
        for item in problems:
            print("FAIL: " + item, file=sys.stderr)
        if problems:
            print("%d problem(s)" % len(problems), file=sys.stderr)
            return 1
        print("PASS: golden corpus + vectors agree with the reference verifier")
        return 0
    path = Path(argv[0])
    result = verify_bytes(path.read_bytes())
    print(json.dumps(result, ensure_ascii=False, indent=2, sort_keys=True))
    return 0 if result["verdict"] == "accept" else 1


if __name__ == "__main__":
    raise SystemExit(main())
