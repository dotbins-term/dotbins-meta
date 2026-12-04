#!/usr/bin/env bash
# Install newest release assets of every public repo in a GitHub org (Debian/Ubuntu/Arch, x86_64).
# Usage: [FORCE=1] fetch_bins.sh [org] [dest_dir]   Requires: curl, python3, tar, unzip
set -euo pipefail

org="${1:-dotbins-term}"; dest="${2:-$HOME/.local/bin}"; force="${FORCE:-0}"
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
target = sys.argv[1]
rels = json.load(sys.stdin)
for suffix in ("-" + target, "-universal"):
    for r in rels:
        if r["draft"] or not r["assets"]: continue
        hits = [a for a in r["assets"]
                if r["tag_name"].endswith(suffix) or suffix[1:] in a["name"]]
        if hits:
            print(r["tag_name"])
            for a in hits:
                print(a["name"], a["browser_download_url"], sep="\t")
            sys.exit()
' "$1"; }

repos=$(gh "$api/orgs/$org/repos?type=public&per_page=100" \
    | python3 -c 'import sys,json; print("\n".join(r["name"] for r in json.load(sys.stdin)))')
[[ -n "$repos" ]] || { echo "no repos found for org '$org'" >&2; exit 1; }

install_nerd_fonts() {
    local fonts="$data/fonts/nerd-fonts"
    command -v fc-list >/dev/null || { echo "fc-list not found, skipping fonts"; return; }
    for f in JetBrainsMono FiraCode Hack NerdFontsSymbolsOnly; do
        case "$f" in
            NerdFontsSymbolsOnly) pat="Symbols Nerd Font" ;;
            *)                    pat="$f" ;;
        esac
        if fc-list : family | grep -qi "$pat"; then
            echo "$f is already installed, skipping"; continue
        fi
        echo "Installing $f..."
        mkdir -p "$fonts/$f"
        curl -fsSL "https://github.com/ryanoasis/nerd-fonts/releases/latest/download/$f.tar.xz" \
            | tar -xJ -C "$fonts/$f" || { rm -rf "$fonts/$f"; echo "Failed to install $f" >&2; }
    done
    command -v fc-cache >/dev/null && fc-cache -f "$fonts"
}
echo "Installing nerdfonts"; install_nerd_fonts; echo "Installed nerdfonts"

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

    if [[ "$repo" == stow ]]; then
        (cd "$work"/stow-*/ && ./configure --prefix="$HOME/.local" && make install) >/dev/null
    else
        rm -rf "${opt:?}/$repo"; mv "$work" "$opt/$repo"
        # Link only real executables, skipping libs/scripts/docs.
        while IFS= read -r b; do
            [[ -n "$b" ]] && ln -sfn "$b" "$dest/${b##*/}"
        done < <(find "$opt/$repo" -type f -perm -u+x \
                    ! -name '*.so*' ! -name '*.sh' ! -name '*.md' ! -name 'LICENSE*' \
                    ! -path '*/share/*' ! -path '*/lib/*')
    fi
    echo "$tag" > "$state/$repo"; echo "new   $repo ($tag)"
done <<< "$repos"  
