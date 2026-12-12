#!/usr/bin/env python3
"""Vendor the upstream release manifests pinned in upstream.yaml into files/upstream/.

  ./vendor.py                 download every pinned asset, verify its sha256, apply the
                              declared edits, pin every image by digest, write files/upstream/
  ./vendor.py --check         the same into a temp dir, then compare with files/upstream/;
                              exit 1 on any difference (nothing is written)
  ./vendor.py --update-sums   for an upgrade: after changing a `version` in upstream.yaml (or an
                              image tag in values.yaml), record the new assets' sha256 and every
                              tag's current digest there, then vendor

The upstream text is kept byte-for-byte apart from the edits upstream.yaml declares:
documents are split and re-joined, never re-serialised, so `git diff files/` after an
upgrade shows exactly what upstream changed. Every edit must apply exactly once, and the
result is checked for leftover upstream namespaces, Namespace objects and duplicate objects
across components, so an upstream change can never silently skip a patch.

Images: every image reference the chart can pull ends up as `repo@sha256:<digest>`, the
digest its tag pointed to when `--update-sums` last ran (upstream.yaml, imageDigests). The
air-gapped KV clusters are hosted clusters, whose only mirror API (HostedCluster
imageContentSources) redirects digest pulls only. The mirror files (files/upstream/mirror/)
and the check that a mirror source covers every image come from upstream.yaml, mirror.

Needs python3 with PyYAML and network access to github.com (assets) and, for
--update-sums, to the image registries (run it on a connected machine; the air-gapped side
only ever sees the committed result).
"""
from __future__ import annotations

import argparse
import hashlib
import json
import pathlib
import re
import sys
import tempfile
import urllib.error
import urllib.request

import yaml

HERE = pathlib.Path(__file__).resolve().parent
PINS = HERE / "upstream.yaml"
OUT = HERE / "files" / "upstream"
TARGET_NAMESPACE = "openshift-cnv"
DOC_SPLIT = re.compile(r"^---[ \t]*$", re.MULTILINE)
# A reference with a registry host (a dot or a port in the first segment) and a tag or digest.
IMAGE = re.compile(r"^[a-z0-9-]+(\.[a-z0-9-]+)+(:[0-9]+)?/[a-z0-9._/-]+([:@][\w.:-]+)$")
# A tagged reference on an `image:` or env `value:` line of the upstream text.
TAGGED_LINE = re.compile(
    r"^(?P<lead>[ \t]*(?:- )?(?:image|value): )"
    r"(?P<ref>[a-z0-9-]+(?:\.[a-z0-9-]+)+(?::[0-9]+)?/[a-z0-9._/-]+:[\w.-]+)[ \t]*$",
    re.MULTILINE)
DIGEST = re.compile(r"^sha256:[0-9a-f]{64}$")
DIGESTS_HEADER = "imageDigests:"
MANIFEST_TYPES = ", ".join([
    "application/vnd.oci.image.index.v1+json",
    "application/vnd.docker.distribution.manifest.list.v2+json",
    "application/vnd.oci.image.manifest.v1+json",
    "application/vnd.docker.distribution.manifest.v2+json",
])


def die(message: str) -> None:
    print(f"vendor.py: {message}", file=sys.stderr)
    sys.exit(1)


def fetch(repo: str, version: str, name: str) -> bytes:
    url = f"https://github.com/{repo}/releases/download/{version}/{name}"
    try:
        with urllib.request.urlopen(url, timeout=120) as response:
            return response.read()
    except Exception as error:  # noqa: BLE001 - any failure is fatal here
        die(f"cannot download {url}: {error}")
        raise


def documents(text: str) -> list[str]:
    return [part.strip("\n") + "\n" for part in DOC_SPLIT.split(text) if part.strip()]


