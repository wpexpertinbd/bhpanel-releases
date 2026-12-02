#!/bin/bash
# Signs BHPanel <version> and publishes it to the beta channel.
#
#   ci/publish.sh <version> <approved x86_64 sha256> <approved aarch64 sha256> <approved security: yes|no>
#       needs BHP_RELEASE_KEY, GH_TOKEN (this repo) and BHPANEL_READ_TOKEN
#       (read-only on the private wpexpertinbd/bhpanel)
#
# The build comes from the bhpanel repo's prerelease build-<version>, pulled
# with a read-only token. Only the exact bytes the owner approved (the
# checksums and the security flag publish.yml's check job showed him) are ever
# signed. A version is published once: a second publish of the same version is
# refused. The signature is made and checked against the key servers trust
# BEFORE anything is created here.
#
# The manifest names each file with its sha256 and size - no URLs: a server
# fetches the files from the mirror it took the manifest from.
set -euo pipefail
V="${1:?version}"
APPROVED_X86="${2:?approved x86_64 sha256}"
APPROVED_ARM="${3:?approved aarch64 sha256}"
APPROVED_SEC="${4:?approved security flag}"
[[ "$V" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "not a version: $V"; exit 1; }
[[ "$APPROVED_X86" =~ ^[0-9a-f]{64}$ && "$APPROVED_ARM" =~ ^[0-9a-f]{64}$ ]] || { echo "not sha256 values"; exit 1; }
[[ "$APPROVED_SEC" =~ ^(yes|no)$ ]] || { echo "the security flag must be yes or no"; exit 1; }
: "${BHP_RELEASE_KEY:?}" "${GH_TOKEN:?}" "${BHPANEL_READ_TOKEN:?}"
REPO="${GITHUB_REPOSITORY:-wpexpertinbd/bhpanel-releases}"
# The oldest panel this release's installer upgrades from.
MIN_FROM=0.2.20
# The public half of the release key - built into bhpaneld
# (panelReleasePublicKeys) and the mirror (server/release-sync.sh).
RELEASE_PUB=AikuERko5esVXrO+/Zp6juc4CXu73p5tcmwpRFfB89A=
HERE="$(cd "$(dirname "$0")/.." && pwd)"
W="$(mktemp -d)"
trap 'rm -rf "$W"' EXIT

(cd "$HERE/tool" && go build -o "$W/bhp-release" .)
mkdir "$W/in"
GH_TOKEN="$BHPANEL_READ_TOKEN" gh release download "build-$V" --repo wpexpertinbd/bhpanel --dir "$W/in"
cd "$W/in"

files='{}'
for a in x86_64 aarch64; do
  f="bhpanel-$V-linux-$a.tar.gz"
  sha256sum -c "$f.sha256"
  sum=$(sha256sum "$f" | cut -d' ' -f1)
  if [ "$a" = x86_64 ]; then want="$APPROVED_X86"; else want="$APPROVED_ARM"; fi
  [ "$sum" = "$want" ] || { echo "$f changed after it was approved ($sum, approved $want) - not signing"; exit 1; }
  size=$(stat -c %s "$f")
  files=$(jq -c --arg a "$a" --arg n "$f" --arg s "$sum" --argjson z "$size" '. + {($a): {name: $n, sha256: $s, size: $z}}' <<<"$files")
done

# security_fix: the newest release so far that fixed a security problem -
# this one when it was approved as one, else what the beta channel already
# said (checked against the release key first). A panel older than it shows
# the update as urgent; panels before 0.2.80 ignore the field.
sec=no
if [ -f security.txt ]; then
  [ "$(cat security.txt)" = yes ] || { echo "security.txt must say yes"; exit 1; }
  sec=yes
fi
[ "$sec" = "$APPROVED_SEC" ] || { echo "the security flag changed after it was approved ($sec, approved $APPROVED_SEC) - not signing"; exit 1; }
fix=""
beta_older=no
if ! prev=$(gh release view channel-beta --repo "$REPO" --json tagName 2>&1); then
  # Only "there is no beta channel yet" means there is no earlier fix; any
  # other failure would sign this release without it (Codex).
  grep -q 'release not found' <<<"$prev" || { echo "the beta channel could not be looked up: $prev"; exit 1; }
else
  gh release download channel-beta --repo "$REPO" --dir "$W/prev" --pattern 'manifest.json*' \
    || { echo "the beta channel's current manifest could not be downloaded"; exit 1; }
  "$W/bhp-release" verify "$W/prev/manifest.json" "$W/prev/manifest.json.sig" "$RELEASE_PUB" \
    || { echo "the beta channel's current manifest does not verify"; exit 1; }
  # Beta only moves forward: an older version (one pruned from here, say)
  # is never signed again.
  cur=$(jq -r '.version // ""' "$W/prev/manifest.json")
  [[ "$cur" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "the beta manifest's version is not a version: $cur"; exit 1; }
  [ "$cur" != "$V" ] && [ "$(printf '%s\n%s\n' "$cur" "$V" | sort -V | tail -1)" = "$V" ] \
    || { echo "$V is not newer than beta's $cur - a version is published once, and beta only moves forward"; exit 1; }
  beta_older=yes
  fix=$(jq -r '.security_fix // ""' "$W/prev/manifest.json")
  [ -z "$fix" ] || [[ "$fix" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "the beta manifest's security_fix is not a version: $fix"; exit 1; }
fi
if [ "$sec" = yes ]; then fix="$V"; fi
echo "security_fix: ${fix:-none}"

# The one-line installer (install/install.sh) travels with the release, named
# by sha256 in the signed manifest: the mirror serves it only when it matches.
cp "$HERE/install/install.sh" install.sh
inst=$(jq -n --arg s "$(sha256sum install.sh | cut -d' ' -f1)" --argjson z "$(stat -c %s install.sh)" '{sha256: $s, size: $z}')

# Signed and checked FIRST: nothing is created in this repo unless the
# signature is good.
jq -n --arg v "$V" --arg min "$MIN_FROM" --arg p "$(date -u +%FT%TZ)" --argjson f "$files" --argjson i "$inst" --arg fix "$fix" \
  '{schema: 1, channel: "beta", version: $v, published: $p, min_from: $min, files: $f, install_script: $i}
   + (if $fix == "" then {} else {security_fix: $fix} end)' > "$W/manifest.json"
BHP_RELEASE_KEY="$BHP_RELEASE_KEY" "$W/bhp-release" sign "$W/manifest.json" "$W/manifest.json.sig"
# Checked the way a server checks it: against the key servers have built in
# (a secret replaced by mistake would sign releases no server accepts).
"$W/bhp-release" verify "$W/manifest.json" "$W/manifest.json.sig" "$RELEASE_PUB" \
  || { echo "the secret BHP_RELEASE_KEY is not the key servers trust ($RELEASE_PUB)"; exit 1; }

# A version is published once: the signed beta channel decides that, above
# (it must name an older version). A v<version> here while beta does not yet
# name it is a run that broke half-way - removed, and published again. Only
# when a verified beta names an OLDER version: stable comes only from beta, so
# nothing can still name this one (without a beta channel, it is refused).
if gh release view "v$V" --repo "$REPO" >/dev/null 2>&1; then
  [ "$beta_older" = yes ] || { echo "v$V exists and there is no verified beta channel to show it unpublished - not touching it"; exit 1; }
  echo "v$V is an unfinished earlier attempt (beta does not name it) - removing it and publishing again"
  gh release delete "v$V" --repo "$REPO" --yes --cleanup-tag
fi
# The version's own release: the files, once.
gh release create "v$V" --repo "$REPO" --title "BHPanel $V" \
  --notes "Signed BHPanel release $V. Servers install it through their panel's updater; the checksums are in the channel manifests."
gh release upload "v$V" --repo "$REPO" bhpanel-"$V"-linux-*.tar.gz bhpanel-"$V"-linux-*.tar.gz.sha256 install.sh

if ! gh release view channel-beta --repo "$REPO" >/dev/null 2>&1; then
  gh release create channel-beta --repo "$REPO" --prerelease --title "Channel: beta" \
    --notes "The beta channel's signed manifest. The newest is the one here."
fi
# The same signed manifest kept with the version itself: channel-beta moves on
# with every release, and promote.sh takes a version only from what its beta
# servers really got - a week later, when beta names a newer one. Kept BEFORE
# beta moves to it, so no version reaches beta without its own copy (Codex).
cp "$W/manifest.json" "$W/manifest-beta.json"
cp "$W/manifest.json.sig" "$W/manifest-beta.json.sig"
gh release upload "v$V" --repo "$REPO" --clobber "$W/manifest-beta.json" "$W/manifest-beta.json.sig"
gh release upload channel-beta --repo "$REPO" --clobber "$W/manifest.json" "$W/manifest.json.sig"
cat "$W/manifest.json"

echo "published $V to beta"
# Only the versions a channel names stay on GitHub (servers use the mirror).
bash "$HERE/ci/prune.sh" || echo "pruning old releases failed - nothing else is affected"
