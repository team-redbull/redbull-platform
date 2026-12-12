#!/usr/bin/env bash
# airgap-images.sh: save kubevirt-stack's images as tar files, with podman, for the air gap.
#
#   ./airgap-images.sh --ref kubevirt-stack/v0.6.0
#
# Runs on Linux with podman and curl. Reads the chart's image lists at that git ref from GitHub
# and writes a directory with one tar per image (images/), the image lists (mapping-*.txt:
# source=destination in the mirror) and the day1 imageContentSources lines.
#
# Each tar holds one image in skopeo's `dir:` format, all architectures, manifests byte for
# byte: the chart pulls by the digest of the manifest list, and a hosted cluster's mirror
# redirects digest pulls only, so the image must reach the mirror under that exact digest.
# `podman save` cannot be used for this: it keeps one architecture, and a later
# `podman load` + `podman push` writes a new manifest, so the mirror would hold every image
# under another digest and each pull would miss it. skopeo runs inside podman here, so it
# needs no install.
#
# Run `./airgap-images.sh --help` for the options.
set -euo pipefail

REPO=${REPO:-team-redbull/redbull-platform}
CHART_PATH=${CHART_PATH:-gitops/charts/kubevirt-stack}
SKOPEO_IMAGE=${SKOPEO_IMAGE:-quay.io/skopeo/stable:v1.25.1}

usage() {
  cat <<EOF
Usage: $0 --ref <git ref> [--openshift <4.N>]... [--out <dir>] [--mirror-dir <dir>]

Save every image kubevirt-stack at <git ref> can pull as images/<name>.tar under --out.
  --ref         a release tag (kubevirt-stack/vX.Y.Z), a branch or a commit.
  --openshift   only the console plugin and oc of this OpenShift minor, e.g. 4.22; repeat
                it for several. Default: those of every minor the chart supports (about
                0.5 GB each). The images every cluster needs are always saved.
  --out         output directory. Default: ./kubevirt-stack-images-<ref>.
  --mirror-dir  read the image lists from this directory (a checkout's
                $CHART_PATH/files/upstream/mirror) instead of GitHub.
Re-running resumes: an image whose tar is already there is skipped.

Environment: GITHUB_TOKEN (optional, sent to the GitHub API), SKOPEO_IMAGE (default
$SKOPEO_IMAGE), REPO, CHART_PATH.
EOF
}

die() { echo "airgap-images: $*" >&2; exit 1; }
log() { echo "==> $*" >&2; }
need() { for c in "$@"; do command -v "$c" >/dev/null || die "$c is required"; done; }

github() {  # $1 = path under the chart's mirror dir, $2 = Accept type; the body on stdout
  local auth=()
  [[ -n ${GITHUB_TOKEN:-} ]] && auth=(-H "Authorization: Bearer $GITHUB_TOKEN")
  curl -fsSL --retry 3 -H "Accept: $2" ${auth[@]+"${auth[@]}"} \
    "https://api.github.com/repos/$REPO/contents/$CHART_PATH/files/upstream/mirror$1?ref=${ref//\//%2F}"
}

ref= out= mirror_dir= minors=()
while (($#)); do
  case $1 in
    --ref) ref=$2; shift 2 ;;
    --openshift) minors+=("$2"); shift 2 ;;
    --out) out=$2; shift 2 ;;
    --mirror-dir) mirror_dir=$2; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; die "unknown option $1" ;;
  esac
done
[[ -n $ref ]] || { usage >&2; die "--ref is required (e.g. kubevirt-stack/v0.6.0)"; }
need podman tar
out=${out:-./kubevirt-stack-images-${ref//\//_}}
mkdir -p "$out/images" "$out/.work"
out=$(cd "$out" && pwd)
work=$out/.work

# The image lists: mapping-common.txt plus one mapping-<minor>.txt per OpenShift minor.
if [[ -n $mirror_dir ]]; then
  log "image lists from $mirror_dir"
  if ((${#minors[@]} == 0)); then
    for file in "$mirror_dir"/mapping-4.*.txt; do minors+=("$(basename "$file" .txt | sed 's/^mapping-//')"); done
  fi
  for group in common "${minors[@]}"; do
    [[ -f $mirror_dir/mapping-$group.txt ]] || die "$mirror_dir/mapping-$group.txt not found"
    cp "$mirror_dir/mapping-$group.txt" "$out/"
  done
  cp "$mirror_dir/image-content-sources.yaml" "$out/"
else
  need curl
  log "image lists from github.com/$REPO at $ref"
  if ((${#minors[@]} == 0)); then
    mapfile -t minors < <(github "" application/vnd.github+json \
      | grep -o '"name": *"mapping-4\.[0-9]*\.txt"' | sed 's/.*"mapping-\(.*\)\.txt"/\1/')
    ((${#minors[@]})) || die "no image lists in $CHART_PATH/files/upstream/mirror at $ref"
  fi
  for group in common "${minors[@]}"; do
    github "/mapping-$group.txt" application/vnd.github.raw > "$out/mapping-$group.txt" \
      || die "mapping-$group.txt not found at $ref"
  done
  github /image-content-sources.yaml application/vnd.github.raw > "$out/image-content-sources.yaml"
fi
# A list left over from an earlier run with other minors does not belong to this one.
for file in "$out"/mapping-*.txt; do
  group=${file##*/mapping-}; group=${group%.txt}
  [[ $group == common ]] || printf '%s\n' "${minors[@]}" | grep -Fqx "$group" || rm -f "$file"
done
log "OpenShift minors: ${minors[*]}"

# Each line: source@sha256:...=[FILLED]/redbull-docker/kubevirt-stack/<path>:<tag>. The tar is
# named after the destination path and tag.
mapfile -t lines < <(grep -hv -e '^#' -e '^[[:space:]]*$' "$out"/mapping-*.txt | sort -u)
total=${#lines[@]} n=0
for line in "${lines[@]}"; do
  src=${line%%=*} dest=${line#*=}
  [[ $src == *@sha256:* && $dest == *:* ]] || die "not an image list line: $line"
  name=${dest#*/redbull-docker/kubevirt-stack/}
  name=${name//[\/:]/_}
  n=$((n + 1))
  if [[ -s $out/images/$name.tar ]]; then
    log "[$n/$total] $name: already saved"
    continue
  fi
  log "[$n/$total] $src"
  rm -rf "${work:?}/$name"
  # Pulling by digest, skopeo checks the manifest list against it; --preserve-digests makes it
  # fail rather than write anything else.
  podman run --rm --network host --security-opt label=disable -v "$work:/w" "$SKOPEO_IMAGE" \
    copy -q --all --preserve-digests --retry-times 3 "docker://$src" "dir:/w/$name"
  tar -C "$work" -cf "$out/images/$name.tar.partial" "$name"
  mv "$out/images/$name.tar.partial" "$out/images/$name.tar"
  rm -rf "${work:?}/$name"
done
rmdir "$work" 2>/dev/null || true
log "saved $total images: $out ($(du -sh "$out" | cut -f1))"