def identity(doc: dict) -> tuple[str, str, str, str]:
    meta = doc.get("metadata") or {}
    group = str(doc.get("apiVersion", "")).rpartition("/")[0]
    return group, str(doc.get("kind")), str(meta.get("namespace") or ""), str(meta.get("name"))


def split_ref(ref: str) -> tuple[str, str]:
    """`repo:tag` or `repo@digest` -> (repo, tag or digest)."""
    if "@" in ref:
        repo, _, digest = ref.partition("@")
        return repo, digest
    host, _, rest = ref.partition("/")
    path, _, tag = rest.rpartition(":")
    return f"{host}/{path}", tag


def add_image_env(name: str, comp: dict, asset: dict, text: str) -> str:
    """Insert comp.imageEnv after the operator's own image env var. For kubevirt these are the
    per-component refs virt-operator reads instead of deriving `<registry>/<name>:<tag>`
    from its own image, which is what lets every one of them be a digest."""
    env = comp.get("imageEnv") or {}
    if not env or asset["name"] != comp.get("imageEnvAsset"):
        return text
    anchor = comp["imageEnvAfter"]
    pattern = re.compile(rf"^(?P<ind>[ \t]*)- name: {re.escape(anchor)}\n(?P=ind)  value: [^\n]+\n",
                         re.MULTILINE)
    matches = list(pattern.finditer(text))
    if len(matches) != 1:
        die(f"{name}/{asset['name']}: env {anchor} matches {len(matches)} times, expected 1")
    for var in env:
        if re.search(rf"^[ \t]*- name: {re.escape(var)}$", text, re.MULTILINE):
            die(f"{name}/{asset['name']}: upstream already sets {var}; drop it from imageEnv")
    ind = matches[0].group("ind")
    lines = "".join(f"{ind}- name: {var}\n{ind}  value: {ref.replace('{version}', comp['version'])}\n"
                    for var, ref in env.items())
    return text[:matches[0].end()] + lines + text[matches[0].end():]


def pin_images(where: str, text: str, digests: dict | None, used: set[str]) -> str:
    """Rewrite every tagged image reference to repo@digest, recording the tags in `used`.
    With digests=None (--update-sums, before the digests are known) only record them."""
    def replace(match: re.Match) -> str:
        ref = match.group("ref")
        used.add(ref)
        if digests is None:
            return match.group(0)
        if ref not in digests:
            die(f"{where}: {ref} has no digest in upstream.yaml imageDigests (run --update-sums)")
        return f"{match.group('lead')}{split_ref(ref)[0]}@{digests[ref]}"
    return TAGGED_LINE.sub(replace, text)


def process(name: str, comp: dict, asset: dict, raw: bytes, digests: dict | None,
            used: set[str]) -> tuple[str, list[dict], set[str]]:
    text = raw.decode()
    version = comp["version"]
    upstream_ns = comp.get("namespace")

    for edit in comp.get("replace") or []:
        if edit.get("asset") != asset["name"]:
            continue
        old = "\n".join(edit["old"]).replace("{version}", version) + "\n"
        new = "\n".join(edit["new"]).replace("{version}", version) + "\n"
        count = text.count(old)
        if count != 1:
            die(f"{name}/{asset['name']}: edit '{edit['why']}' matches {count} times, expected 1")
        text = text.replace(old, new)

    if upstream_ns:
        text, count = re.subn(rf"^(\s*namespace: ){re.escape(upstream_ns)}[ \t]*$",
                              rf"\g<1>{TARGET_NAMESPACE}", text, flags=re.MULTILINE)
        if count == 0 and any(
            (yaml.safe_load(d) or {}).get("metadata", {}).get("namespace") for d in documents(text)
        ):
            die(f"{name}/{asset['name']}: namespace '{upstream_ns}' never matched")

    text = add_image_env(name, comp, asset, text)
    text = pin_images(f"{name}/{asset['name']}", text, digests, used)

    drop = set(comp.get("drop") or [])
    dropped: set[str] = set()
    kept_text, kept_docs = [], []
    for doc_text in documents(text):
        doc = yaml.safe_load(doc_text)
        if not isinstance(doc, dict) or "kind" not in doc:
            die(f"{name}/{asset['name']}: a document without a kind")
        key = f"{doc['kind']}/{(doc.get('metadata') or {}).get('name')}"
        if key in drop:
            dropped.add(key)
            continue
        kept_text.append(doc_text)
        kept_docs.append(doc)
    return "".join("---\n" + d for d in kept_text), kept_docs, dropped


