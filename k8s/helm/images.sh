#!/usr/bin/env bash
# Moves the chart's own images (gateway, p2p, gifs, buffer) to the builds Docker Hub's :main tags point at now.
# Prints what changed and raises the chart's version. Needs git, curl and jq. The chat relay and LiveKit are changed by hand, with install.sh.
set -Eeuo pipefail
values=$(dirname -- "$0")/distortion/values.yaml
for part in gateway p2p gifs buffer; do
  repo=toughspirit/distortion-$part
  tags=$(curl -fsS --retry 3 "https://hub.docker.com/v2/repositories/$repo/tags?page_size=100")
  digest=$(jq -r '.results[] | select(.name == "main") | .digest' <<<"$tags")
  commit=$(jq -r --arg d "$digest" '[.results[] | select(.digest == $d and (.name | test("^[0-9a-f]{8}$"))) | .name][0] // empty' <<<"$tags")
  [[ $digest == sha256:* && -n $commit ]] || { echo "$repo: no commit tag has the digest of :main" >&2; exit 1; }
  new=docker.io/$repo:$commit@$digest
  old=$(sed -n "s/^  $part: //p" "$values")
  [[ -n $old ]] || { echo "$values has no image $part" >&2; exit 1; }
  [[ $old == "$new" ]] && continue
  sed -i "s|^  $part: .*|  $part: $new|" "$values"
  echo "$part ${old%@*} -> ${new%@*}"
done

# A new chart version for new images; appVersion names the gateway's build.
chart=$(dirname -- "$values")/Chart.yaml
if ! git -C "$(dirname -- "$values")" diff --quiet -- values.yaml; then
  commit=$(sed -n 's/^  gateway: .*:\([0-9a-f]*\)@.*/\1/p' "$values")
  old=$(sed -n 's/^version: //p' "$chart")
  sed -i "s/^version: .*/version: ${old%.*}.$((${old##*.} + 1))/; s/^appVersion: .*/appVersion: \"$commit\"/" "$chart"
fi
