#!/usr/bin/env bash
# airgap-images.sh: carry kubevirt-stack's images across the air gap as tar files, with podman.
#
#   Connected side (Linux, podman, internet):
#     ./airgap-images.sh save --ref kubevirt-stack/v0.6.0 --openshift 4.22
#   It writes a bundle directory: one tar per image, this script, the image lists and the
#   skopeo image. Carry the whole directory across.
#
#   Air-gapped side (Linux, podman, reaches the mirror registry):
#     podman login <registry>
#     ./airgap-images.sh push --registry <registry>
#   It pushes every image to <registry>/redbull-docker/kubevirt-stack/... and checks that the
#   registry serves each one under the exact digest the chart pulls.
#
# Why skopeo runs inside podman, and not `podman save`/`podman load`: the chart pulls every
# image by the digest of its manifest list (all architectures), and a hosted cluster's mirror
# redirects digest pulls only. `podman save` keeps one architecture and `podman push` writes a
# new manifest, so the registry would hold each image under a different digest and every pull
# would miss the mirror. skopeo's `dir:` format keeps the manifests byte for byte. The skopeo
# image itself travels as a plain `podman save` tar (its own digest does not matter), so
# neither side needs anything but podman.
#
# Run `./airgap-images.sh --help` for every option.
set -euo pipefail

REPO=${REPO:-team-redbull/redbull-platform}
CHART_PATH=${CHART_PATH:-gitops/charts/kubevirt-stack}
SKOPEO_IMAGE=${SKOPEO_IMAGE:-quay.io/skopeo/stable:v1.25.1}
PLACEHOLDER='[FILLED]'

usage() {
  cat <<EOF
Usage:
  $0 save --ref <git ref> [--openshift <4.N>]... [--out <dir>] [--mirror-dir <dir>]
  $0 push --registry <host[:port]> [--bundle <dir>] [--authfile <file>]
          [--ca-cert <file> | --insecure]

save   Download the image lists of kubevirt-stack at <git ref> from github.com/$REPO
       and save every image as images/<name>.tar under --out.
         --ref         a release tag (kubevirt-stack/vX.Y.Z), a branch or a commit.
         --openshift   an OpenShift minor your KV clusters run, e.g. 4.22. Repeat it for
                       several. Default: every minor the chart supports. The images every
                       cluster needs (KubeVirt, CDI, CNAO, ...) are always included.
         --out         bundle directory. Default: ./kubevirt-stack-images-<ref>.
         --mirror-dir  read the image lists from this directory (a checkout's
                       $CHART_PATH/files/upstream/mirror) instead of GitHub.
       Re-running resumes: an image whose tar is already there is skipped.
       GITHUB_TOKEN, if set, is sent to the GitHub API (only needed for rate limits).

push   Push every image of a bundle to the mirror registry, then check each digest.
         --registry    the mirror registry host, what replaces $PLACEHOLDER in the image lists.
         --bundle      bundle directory. Default: the directory this script is in.
         --authfile    registry credentials. Default: \$REGISTRY_AUTH_FILE, else podman
                       login's file (\${XDG_RUNTIME_DIR}/containers/auth.json).
         --ca-cert     CA certificate (PEM) of the registry. Default:
                       /etc/containers/certs.d/<registry>/ when it exists.
         --insecure    skip TLS verification.

Environment: SKOPEO_IMAGE (default $SKOPEO_IMAGE), REPO, CHART_PATH.
EOF
}

die() { echo "airgap-images: $*" >&2; exit 1; }
log() { echo "==> $*" >&2; }

# skopeo in a container. WORK is mounted at /w; MOUNTS adds credentials and certificates.
WORK=
MOUNTS=()
skopeo() {
  podman run --rm --network host --security-opt label=disable \
    -v "$WORK:/w" ${MOUNTS[@]+"${MOUNTS[@]}"} "$SKOPEO_IMAGE" "$@"
}

