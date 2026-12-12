#!/usr/bin/env bash
# push-images.sh <registry host[:port]>: push the tars of pull-images.sh to the mirror, digests kept.
#
# Air-gapped side. Run it in the folder that holds mapping.txt and images/ (pull-images.sh's
# output; the tars may have been carried one by one). Log in first: skopeo login <registry>.
# Each image goes to <registry>/redbull-docker/kubevirt-stack/<path>:<tag> (mapping.txt), and
# the registry is then asked for it by the digest the chart pulls; a mismatch stops the run.
# Re-running is safe: skopeo skips what the registry already has.
#
# skopeo is required (RHEL: dnf install skopeo). Never podman load + podman push: they keep one
# architecture and write a new manifest, so the mirror would miss every pinned digest.
set -euo pipefail
registry=${1:?usage: $0 <registry host[:port]>}
command -v skopeo >/dev/null || { echo "skopeo is required" >&2; exit 1; }
work=$(mktemp -d ./.push.XXXXXX)
trap 'rm -rf "$work"' EXIT
grep -v -e '^#' -e '^[[:space:]]*$' mapping.txt | while IFS= read -r line; do
  src=${line%%=*}; dest=${line#*=}; digest=${src#*@}
  name=${dest#*/redbull-docker/kubevirt-stack/}; name=${name//[\/:]/_}
  dest=$registry${dest#"[FILLED]"}
  echo "==> $dest"
  tar -C "$work" -xf "images/$name.tar"
  skopeo copy -q --all --preserve-digests --retry-times 3 "dir:$work/$name" "docker://$dest"
  rm -rf "${work:?}/$name"
  # What a node will ask the mirror for: the repository at the pinned digest.
  got=sha256:$(skopeo inspect --raw "docker://${dest%:*}@$digest" | sha256sum | cut -d' ' -f1)
  [ "$got" = "$digest" ] || { echo "WRONG digest at ${dest%:*}: got $got, want $digest" >&2; exit 1; }
done
echo "pushed and checked $(grep -vc '^#' mapping.txt) images"
