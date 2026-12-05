#!/usr/bin/env python3
"""Vendor the upstream release manifests pinned in upstream.yaml into files/upstream/.

  ./vendor.py                 download every pinned asset, verify its sha256, apply the
                              declared edits, write files/upstream/ and IMAGES.txt
  ./vendor.py --check         the same into a temp dir, then compare with files/upstream/;
                              exit 1 on any difference (nothing is written)
  ./vendor.py --update-sums   for an upgrade: after changing a `version` in upstream.yaml,
                              record the new assets' sha256 there, then vendor

The upstream text is kept byte-for-byte apart from the edits upstream.yaml declares:
documents are split and re-joined, never re-serialised, so `git diff files/` after an
upgrade shows exactly what upstream changed. Every edit must apply exactly once, and the
result is checked for leftover upstream namespaces, Namespace objects and duplicate objects
across components, so an upstream change can never silently skip a patch.

Needs python3 with PyYAML and network access to github.com (run it on a connected machine;
the air-gapped side only ever sees the committed result).
"""
from __future__ import annotations

import argparse
import hashlib
import pathlib
import re
import sys
import tempfile
import urllib.request

import yaml

HERE = pathlib.Path(__file__).resolve().parent
PINS = HERE / "upstream.yaml"
OUT = HERE / "files" / "upstream"
TARGET_NAMESPACE = "openshift-cnv"
DOC_SPLIT = re.compile(r"^---[ \t]*$", re.MULTILINE)
# A reference with a registry host (a dot or a port in the first segment) and a tag or digest.
IMAGE = re.compile(r"^[a-z0-9-]+(\.[a-z0-9-]+)+(:[0-9]+)?/[a-z0-9._/-]+([:@][\w.:-]+)$")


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


def process(name: str, comp: dict, asset: dict, raw: bytes) -> tuple[str, list[dict], set[str]]:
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


def chart_images(node, found: set[str]) -> None:
    """Images the chart's own templates use: every values map with repository + tag."""
    if isinstance(node, dict):
        if isinstance(node.get("repository"), str) and node.get("tag"):
            found.add(f"{node['repository']}:{node['tag']}")
        for value in node.values():
            chart_images(value, found)
    elif isinstance(node, list):
        for item in node:
            chart_images(item, found)


def vendor(out: pathlib.Path, pins: dict) -> None:
    seen: dict[tuple, str] = {}
    lines = ["# Every image this chart can pull, for the air-gapped mirror (additionalImages).",
             "# Generated by vendor.py; do not edit.", ""]
    for name, comp in pins["components"].items():
        found: set[str] = set()
        dropped: set[str] = set()
        for asset in comp["assets"]:
            raw = fetch(comp["repo"], comp["version"], asset["name"])
            digest = hashlib.sha256(raw).hexdigest()
            if digest != asset["sha256"]:
                die(f"{name}/{asset['name']} {comp['version']}: sha256 {digest}, pinned "
                    f"{asset['sha256']} (run --update-sums only if the version changed on purpose)")
            text, docs, gone = process(name, comp, asset, raw)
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
        for image in comp.get("runtimeImages") or []:
            found.add(image.replace("{version}", comp["version"]))
        lines.append(f"# {name} {comp['version']}")
        lines.extend(sorted(found))
        lines.append("")
    values = yaml.safe_load((HERE / "values.yaml").read_text())
    found = set()
    chart_images(values, found)
    lines.append("# this chart's own templates (values.yaml)")
    lines.extend(sorted(found))
    (out / "IMAGES.txt").write_text("\n".join(lines) + "\n")


def update_sums(pins_text: str, pins: dict) -> str:
    for name, comp in pins["components"].items():
        for asset in comp["assets"]:
            digest = hashlib.sha256(fetch(comp["repo"], comp["version"], asset["name"])).hexdigest()
            if digest != asset["sha256"]:
                if pins_text.count(asset["sha256"]) != 1:
                    die(f"{name}/{asset['name']}: its old sha256 is not unique in upstream.yaml")
                pins_text = pins_text.replace(asset["sha256"], digest)
                print(f"{name}/{asset['name']} {comp['version']}: sha256 -> {digest}")
    return pins_text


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