def images_in(node, found: set[str]) -> None:
    if isinstance(node, dict):
        for key, value in node.items():
            if key == "image" and isinstance(value, str):
                found.add(value)
            elif key == "value" and isinstance(value, str) and IMAGE.match(value):
                found.add(value)
            else:
                images_in(value, found)
    elif isinstance(node, list):
        for item in node:
            images_in(item, found)


def chart_images(values: dict) -> tuple[set[str], dict[str, set[str]]]:
    """Tagged images the chart's own templates can render: (common, {OpenShift minor: images}).

    The console plugin and `oc` follow the OpenShift minor (consolePlugin.byOpenShift, one
    row per minor); every other repository + tag map in values.yaml is common. An image map
    whose tag is empty takes it from byOpenShift."""
    cp = values["consolePlugin"]
    rows = cp.get("byOpenShift") or {}
    if not rows:
        die("values.yaml: consolePlugin.byOpenShift is empty")
    by_minor: dict[str, set[str]] = {}
    for minor, row in rows.items():
        if not isinstance(minor, str) or not re.fullmatch(r"4\.[0-9]+", minor) \
                or not (row or {}).get("plugin") or not row.get("cli"):
            die(f"values.yaml: consolePlugin.byOpenShift.{minor}: needs a quoted \"4.N\" key, plugin and cli")
        by_minor[str(minor)] = {f"{cp['image']['repository']}:{row['plugin']}",
                                f"{cp['register']['image']['repository']}:{row['cli']}"}
    common: set[str] = set()

    def walk(node) -> None:
        if isinstance(node, dict):
            if isinstance(node.get("repository"), str) and node.get("tag"):
                common.add(f"{node['repository']}:{node['tag']}")
            for value in node.values():
                walk(value)
        elif isinstance(node, list):
            for item in node:
                walk(item)
    walk(values)
    return common, by_minor


# ── registries ──────────────────────────────────────────────────────────────────────

def _request(url: str, headers: dict) -> tuple[int, dict, bytes]:
    req = urllib.request.Request(url, headers=headers)
    try:
        with urllib.request.urlopen(req, timeout=60) as response:
            return response.status, {k.lower(): v for k, v in response.headers.items()}, response.read()
    except urllib.error.HTTPError as error:
        return error.code, {k.lower(): v for k, v in error.headers.items()}, error.read()


def resolve_digest(ref: str) -> str:
    """The digest a tag points to now, by anonymous pull over the registry API v2: the
    manifest list / index digest for a multi-arch image (what a node pulling the tag resolves
    first, and what keeps the node's own architecture selection)."""
    repo, tag = split_ref(ref)
    host, _, path = repo.partition("/")
    url = f"https://{host}/v2/{path}/manifests/{tag}"
    headers = {"Accept": MANIFEST_TYPES}
    status, got, body = _request(url, headers)
    if status == 401:
        challenge = got.get("www-authenticate", "")
        params = dict(re.findall(r'(\w+)="([^"]*)"', challenge))
        if not challenge.lower().startswith("bearer") or "realm" not in params:
            die(f"{ref}: unexpected auth challenge {challenge!r}")
        query = "&".join(f"{k}={v}" for k, v in params.items() if k in ("service", "scope"))
        tstatus, _, tbody = _request(f"{params['realm']}?{query}", {})
        if tstatus != 200:
            die(f"{ref}: anonymous token request failed ({tstatus})")
        answer = json.loads(tbody)
        headers["Authorization"] = f"Bearer {answer.get('token') or answer.get('access_token')}"
        status, got, body = _request(url, headers)
    if status != 200:
        die(f"{ref}: GET {url} -> {status}")
    computed = "sha256:" + hashlib.sha256(body).hexdigest()
    header = got.get("docker-content-digest")
    if header and header != computed:
        die(f"{ref}: the registry says {header}, the manifest it served hashes to {computed}")
    return computed


