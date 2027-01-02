# Knowledge Package golden fixtures (vkpkg/0.1)

Phase A (探索) of P0: the golden corpus for the Knowledge Package wire format.
The spec is the research repository's `docs/research/knowledge-package/`
family (`KNOWLEDGE_PACKAGE_SPEC.md` v0.3.2 / `P0_IMPLEMENTATION_PLAN.md` §0, §3.8).
This directory is the product-repo landing of that spec: the research repo keeps
documents only, all code and test material live here in `slamfinger/VeriCarry`.

Everything here is **synthetic** (no real business data), deterministic and
checked in byte-for-byte. The fixtures are written from the spec text in
Python, **not** produced by the implementation under test: Swift's Package
Core has to match these files, not the other way round.

## Rebuild / check

```bash
python3 tools/golden/build_fixtures.py            # rewrite fixtures + vectors
python3 tools/golden/build_fixtures.py --check    # rebuild in memory and diff
```

`--check` exits non-zero on any missing, extra or differing file, so CI can
gate the corpus without trusting a previous checkout. Needs `cryptography`
(Ed25519 signing only). The key is a fixed **TEST-ONLY** key derived from a
public string (`test-key.json`); it is not a secret and must never sign a real
package.

## Layout

```
tools/golden/
  build_fixtures.py        generator + the single source of every fixture byte
  test-key.json            TEST-ONLY Ed25519 key material and key_id
  valid-minimal/           smallest valid package (3 nodes, 1 relation, ...)
  relations/               11 relations in-package + hidden / external endpoints
  permissions/open|restricted/   9 permission keys all-true vs. derived-closed
  lineage/v1.0|v1.1/       same lineage, revision + retraction + supersedes
  attachments/text-attachment|unscanned-waived/
  tombstone/retracted-known|retracted-unknown/
  adversarial/<name>/      one fault per package, expect_errors names it
tools/vectors/canonical-json/
  vectors.json             RFC 8785 valid[] / invalid[] vectors (T24)
```

Each fixture directory holds `package.vkpkg` + `expected.json`.

## expected.json

| field | meaning |
|---|---|
| `fixture` | path of the fixture (same as the directory) |
| `kind` | `valid` / `adversarial` |
| `verdict` | `accept` / `reject` — the only two outcomes the three-stage validator (§5) can return |
| `expect_errors` | the `KP-*` code(s) this package must reject with; empty for valid packages |
| `stage` | which stage must stop it: `bootstrap` / `schema` / `integrity-signature` (null for valid) |
| `expected_import_state` | `staged` (valid) / `rejected` (adversarial) |
| `expected_candidates` | conflict-candidate set a valid package produces against an **empty** local IS (I7); every valid fixture here is `[]` because candidates need local state |
| `why` / `notes` | human-readable fault and boundary remarks |
| `package_digest`, `package_id`, `package_lineage_id`, `package_name`, `package_version`, `key_id`, `spec_version` | identity the receiver must recompute |
| `counts`, `node_ids`, `relation_ids` | structural facts the receiver must reproduce |

Some fixtures carry extra, fixture-specific expectations: `permissions`,
`inherited_restrictions` (`permissions/*`), `node_revisions`,
`retracted_nodes`, `supersedes_packages` (`lineage/*`, `tombstone/*`),
`attachments`, `attachment_scan` (`attachments/*`), `relation_kinds`,
`boundary_counts`, `withheld` (`relations`).

When a fixture pins two codes (e.g. `KP-DERIVE-EXPAND` / `KP-POLICY-002`, or
`KP-REL-004` / `KP-SCHEMA-004`), the two spellings of the same condition are
listed together and **hitting either code passes**.

`expected_errors` is a set: a package must be rejected with at least one of the
listed codes and must not be rejected for an unrelated reason (every fixture is
sealed so that exactly one fault exists unless `notes` says otherwise).

## Coverage against P0_IMPLEMENTATION_PLAN §3.8

