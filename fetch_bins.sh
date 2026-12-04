#!/usr/bin/env bash
# Install the newest release assets of every public repo in a GitHub org (Debian/Ubuntu/Arch, x86_64).
# Usage: [FORCE=1] fetch_bins.sh [org] [dest_dir]     Requires: curl, python3, tar, unzip
set -euo pipefail


org="${1:-dotbins-term}"; dest="${2:-$HOME/.local/bin}"; force="${FORCE:-1}"
data="${XDG_DATA_HOME:-$HOME/.local/share}"
opt="$data/dotbins"; state="${XDG_STATE_HOME:-$HOME/.local/state}/dotbins/$org"
api="https://api.github.com"

[[ "$(uname -m)" == x86_64 ]] || { echo "only x86_64 releases exist" >&2; exit 1; }
. /etc/os-release
case "$ID" in
    arch)          target=arch ;;
    debian|ubuntu) target="$ID-${VERSION_ID:-0}"; target="${target%%.*}" ;;
    *)             echo "unsupported distro: $ID" >&2; exit 1 ;;
esac
echo "target: $target"

mkdir -p "$dest" "$opt" "$state"
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT

gh() { curl -fsSL -H "Accept: application/vnd.github+json" \
    ${GITHUB_TOKEN:+-H "Authorization: Bearer $GITHUB_TOKEN"} "$@"; }

# stdin: releases JSON. Prints newest matching release's tag, then "name<TAB>url" per asset.
pick() { python3 -c '
import sys, json
for s in ("-" + sys.argv[1], "-universal"):
    for r in json.load(open("/dev/stdin")) if False else rels:
        pass
' 2>/dev/null; python3 -c '
import sys, json
rels = json.load(sys.stdin)
for s in ("-" + sys.argv[1], "-universal"):
    for r in rels:
        if r["assets"] and not r["draft"] and r["tag_name"].endswith(s):
            print(r["tag_name"])
            for a in r["assets"]:
                print(a["name"], a["browser_download_url"], sep="\t")
            sys.exit()
' "$1"; }

repos=$(gh "$api/orgs/$org/repos?type=public&per_page=100" \
    | python3 -c 'import sys,json; print("\n".join(r["name"] for r in json.load(sys.stdin)))')


install_nerd_fonts() {
    local fonts="$data/fonts/nerd-fonts"
    command -v fc-list >/dev/null || { echo "fc-list not found, skipping font check"; return; }

    for f in JetBrainsMono FiraCode Hack NerdFontsSymbolsOnly; do
        if fc-list : family | grep -qi "$f"; then
            echo "$f is already installed, skipping"
            continue
        fi

        echo "Installing $f..."
        mkdir -p "$fonts/$f"

        curl -fsSL "https://github.com/ryanoasis/nerd-fonts/releases/latest/download/$f.tar.xz" \
            | tar -xJ -C "$fonts/$f" || {
                rm -rf "$fonts/$f"
                echo "Failed to install $f" >&2
            }
    done

    command -v fc-cache >/dev/null && fc-cache -f "$fonts"
}
echo "Installing nerdfonts"
install_nerd_fonts
echo "Installed nerdfonts"


while read -r repo; do
    [[ -n "$repo" && "$repo" != dotbins-meta ]] || continue
    out=$(gh "$api/repos/$org/$repo/releases?per_page=20" | pick "$target") || { echo "skip  $repo (api error)" >&2; continue; }
    tag="${out%%$'\n'*}"
    [[ -n "$tag" ]] || { echo "skip  $repo (no release)" >&2; continue; }
    if [[ "$force" != 1 && -f "$state/$repo" && "$(<"$state/$repo")" == "$tag" ]]; then
        echo "ok    $repo ($tag)"; continue
    fi

    work="$tmp/$repo/x"; mkdir -p "$work"; ok=1
    while IFS=$'\t' read -r name url; do
        f="$tmp/$repo/$name"
        gh -o "$f" "$url" && [[ -s "$f" ]] || { echo "fail  $repo: $name" >&2; ok=0; continue; }
        case "$name" in
            *.tar.*|*.txz|*.tgz) tar -xf "$f" -C "$work" ;;
            *.zip)               unzip -qo "$f" -d "$work" ;;
            *.AppImage)          [[ "$repo" == ImageMagick ]] && name=magick; install -m 755 "$f" "$work/$name" ;;
            *)                   install -m 755 "$f" "$work/$name" ;;
        esac
    done <<< "${out#*$'\n'}"
    ((ok)) || continue

    if [[ "$repo" == stow ]]; then     # published as source tarball
        (cd "$work"/stow-*/ && ./configure --prefix="$HOME/.local" && make install) >/dev/null
    else                               # swap in only after everything downloaded and unpacked
        rm -rf "${opt:?}/$repo"; mv "$work" "$opt/$repo"
        bins=$(find "$opt/$repo" -path '*/bin/*' -type f -executable)
        [[ -n "$bins" ]] || bins=$(find "$opt/$repo" -maxdepth 2 -type f -executable ! -name '*.so*')
        while read -r b; do [[ -n "$b" ]] && ln -sfn "$b" "$dest/${b##*/}"; done <<< "$bins"
    fi
    echo "$tag" > "$state/$repo"; echo "new   $repo ($tag)"
done <<< "$repos"