# ── mirror ──────────────────────────────────────────────────────────────────────────

def mirror_repo(image_repo: str, mirror: dict) -> str:
    """The repository an image is mirrored to: its longest mirror.sources prefix (whole path
    components, as containers-registries.conf matches) replaced by <root>/<path>."""
    best = None
    for source in mirror["sources"]:
        if image_repo == source or image_repo.startswith(source + "/"):
            if best is None or len(source) > len(best):
                best = source
    if best is None:
        die(f"{image_repo}: no upstream.yaml mirror.sources entry covers it. Add one; its "
            f"imageContentSources line must then reach every KV cluster's day1 file")
    return f"{mirror['root']}/{mirror['sources'][best]}{image_repo[len(best):]}"


def write_mirror(out: pathlib.Path, mirror: dict, groups: dict[str, list[str]],
                 tags: dict[str, str]) -> None:
    """files/upstream/mirror/: the day1 imageContentSources snippet, and per group (common,
    then each OpenShift minor) an `oc image mirror` mapping and an oc-mirror v2 imageset."""
    target = out / "mirror"
    target.mkdir(parents=True, exist_ok=True)
    owner: dict[str, str] = {}
    for images in groups.values():
        for image in images:
            repo = split_ref(image)[0]
            dest = mirror_repo(repo, mirror)
            if owner.setdefault(dest, repo) != repo:
                die(f"{repo} and {owner[dest]} would share the mirror repository {dest}")

    host = mirror["root"].split("/")[0]
    ics = ["# The kubevirt-stack lines of a KV cluster's day1 `imageContentSources` (HostedCluster).",
           "# Add them to EVERY KV cluster; keep the entries it already has (hostedclusters-setup",
           f"# merges the mirrors of one source). Replace {host} with the mirror registry's host.",
           "# Generated by vendor.py from upstream.yaml mirror; do not edit.",
           "imageContentSources:"]
    for source in sorted(mirror["sources"]):
        ics += [f"- source: {source}", "  mirrors:", f"  - \"{mirror['root']}/{mirror['sources'][source]}\""]
    (target / "image-content-sources.yaml").write_text("\n".join(ics) + "\n")

    for group, images in groups.items():
        what = "every cluster" if group == "common" else f"OpenShift {group} clusters only"
        mapping = [f"# {what}. Replace {host} with the mirror registry's host, then:",
                   f"#   oc image mirror --keep-manifest-list=true -f mapping-{group}.txt",
                   "# The source digest is what the chart pulls; the destination tag only keeps the",
                   "# manifest safe from a registry's cleanup of untagged manifests.",
                   "# Generated by vendor.py; do not edit."]
        for image in images:
            repo, digest = split_ref(image)
            tag = tags.get(image) or digest.replace(":", "-")
            mapping.append(f"{image}={mirror_repo(repo, mirror)}:{tag}")
        (target / f"mapping-{group}.txt").write_text("\n".join(mapping) + "\n")
        isc = {"apiVersion": "mirror.openshift.io/v2alpha1", "kind": "ImageSetConfiguration",
               "mirror": {"additionalImages": [{"name": image} for image in images]}}
        (target / f"imageset-config-{group}.yaml").write_text(
            f"# {what}. oc mirror --v2 -c imageset-config-{group}.yaml ... docker://{mirror['root']}\n"
            "# Generated by vendor.py; do not edit.\n" + yaml.safe_dump(isc, sort_keys=False))