| §3.8 item | landing |
|---|---|
| ① valid package | `valid-minimal/` |
| ② tampered package (bytes / signature / checksums) | `adversarial/tampered-content`, `bad-signature`, `wrong-signed-digest`, `key-id-mismatch`, `crc-mismatch` |
| ③ hidden relations (in / undisclosed / unverifiable / external) | `relations/` (`boundary_counts`) + `adversarial/hidden-relation-duplicate` |
| ④ one of each of the 11 relation kinds | `relations/` (`relation_kinds`) |
| ⑤ same lineage, several versions (revision + retraction) | `lineage/v1.0`, `lineage/v1.1` |
| ⑥ local modification then update (fork) | **stateful**, not a package-level fixture: it needs an accepted local IS (`kp_links.local_state=locally_modified`, `mirror_local_digest`); covered by the Import I10 / T-matrix tests once the importer exists (Phase C) |
| ⑦ permission inheritance (derive / commercial / external_model_processing) | `permissions/restricted/`, `adversarial/derive-expand`, `adversarial/read-false` |
| ⑧ attachment boundaries (text / unscanned default block / waived / over limit) | `attachments/text-attachment`, `attachments/unscanned-waived`, `adversarial/too-many-entries`; "unscanned binary blocked by default" is a Publisher-side rule (no package exists to reject), the package form of an exception is `unscanned-waived` |
| ⑨ tombstone (known / unknown) | `tombstone/retracted-known`, `tombstone/retracted-unknown` |

Adversarial faults present in the corpus, by stage:

- `bootstrap` (container / JSON): `illegal-zip`, `crc-mismatch`, `path-traversal`,
  `forbidden-path`, `duplicate-json-key`, `float-in-json`, `unsupported-major`,
  `too-many-entries` (5001 zip entries > 5000; that package is ~2 MB because
  `checksums.json` covers every attachment)
- `schema` (records, references, policy, relations): `missing-field`,
  `unknown-field`, `bad-enum`, `duplicate-node-id`, `dangling-evidence-ref`,
  `bad-policy`, `read-false`, `derive-expand`, `symmetric-duplicate`,
  `hidden-relation-duplicate`
- `integrity-signature`: `tampered-content`, `wrong-signed-digest`,
  `bad-signature`, `key-id-mismatch`, `bad-lineage-id`

## Canonical-JSON vectors

`tools/vectors/canonical-json/vectors.json` is the shared **RFC 8785 (JCS)**
corpus: `valid[]` carries `input` → `canonical` → `sha256`, `invalid[]` carries
the inputs that must be rejected with `KP-JSON-001` (duplicate keys after
unescaping, `NaN`/`Infinity`, floats, trailing data, BOM, invalid UTF-8, ...).
Swift and Python must both consume this same file and get the same bytes
(T24). Object keys are ordered by UTF-16 code units; non-ASCII is not escaped.
The vkpkg schema defines no floating-point field, so any float in a canonical
input is `KP-JSON-001`.

## Phase B (2027-01-02): Swift Package Core + independent Python verifier

- `Packages/VeriCarryKnowledgePackage/` is the Swift Package Core (W1): model,
  RFC 8785 canonical JSON, digest/checksum derivation, Ed25519 sign/verify,
  deterministic ZIP writer, tolerant ZIP reader, three-stage validator
  (`KP-*` codes).
- `tools/vkpkg-verify.py` is the independent Python reference verifier (W4):
  stdlib only, written from the spec text, not a port of the Swift code.
- Both read this corpus and `tools/vectors/canonical-json/vectors.json`; the
  Swift test target also runs the Python verifier on every fixture and compares
  the verdict and the `KP-*` code case by case (T22/T24).

Run both sides locally:

```bash
python3 tools/vkpkg-verify.py --all
swift test --package-path Packages/VeriCarryKnowledgePackage
```

### Corpus corrections found while writing the independent verifier

Three Phase A fixture faults violated the spec's own field contract; they are
fixed in `build_fixtures.py` and the regenerated bytes (and therefore the
affected digests) are part of the same change:

1. the `expl-derive` node in the base draft carried
   `epistemic_status="explanation"`, which is not one of the five epistemic
   values (`fact|claim|inference|disputed|superseded`); it is now `claim`
   (`node_type="explanation"` is a valid node type and is unchanged);
2. `permissions/restricted`: `n1` was `node_type="fact"` while `n2` names it as
   `parent_topic`; §3.1 requires a parent topic to be a `topic` node — `n1` is
   now `topic`;
3. `adversarial/symmetric-duplicate`: the reverse `conflicts_with` edge was
   built from fixed ids and so was not reliably the un-normalised direction
   after the symmetric pair was normalised; it now reverses the first edge, so
   the package really is `KP-REL-005` (from > to).

No rule was loosened to make an implementation pass: the three faults were in
the corpus, not in the spec.

## Changing the corpus

The corpus is the normative baseline of the frozen spec: change it only
together with a spec/version record, never to make an implementation pass.
Edit `build_fixtures.py`, run it, run `--check`, and include the regenerated
bytes in the same change. Because the repository manifest classifies every
tracked file, a new fixture needs `python3 tools/release_manifest.py derive`
-> `python3 tools/release_manifest.py check` as well.