# One mapping line, `source@sha256:...=[FILLED]/redbull-docker/kubevirt-stack/<path>:<tag>`,
# into SRC, DIGEST, DEST and NAME (the tar's name, from the destination path and tag).
parse() {
  SRC=${1%%=*}
  DEST=${1#*=}
  DIGEST=${SRC#*@}
  [[ $SRC == *@sha256:* && $DEST == "$PLACEHOLDER"/*:* ]] || die "not a mapping line: $1"
  local rel=${DEST#"$PLACEHOLDER"/}
  rel=${rel#redbull-docker/kubevirt-stack/}
  NAME=${rel//[\/:]/_}
}

# The mapping lines of the given files, without comments and blank lines.
mapping_lines() { grep -hv -e '^#' -e '^[[:space:]]*$' "$@"; }

need() { for c in "$@"; do command -v "$c" >/dev/null || die "$c is required"; done; }

github() {  # $1 = path under the chart's mirror dir, $2 = Accept type; the body on stdout
  local auth=()
  [[ -n ${GITHUB_TOKEN:-} ]] && auth=(-H "Authorization: Bearer $GITHUB_TOKEN")
  curl -fsSL --retry 3 -H "Accept: $2" ${auth[@]+"${auth[@]}"} \
    "https://api.github.com/repos/$REPO/contents/$CHART_PATH/files/upstream/mirror$1?ref=${REF//\//%2F}"
}

save() {
  local ref= out= mirror_dir= minors=()
  while (($#)); do
    case $1 in
      --ref) ref=$2; shift 2 ;;
      --openshift) minors+=("$2"); shift 2 ;;
      --out) out=$2; shift 2 ;;
      --mirror-dir) mirror_dir=$2; shift 2 ;;
      *) usage >&2; die "save: unknown option $1" ;;
    esac
  done
  [[ -n $ref ]] || die "save: --ref is required (e.g. kubevirt-stack/v0.6.0)"
  need podman tar sha256sum
  REF=$ref
  out=${out:-./kubevirt-stack-images-${ref//\//_}}
  mkdir -p "$out/images" "$out/.work"
  out=$(cd "$out" && pwd)
  WORK=$out/.work

  # The image lists: mapping-common.txt plus one mapping-<minor>.txt per OpenShift minor.
  local file
  if [[ -n $mirror_dir ]]; then
    log "image lists from $mirror_dir"
    if ((${#minors[@]} == 0)); then
      for file in "$mirror_dir"/mapping-4.*.txt; do minors+=("$(basename "$file" .txt | sed 's/^mapping-//')"); done
    fi
    for file in common "${minors[@]}"; do
      [[ -f $mirror_dir/mapping-$file.txt ]] || die "$mirror_dir/mapping-$file.txt not found"
      cp "$mirror_dir/mapping-$file.txt" "$out/"
    done
    cp "$mirror_dir/image-content-sources.yaml" "$out/"
  else
    need curl
    log "image lists from github.com/$REPO at $ref"
    if ((${#minors[@]} == 0)); then
      mapfile -t minors < <(github "" application/vnd.github+json \
        | grep -o '"name": *"mapping-4\.[0-9]*\.txt"' | sed 's/.*"mapping-\(.*\)\.txt"/\1/') \
        || die "cannot list $CHART_PATH/files/upstream/mirror at $ref"
      ((${#minors[@]})) || die "no image lists in $CHART_PATH/files/upstream/mirror at $ref"
    fi
    for file in common "${minors[@]}"; do
      github "/mapping-$file.txt" application/vnd.github.raw > "$out/mapping-$file.txt" \
        || die "mapping-$file.txt not found at $ref"
    done
    github /image-content-sources.yaml application/vnd.github.raw > "$out/image-content-sources.yaml"
  fi
  # Lists left over from an earlier run with other minors would be pushed too.
  for file in "$out"/mapping-*.txt; do
    local group=${file##*/mapping-}; group=${group%.txt}
    [[ $group == common ]] || printf '%s\n' "${minors[@]}" | grep -Fqx "$group" || rm -f "$file"
  done
  cp "${BASH_SOURCE[0]}" "$out/airgap-images.sh"
  chmod +x "$out/airgap-images.sh"
  log "OpenShift minors: ${minors[*]}"

  if [[ ! -s $out/skopeo.tar ]]; then
    log "skopeo image $SKOPEO_IMAGE"
    podman pull -q "$SKOPEO_IMAGE" >/dev/null
    podman save -q -o "$out/skopeo.tar.partial" "$SKOPEO_IMAGE"
    mv "$out/skopeo.tar.partial" "$out/skopeo.tar"
  fi

  local lines line n=0 total got sums=(skopeo.tar)
  mapfile -t lines < <(mapping_lines "$out"/mapping-*.txt | sort -u)
  total=${#lines[@]}
  for line in "${lines[@]}"; do
    parse "$line"
    n=$((n + 1))
    sums+=("images/$NAME.tar")
    if [[ -s $out/images/$NAME.tar ]]; then
      log "[$n/$total] $NAME: already saved"
      continue
    fi
    log "[$n/$total] $SRC"
    rm -rf "${WORK:?}/$NAME"
    skopeo copy -q --all --preserve-digests --retry-times 3 "docker://$SRC" "dir:/w/$NAME"
    # dir: keeps the manifest list as it was served, so its hash is the pinned digest.
    got=sha256:$(sha256sum < "$WORK/$NAME/manifest.json" | cut -d' ' -f1)
    [[ $got == "$DIGEST" ]] || die "$SRC: saved manifest is $got"
    tar -C "$WORK" -cf "$out/images/$NAME.tar.partial" "$NAME"
    mv "$out/images/$NAME.tar.partial" "$out/images/$NAME.tar"
    rm -rf "${WORK:?}/$NAME"
  done
  rmdir "$WORK" 2>/dev/null || true
  (cd "$out" && sha256sum "${sums[@]}" > SHA256SUMS)
  log "saved $total images: $out ($(du -sh "$out" | cut -f1))"
  log "carry that directory across, then run there: ./airgap-images.sh push --registry <host>"
}

push() {
  local registry= bundle= authfile= ca= insecure=false
  while (($#)); do
    case $1 in
      --registry) registry=$2; shift 2 ;;
      --bundle) bundle=$2; shift 2 ;;
      --authfile) authfile=$2; shift 2 ;;
      --ca-cert) ca=$2; shift 2 ;;
      --insecure) insecure=true; shift ;;
      *) usage >&2; die "push: unknown option $1" ;;
    esac
  done
  [[ -n $registry ]] || die "push: --registry is required"
  [[ $registry != */* ]] || die "push: --registry is a host[:port] only, the path comes from the image lists"
  need podman tar sha256sum
  bundle=$(cd "${bundle:-$(dirname "${BASH_SOURCE[0]}")}" && pwd)
  [[ -f $bundle/SHA256SUMS ]] || die "$bundle is not a bundle (no SHA256SUMS); run save first"

  log "checking the bundle's files"
  (cd "$bundle" && sha256sum --quiet -c SHA256SUMS) || die "bundle files are damaged or missing"

  if ! podman image exists "$SKOPEO_IMAGE"; then
    log "loading the skopeo image"
    podman load -q -i "$bundle/skopeo.tar" >/dev/null
  fi

  WORK=$(mktemp -d "$bundle/.push.XXXXXX")
  trap 'rm -rf "$WORK"' EXIT
  local src_opts=() dest_opts=()
  authfile=${authfile:-${REGISTRY_AUTH_FILE:-${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/containers/auth.json}}
  if [[ -f $authfile ]]; then
    MOUNTS+=(-v "$(cd "$(dirname "$authfile")" && pwd)/$(basename "$authfile"):/auth.json:ro")
    src_opts+=(--authfile /auth.json); dest_opts+=(--dest-authfile /auth.json)
  else
    log "no credentials file ($authfile): pushing anonymously; run 'podman login $registry' if it needs a login"
  fi
  if $insecure; then
    src_opts+=(--tls-verify=false); dest_opts+=(--dest-tls-verify=false)
  else
    local certs=
    if [[ -n $ca ]]; then
      certs=$WORK/certs; mkdir "$certs"; cp "$ca" "$certs/ca.crt"
    elif [[ -d /etc/containers/certs.d/$registry ]]; then
      certs=/etc/containers/certs.d/$registry
    fi
    if [[ -n $certs ]]; then
      MOUNTS+=(-v "$certs:/certs:ro")
      src_opts+=(--cert-dir /certs); dest_opts+=(--dest-cert-dir /certs)
    fi
  fi

  local lines line n=0 total got
  mapfile -t lines < <(mapping_lines "$bundle"/mapping-*.txt | sort -u)
  total=${#lines[@]}
  for line in "${lines[@]}"; do
    parse "$line"
    n=$((n + 1))
    DEST=$registry${DEST#"$PLACEHOLDER"}
    log "[$n/$total] $DEST"
    tar -C "$WORK" -xf "$bundle/images/$NAME.tar"
    skopeo copy -q --all --preserve-digests --retry-times 3 ${dest_opts[@]+"${dest_opts[@]}"} \
      "dir:/w/$NAME" "docker://$DEST"
    rm -rf "${WORK:?}/$NAME"
    # What a node will ask for: the mirror repository at the pinned digest.
    got=sha256:$(skopeo inspect --raw ${src_opts[@]+"${src_opts[@]}"} "docker://${DEST%:*}@$DIGEST" \
      | sha256sum | cut -d' ' -f1)
    [[ $got == "$DIGEST" ]] || die "${DEST%:*}@$DIGEST: the registry serves $got"
  done

  sed "s|$(printf '%s' "$PLACEHOLDER" | sed 's/[][]/\\&/g')|$registry|" \
    "$bundle/image-content-sources.yaml" > "$bundle/image-content-sources.$registry.yaml"
  log "pushed and checked $total images"
  log "add the lines of $bundle/image-content-sources.$registry.yaml to every KV cluster's day1 file"
}

case ${1:-} in
  save) shift; save "$@" ;;
  push) shift; push "$@" ;;
  -h|--help|help) usage ;;
  *) usage >&2; exit 2 ;;
esac