# ── vendoring ───────────────────────────────────────────────────────────────────────

def collect_tags(pins: dict) -> set[str]:
    """Every tagged image reference the chart can pull, before pinning (--update-sums)."""
    used: set[str] = set()
    for name, comp in pins["components"].items():
        for asset in comp["assets"]:
            process(name, comp, asset, fetch(comp["repo"], comp["version"], asset["name"]), None, used)
    common, by_minor = chart_images(yaml.safe_load((HERE / "values.yaml").read_text()))
    used |= common
    for images in by_minor.values():
        used |= images
    return used


def vendor(out: pathlib.Path, pins: dict) -> None:
    digests: dict = pins.get("imageDigests") or {}
    for ref, digest in digests.items():
        if not DIGEST.match(str(digest)):
            die(f"upstream.yaml imageDigests: {ref}: {digest!r} is not a sha256 digest")
    used: set[str] = set()
    seen: dict[tuple, str] = {}
    lines = ["# Every image this chart can pull, by digest, for the air-gapped mirror.",
             "# Generated by vendor.py; do not edit. To mirror them: files/upstream/mirror/ (README).", ""]
    common_images: set[str] = set()
    for name, comp in pins["components"].items():
        if comp.get("runtimeImages"):
            die(f"{name}: runtimeImages cannot be pinned by digest; give the operator each image "
                f"as an env var instead (imageEnv)")
        found: set[str] = set()
        dropped: set[str] = set()
        for asset in comp["assets"]:
            raw = fetch(comp["repo"], comp["version"], asset["name"])
            digest = hashlib.sha256(raw).hexdigest()
            if digest != asset["sha256"]:
                die(f"{name}/{asset['name']} {comp['version']}: sha256 {digest}, pinned "
                    f"{asset['sha256']} (run --update-sums only if the version changed on purpose)")
            text, docs, gone = process(name, comp, asset, raw, digests, used)
            dropped |= gone
            for doc in docs:
                key = identity(doc)
                if key in seen:
                    die(f"{name}/{asset['name']}: {key} is also in {seen[key]}")
                seen[key] = f"{name}/{asset['name']}"
                if doc["kind"] == "Namespace":
                    die(f"{name}/{asset['name']}: a Namespace is left; add it to drop")
            upstream_ns = comp.get("namespace")
            if upstream_ns and re.search(rf"^\s*namespace: {re.escape(upstream_ns)}\s*$", text, re.M):
                die(f"{name}/{asset['name']}: namespace {upstream_ns} is still referenced")
            images_in(docs, found)
            target = out / name / asset["name"]
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_text(text)
        unused = set(comp.get("drop") or []) - dropped
        if unused:
            die(f"{name}: drop entries matched nothing: {sorted(unused)}")
        tagged = sorted(i for i in found if "@" not in i)
        if tagged:
            die(f"{name}: images left unpinned: {tagged}")
        lines.append(f"# {name} {comp['version']}")
        lines.extend(sorted(found))
        lines.append("")
        common_images |= found

    common, by_minor = chart_images(yaml.safe_load((HERE / "values.yaml").read_text()))

    def pinned(ref: str) -> str:
        used.add(ref)
        if ref not in digests:
            die(f"values.yaml: {ref} has no digest in upstream.yaml imageDigests (run --update-sums)")
        return f"{split_ref(ref)[0]}@{digests[ref]}"

    chart_common = sorted(pinned(ref) for ref in common)
    lines.append("# this chart's own templates, every OpenShift minor (values.yaml)")
    lines.extend(chart_common)
    lines.append("")
    groups: dict[str, list[str]] = {"common": sorted(common_images | set(chart_common))}
    for minor in sorted(by_minor, key=lambda m: [int(p) for p in m.split(".")]):
        images = sorted(pinned(ref) for ref in by_minor[minor])
        lines.append(f"# OpenShift {minor} only: console plugin and oc (values.yaml consolePlugin.byOpenShift)")
        lines.extend(images)
        lines.append("")
        groups[minor] = images

    stale = sorted(set(digests) - used)
    if stale:
        die(f"upstream.yaml imageDigests: no longer used: {stale} (run --update-sums)")
    # The tag each pinned image came from, as its tag in the mirror (mapping files).
    tags = {f"{split_ref(ref)[0]}@{digests[ref]}": split_ref(ref)[1] for ref in sorted(used)}
    chart_refs = common.union(*by_minor.values())
    (out / "IMAGES.txt").write_text("\n".join(lines).rstrip("\n") + "\n")
    (out / "digests.yaml").write_text(
        "# repo:tag -> digest of every image the chart's templates can render (values.yaml),\n"
        "# read by templates/_helpers.tpl. Generated by vendor.py from upstream.yaml; do not edit.\n"
        + yaml.safe_dump({ref: digests[ref] for ref in sorted(chart_refs)}, sort_keys=True))
    write_mirror(out, pins["mirror"], groups, tags)


