#!/usr/bin/env bash
# pull-images.sh: save kubevirt-stack's images as tar files, with podman, for the air gap.
#
#   ./pull-images.sh --ref kubevirt-stack/v4.22-1
#
# Runs on Linux with podman and curl. Reads the chart's image lists at that git ref from GitHub
# and writes a directory with one tar per image (images/), the image list (mapping.txt:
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
# Run `./pull-images.sh --help` for the options.
set -euo pipefail

REPO=${REPO:-team-redbull/redbull-platform}
CHART_PATH=${CHART_PATH:-gitops/charts/kubevirt-stack}
SKOPEO_IMAGE=${SKOPEO_IMAGE:-quay.io/skopeo/stable:v1.25.1}
ENGINE=${CONTAINER_ENGINE:-podman}
export COPYFILE_DISABLE=1  # macOS tar: no ._ AppleDouble files in the tars

usage() {
  cat <<EOF
Usage: $0 --ref <git ref> [--out <dir>] [--mirror-dir <dir>]

Save every image kubevirt-stack at <git ref> can pull as images/<name>.tar under --out.
  --ref         a release tag (kubevirt-stack/vX.Y-N), a branch or a commit.
  --out         output directory. Default: ./kubevirt-stack-images-<ref>.
  --mirror-dir  read the image list from this directory (a checkout's
                $CHART_PATH/files/upstream/mirror) instead of GitHub.
Re-running resumes: an image whose tar is already there with the right digest is skipped,
so pointing --out at the folder of an earlier release downloads only what changed, and
new-images.txt lists the tars this run wrote (the ones to carry across).

Environment: GITHUB_TOKEN (optional, sent to the GitHub API), SKOPEO_IMAGE (default
$SKOPEO_IMAGE), CONTAINER_ENGINE (podman; docker works too, it only runs skopeo), REPO,
CHART_PATH.
EOF
}

die() { echo "pull-images: $*" >&2; exit 1; }
log() { echo "==> $*" >&2; }
need() { for c in "$@"; do command -v "$c" >/dev/null || die "$c is required"; done; }
# sha256 of stdin, as sha256:<hex> (sha256sum on Linux, shasum on older macOS).
sha() { { command -v sha256sum >/dev/null && sha256sum || shasum -a 256; } | sed 's/^\([0-9a-f]*\).*/sha256:\1/'; }
# The digest of a saved image: its manifest list, kept byte for byte in the tar.
tar_digest() { tar -xOf "$1" "$2/manifest.json" 2>/dev/null | sha; }

github() {  # $1 = path under the chart's mirror dir; the file on stdout
  local auth=()
  [[ -n ${GITHUB_TOKEN:-} ]] && auth=(-H "Authorization: Bearer $GITHUB_TOKEN")
  curl -fsSL --retry 3 -H "Accept: application/vnd.github.raw" ${auth[@]+"${auth[@]}"} \
    "https://api.github.com/repos/$REPO/contents/$CHART_PATH/files/upstream/mirror$1?ref=${ref//\//%2F}"
}

ref= out= mirror_dir=
while (($#)); do
  case $1 in
    --ref) ref=$2; shift 2 ;;
    --out) out=$2; shift 2 ;;
    --mirror-dir) mirror_dir=$2; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; die "unknown option $1" ;;
  esac
done
[[ -n $ref ]] || { usage >&2; die "--ref is required (e.g. kubevirt-stack/v4.22-1)"; }
need "$ENGINE" tar
run_as=()  # docker runs as root, which would leave root-owned files; podman maps the user itself
[[ $ENGINE != docker ]] || run_as=(--user "$(id -u):$(id -g)" -e HOME=/tmp)
[[ -n $mirror_dir ]] || need curl
out=${out:-./kubevirt-stack-images-${ref//\//_}}
mkdir -p "$out/images" "$out/.work"
out=$(cd "$out" && pwd)
work=$out/.work

# The image list (mapping.txt) and the day1 lines.
for file in mapping.txt image-content-sources.yaml; do
  if [[ -n $mirror_dir ]]; then
    cp "$mirror_dir/$file" "$out/" || die "$mirror_dir/$file not found"
  else
    github "/$file" > "$out/$file" || die "$file not found at $ref in github.com/$REPO"
  fi
done

# Each line: source@sha256:...=[FILLED]/redbull-docker/kubevirt-stack/<path>:<tag>. The tar is
# named after the destination path and tag.
lines=()
while IFS= read -r line; do lines+=("$line"); done < <(grep -v -e '^#' -e '^[[:space:]]*$' "$out/mapping.txt")
total=${#lines[@]} n=0 new=()
((total)) || die "$out/mapping.txt lists no images"
for line in "${lines[@]}"; do
  src=${line%%=*} dest=${line#*=}
  [[ $src == *@sha256:* && $dest == *:* ]] || die "not an image list line: $line"
  name=${dest#*/redbull-docker/kubevirt-stack/}
  name=${name//[\/:]/_}
  n=$((n + 1))
  if [[ -s $out/images/$name.tar ]]; then
    # Same name is not enough: a release can re-pin the same tag to another digest.
    if [[ $(tar_digest "$out/images/$name.tar" "$name") == "${src#*@}" ]]; then
      log "[$n/$total] $name: already saved"
      continue
    fi
    log "[$n/$total] $name: saved tar has another digest, saving it again"
  fi
  log "[$n/$total] $src"
  rm -rf "${work:?}/$name"
  # Pulling by digest, skopeo checks the manifest list against it; --preserve-digests makes it
  # fail rather than write anything else.
  "$ENGINE" run --rm --network host --security-opt label=disable ${run_as[@]+"${run_as[@]}"} \
    -v "$work:/w" "$SKOPEO_IMAGE" \
    copy -q --all --preserve-digests --retry-times 3 "docker://$src" "dir:/w/$name"
  tar -C "$work" -cf "$out/images/$name.tar.partial" "$name"
  mv "$out/images/$name.tar.partial" "$out/images/$name.tar"
  rm -rf "${work:?}/$name"
  new+=("images/$name.tar")
done
rmdir "$work" 2>/dev/null || true
: > "$out/new-images.txt"
log "$total images in $out ($(du -sh "$out" | cut -f1)), ${#new[@]} written by this run (new-images.txt)"
if ((${#new[@]})); then
  printf '%s\n' "${new[@]}" > "$out/new-images.txt"
  printf '    %s\n' "${new[@]}" >&2
fi