def update_sums(pins_text: str, pins: dict) -> str:
    for name, comp in pins["components"].items():
        for asset in comp["assets"]:
            digest = hashlib.sha256(fetch(comp["repo"], comp["version"], asset["name"])).hexdigest()
            if digest != asset["sha256"]:
                if pins_text.count(asset["sha256"]) != 1:
                    die(f"{name}/{asset['name']}: its old sha256 is not unique in upstream.yaml")
                pins_text = pins_text.replace(asset["sha256"], digest)
                print(f"{name}/{asset['name']} {comp['version']}: sha256 -> {digest}")
    pins = yaml.safe_load(pins_text)
    old = pins.get("imageDigests") or {}
    new = {}
    for ref in sorted(collect_tags(pins)):
        new[ref] = resolve_digest(ref)
        if old.get(ref) != new[ref]:
            print(f"{ref}: {old.get(ref, '(new)')} -> {new[ref]}")
    for ref in sorted(set(old) - set(new)):
        print(f"{ref}: dropped")
    head, sep, _ = pins_text.partition("\n" + DIGESTS_HEADER + "\n")
    if not sep:
        die(f"upstream.yaml: the '{DIGESTS_HEADER}' section (the last one in the file) is missing")
    return head + "\n" + DIGESTS_HEADER + "\n" + "".join(f'  "{r}": {d}\n' for r, d in new.items())


def tree(root: pathlib.Path) -> dict[str, bytes]:
    return {str(p.relative_to(root)): p.read_bytes() for p in sorted(root.rglob("*")) if p.is_file()}


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--check", action="store_true")
    mode.add_argument("--update-sums", action="store_true")
    args = parser.parse_args()

    pins_text = PINS.read_text()
    if args.update_sums:
        pins_text = update_sums(pins_text, yaml.safe_load(pins_text))
        PINS.write_text(pins_text)
    pins = yaml.safe_load(pins_text)

    if args.check:
        with tempfile.TemporaryDirectory() as tmp:
            vendor(pathlib.Path(tmp), pins)
            want, have = tree(pathlib.Path(tmp)), tree(OUT) if OUT.exists() else {}
            differ = sorted(k for k in set(want) | set(have) if want.get(k) != have.get(k))
        for path in differ:
            print(f"DIFFERS: files/upstream/{path}")
        print("files/upstream/ matches upstream.yaml" if not differ else "run ./vendor.py")
        return 1 if differ else 0

    if OUT.exists():
        for path in sorted(OUT.rglob("*"), reverse=True):
            path.unlink() if path.is_file() else path.rmdir()
    vendor(OUT, pins)
    for path in sorted(OUT.rglob("*")):
        if path.is_file():
            print(f"wrote {path.relative_to(HERE)} ({path.stat().st_size} bytes)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
