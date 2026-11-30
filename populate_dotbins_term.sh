#!/usr/bin/env bash
# Mirror upstream repos into a GitHub org and publish binary releases, per build target.
#
# Order: outer loop over releases, inner loop over repos:
#   universal   for each repo: mirror (create org repo if missing, sync branches+tags; cached,
#               incremental), then no-build assets (upstream binary, script, url) → "v<ts>"
#   <target>    for each <target>.Dockerfile: build every source repo in it → "v<ts>-<target>"
#   prune       keep the newest $KEEP_RELEASES releases per target
#
# Usage:  ./populate.sh [owner]                         all repos
#         source populate.sh; github_build <url> [owner] one repo
#         TARGETS="arch debian-11" ./populate.sh        only some targets
#
# Requires: git, curl, jq, base64, pass (entry: business/social_networks/github_dotbins_term_token),
#   docker or podman (rootless is fine) + <target>.Dockerfile files next to this script.
#   PKGBUILD repos need an arch*.Dockerfile. Any Linux host.
# Token: fine-grained PAT, Resource owner = dotbins-term, All repositories,
#   Repository permissions: Administration (RW), Contents (RW), Metadata (R)
# NOTE: intentionally no top-level `set -e` — this file is meant to be sourced.

URLS_FILE="$(dirname "$(realpath "${BASH_SOURCE[0]}")")/urls.txt"
# print URLs from $URLS_FILE, without comments and blank lines
load_urls() {
    [[ -r "$URLS_FILE" ]] || { echo "can't read $URLS_FILE" >&2; return 1; }
    sed 's/[[:space:]]*#.*//; s/^[[:space:]]*//; s/[[:space:]]*$//; /^$/d' "$URLS_FILE"
}  


# Optional overrides. Missing key = auto:
#   upstream release asset (universal) → else build per target: makepkg / go / cargo / configure+make
#   "cmd:path"          build in every target image, upload path
#   ":path"             upload a repo file as-is (universal)
#   "upstream:<regex>"  pick specific upstream release assets (universal)
#   "url:<url> [...]"   re-host files from anywhere (universal)
#   "none"              never attach assets
declare -A BUILD_RECIPE=(
    [stow]="url:https://ftp.gnu.org/gnu/stow/stow-2.4.1.tar.gz"
    [password-store]=":src/password-store.sh"
    [fontpreview]=":fontpreview"
    [unrar]="url:https://www.rarlab.com/rar/rarlinux-x64-712.tar.gz"
    # kitty has a go.mod at the root, so auto-detect would run `go build .` and fail
    [kitty]="upstream:x86_64.*\\.txz\$"
    # ImageMagick's libtool wrapper isn't an ELF; build static so utilities/magick is a real binary
    [ImageMagick]="./configure --disable-shared --enable-static --without-modules && make -j\"\$(nproc)\":utilities/magick"
)

declare -A ASSET_NAME=( [password-store]=pass )   # rename when a release has a single asset

SOURCE_BUILD="${SOURCE_BUILD:-all}"   # all = build every repo per target; missing = only when upstream has no asset

KEEP_RELEASES="${KEEP_RELEASES:-3}"
DOCKERFILE_DIR="${DOCKERFILE_DIR:-$(dirname "$(realpath "${BASH_SOURCE[0]}")")}"
CACHE_DIR="${CACHE_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/dotbins}"   # mirrors + build outputs (not /tmp)
API="https://api.github.com"
UPLOADS="https://uploads.github.com"

# ---------------------------------------------------------------- helpers

ts()   { printf '[%s +%ss] %s\n' "$(date +%T)" "$SECONDS" "$*" >&2; }
die()  { echo "$1 (HTTP $(tail -n1 <<< "$2")): $(sed '$d' <<< "$2")" >&2; exit 1; }
code() { tail -n1 <<< "$1"; }
body() { sed '$d' <<< "$1"; }

# prints "<body>\n<http_code>"
gh_api() {
    local method="$1" path="$2"; shift 2
    curl -s -w '\n%{http_code}' -X "$method" "$API$path" \
        -H "Authorization: Bearer $TOKEN" \
        -H "Accept: application/vnd.github+json" \
        -H "X-GitHub-Api-Version: 2022-11-28" "$@"
}

repo_of()  { basename "$1" .git; }
git_auth() { git -c http.extraHeader="Authorization: Basic $(printf 'x-access-token:%s' "$TOKEN" | base64 -w0)" "$@"; }

list_targets() {
    if [[ -n "${TARGETS:-}" ]]; then
        tr ' ' '\n' <<< "$TARGETS" | sed '/^$/d'
    else
        find "$DOCKERFILE_DIR" -maxdepth 1 -name '*.Dockerfile' -printf '%f\n' | sed 's/\.Dockerfile$//' | sort
    fi
}

# run one step in a subshell with errexit really on. Must be called as a plain statement
# (not after if/&&/||): in those contexts bash ignores set -e, even inside the subshell.
step() { ( set -euo pipefail; "$@" ); }

# ---------------------------------------------------------------- phase 1: mirror

mirror_repo() {
    local url="$1" owner="$2" repo dir r head
    repo=$(repo_of "$url"); dir="$CACHE_DIR/$repo"
    mkdir -p "$dir"

    ts "[$repo] checking/creating $owner/$repo"
    r=$(gh_api GET "/repos/$owner/$repo")
    if [[ "$(code "$r")" == 404 ]]; then
        r=$(gh_api POST "/orgs/$owner/repos" -d "$(jq -n --arg n "$repo" --arg u "$url" \
            '{name:$n, description:("mirror of "+$u), homepage:$u,
              has_issues:false, has_wiki:false, has_projects:false}')")
        [[ "$(code "$r")" == 201 ]] || die "failed to create $owner/$repo" "$r"
        gh_api PUT "/repos/$owner/$repo/actions/permissions" -d '{"enabled":false}' >/dev/null
    elif [[ "$(code "$r")" != 200 ]]; then
        die "unexpected response checking $owner/$repo" "$r"
    fi

    # GitHub has no pull-mirrors: keep a local bare mirror and push from it
    if [[ -d "$dir/mirror.git" ]]; then
        ts "[$repo] fetching upstream"
        git -C "$dir/mirror.git" fetch --quiet --prune origin \
            '+refs/heads/*:refs/heads/*' '+refs/tags/*:refs/tags/*'
        head=$(git -C "$dir/mirror.git" ls-remote --symref origin HEAD | awk '/^ref:/ {print $2; exit}')
        [[ -z "$head" ]] || git -C "$dir/mirror.git" symbolic-ref HEAD "$head"
    else
        ts "[$repo] cloning upstream"
        git clone --quiet --bare "$url" "$dir/mirror.git"
    fi
    # pushing from a shallow clone fails with "did not receive expected object"
    if [[ "$(git -C "$dir/mirror.git" rev-parse --is-shallow-repository)" == true ]]; then
        git -C "$dir/mirror.git" fetch --quiet --unshallow --tags
    fi

    local remote="https://github.com/$owner/$repo.git"
    ts "[$repo] pushing branches"
    # explicit refspecs, not --mirror: that would also push refs/pull/*, which GitHub rejects
    git_auth -C "$dir/mirror.git" push --quiet --force "$remote" \
        'refs/heads/*:refs/heads/*' '^refs/heads/dependabot/*'

    local -a remote_tags=() new_tags=()
    local -A have=()
    local t
    mapfile -t remote_tags < <(git_auth -C "$dir/mirror.git" ls-remote --tags "$remote" \
        | awk '{print $2}' | sed 's#^refs/tags/##; s/\^{}$//' | sort -u)
    for t in "${remote_tags[@]}"; do have[$t]=1; done
    while read -r t; do
        [[ -n "$t" && -z "${have[${t#refs/tags/}]:-}" ]] && new_tags+=("$t:$t")
    done < <(git -C "$dir/mirror.git" for-each-ref --format='%(refname)' refs/tags)
    ts "[$repo] pushing ${#new_tags[@]} new tags"
    local i
    for ((i = 0; i < ${#new_tags[@]}; i += 500)); do
        git_auth -C "$dir/mirror.git" push --quiet --force "$remote" "${new_tags[@]:i:500}"
    done

    git -C "$dir/mirror.git" symbolic-ref --short HEAD > "$dir/default_branch"
    r=$(gh_api PATCH "/repos/$owner/$repo" -d "$(jq -n --arg b "$(<"$dir/default_branch")" '{default_branch:$b}')")
    [[ "$(code "$r")" == 200 ]] || die "failed to set default branch on $owner/$repo" "$r"
}

# ---------------------------------------------------------------- releases

# create release $3 on $1/$2 and upload every file in dir $4 (none = source archives only)
make_release() {
    local owner="$1" repo="$2" tag="$3" dir="$4" r id f asset
    local -a files=()
    mapfile -t files < <(find "$dir" -maxdepth 1 -type f 2>/dev/null | sort)
    ts "[$repo] creating release $tag (${#files[@]} assets)"
    r=$(gh_api POST "/repos/$owner/$repo/releases" -d "$(jq -n --arg t "$tag" \
        --arg c "$(<"$CACHE_DIR/$repo/default_branch")" '{tag_name:$t, name:$t, target_commitish:$c}')")
    [[ "$(code "$r")" == 201 ]] || die "failed to create release $tag on $owner/$repo" "$r"
    id=$(body "$r" | jq -r .id)
    for f in "${files[@]}"; do
        asset=$(basename "$f")
        ((${#files[@]} == 1)) && asset="${ASSET_NAME[$repo]:-$asset}"
        r=$(curl -s -w '\n%{http_code}' -X POST \
            "$UPLOADS/repos/$owner/$repo/releases/$id/assets?name=$(jq -rn --arg s "$asset" '$s|@uri')" \
            -H "Authorization: Bearer $TOKEN" \
            -H "Accept: application/vnd.github+json" \
            -H "X-GitHub-Api-Version: 2022-11-28" \
            -H "Content-Type: application/octet-stream" \
            --data-binary "@$f")
        [[ "$(code "$r")" == 201 ]] || die "failed to upload $asset to $tag" "$r"
    done
    echo "https://github.com/$owner/$repo/releases/tag/$tag"
}

# ---------------------------------------------------------------- phase 2: universal

# download upstream latest-release assets into $3; $2 = regex, or "auto" for the best linux x86_64 one
fetch_upstream() {
    local url="$1" sel="$2" out="$3" up r name dl n=0
    [[ "$url" == https://github.com/* ]] || return 1
    up=$(sed -E 's#^https://github\.com/##; s#\.git$##' <<< "$url")
    r=$(gh_api GET "/repos/$up/releases/latest")
    [[ "$(code "$r")" == 200 ]] || return 1
    while IFS=$'\t' read -r name dl; do
        [[ -n "$name" ]] || continue
        ts "[$(repo_of "$url")] downloading upstream asset $name"
        curl -fsSL -o "$out/$name" "$dl" || return 1
        ((n++)) || true
    done < <(body "$r" | jq -r --arg sel "$sel" '
        def score: (if test("musl"; "i") then 0 else 10 end)
                 + (if test("\\.(tar\\.[gx]z|txz|tgz)$") then 0 elif test("\\.zip$") then 1 else 2 end);
        [.assets[] | .name as $n
          | if $sel == "auto" then
                select($n | test("x86_64|amd64|x64"; "i"))
              | select($n | test("darwin|macos|apple|windows|win(32|64)|freebsd|netbsd|openbsd|android|\\.(exe|msi|dmg|deb|rpm|apk|sig|asc|pem|sbom|sha256|sha512|sha256sum)$"; "i") | not)
            else select($n | test($sel)) end]
        | if $sel == "auto" then sort_by(.name | score) | .[:1] else . end
        | .[] | "\(.name)\t\(.browser_download_url)"')
    ((n > 0))
}

build_universal() {
    local url="$1" owner="$2" stamp="$3" repo dir out spec u have
    repo=$(repo_of "$url"); dir="$CACHE_DIR/$repo"; out="$dir/out/universal"
    spec="${BUILD_RECIPE[$repo]-__auto__}"
    rm -rf "$out" "$dir/needs-build"; mkdir -p "$out"
    case "$spec" in
    none)       ;;
    upstream:*) fetch_upstream "$url" "${spec#upstream:}" "$out" || { echo "no upstream asset matches ${spec#upstream:}" >&2; exit 1; } ;;
    url:*)      for u in ${spec#url:}; do curl -fsSL -o "$out/$(basename "$u")" "$u"; done ;;
    :*)         git -C "$dir/mirror.git" show "HEAD:${spec#:}" > "$out/$(basename "${spec#:}")"
                chmod 755 "$out/$(basename "${spec#:}")" ;;
    __auto__)   fetch_upstream "$url" auto "$out" || rm -f "$out"/*
                have=$(find "$out" -maxdepth 1 -type f -print -quit)
                if [[ "$SOURCE_BUILD" == all || -z "$have" ]]; then touch "$dir/needs-build"; fi ;;
    *)          touch "$dir/needs-build" ;;      # "cmd:path" recipe
    esac
    have=$(find "$out" -maxdepth 1 -type f -print -quit)
    if [[ -n "$have" || ! -e "$dir/needs-build" ]]; then
        make_release "$owner" "$repo" "$stamp-universal" "$out"
    fi
    if [[ -e "$dir/needs-build" ]]; then ts "[$repo] needs per-target builds"; fi
}   


# ---------------------------------------------------------------- phase 3: per target

build_image() {
    ts "== image dotbins-build:$1"
    docker build -q -t "dotbins-build:$1" -f "$DOCKERFILE_DIR/$1.Dockerfile" "$DOCKERFILE_DIR" >/dev/null
}

# Run $3 (shell snippet, in the source root) inside target image $1 on a copy of source dir $2.
# Outputs ($4 = file, or dir whose new top-level executables are taken; empty = new ELF
# executables, preferring */bin/*) are copied to /out. The source is mounted read-only and only
# /out (world-writable) comes back, so any uid mapping (rootless podman included) works.
run_in_target() {
    local tgt="$1" src="$2" script="$3" rel="$4" out="$5"
    docker run --rm -e HOME=/tmp -e CARGO_HOME=/tmp/cargo -e REL="$rel" \
        -v "$src:/src:ro" -v "$out:/out" "dotbins-build:$tgt" bash -c '
            set -e
            cp -a /src /build && cd /build
            touch /tmp/stamp
            '"$script"'
            if [ -n "$REL" ] && [ -d "$REL" ]; then
                find "$REL" -maxdepth 1 -type f -executable -newer /tmp/stamp -exec cp {} /out/ \;
            elif [ -n "$REL" ]; then
                cp "$REL" /out/
            else
                find . -type f -executable -newer /tmp/stamp ! -name "*.so*" \
                    ! -path "*/obj/*" ! -path "*/.libs/*" ! -path "*/test*" ! -path "./.git/*" \
                    -exec sh -c "head -c4 \"\$1\" | grep -q ELF" _ {} \; -print > /tmp/list
                if grep -q "/bin/" /tmp/list; then grep "/bin/" /tmp/list > /tmp/l2; mv /tmp/l2 /tmp/list; fi
                xargs -r -a /tmp/list cp -t /out/
            fi
            chmod -R a+rwX /out'
}


# PKGBUILD repo on a non-Arch target: download its sources and run prepare/build/package by hand
pkgbuild_in_target() {
    local tgt="$1" src="$2" out="$3"
    docker run --rm -e HOME=/tmp -v "$src:/src:ro" -v "$out:/out" "dotbins-build:$tgt" bash -c '
        set -e
        cp -a /src /build && cd /build
        export CARCH=x86_64 CHOST=x86_64-pc-linux-gnu
        startdir=/build; srcdir=/build/srcdir; pkgdir=/build/pkgdir
        mkdir -p "$srcdir" "$pkgdir"
        source ./PKGBUILD
        declare -F package >/dev/null || { echo "PKGBUILD has no package()" >&2; exit 1; }
        for s in "${source[@]}"; do
            name="${s%%::*}"; url="$s"
            if [[ "$s" == *::* ]]; then url="${s#*::}"; else name=$(basename "${url%%#*}"); fi
            url="${url%%#*}"
            case "$url" in
                http://*|https://*|ftp://*) curl -fsSL -o "$srcdir/$name" "$url" ;;
                *://*) echo "unsupported source: $s" >&2; exit 1 ;;
                *)     cp "$name" "$srcdir/" ;;
            esac
            [[ " ${noextract[*]} " == *" $name "* ]] && continue
            case "$name" in
                *.tar.*|*.tgz|*.txz|*.tbz2) tar -C "$srcdir" -xf "$srcdir/$name" ;;
                *.zip) unzip -q -o -d "$srcdir" "$srcdir/$name" ;;
            esac
        done
        cd "$srcdir"
        if declare -F prepare >/dev/null; then (cd "$srcdir" && prepare); fi
        if declare -F build   >/dev/null; then (cd "$srcdir" && build);   fi
        (cd "$srcdir" && package)
        find "$pkgdir" -type f -executable \( -path "*/bin/*" -o -path "*/sbin/*" \) -exec cp -t /out/ {} +
        chmod -R a+rwX /out'
} 

# Arch packaging repo: deps as root, makepkg as an in-container user (it refuses root)
makepkg_in_target() {
    local tgt="$1" src="$2" out="$3"
    docker run --rm -v "$src:/src:ro" -v "$out:/out" "dotbins-build:$tgt" bash -c '
        set -e
        id builder >/dev/null 2>&1 || useradd -m builder
        cp -a /src /build && chown -R builder /build && cd /build
        source ./PKGBUILD
        pacman -Syu --noconfirm --needed base-devel "${depends[@]}" "${makedepends[@]}"
        su builder -c "makepkg --noconfirm --nocheck --skippgpcheck"
        for p in *.pkg.tar.*; do
            case "$p" in *-debug-*|*.sig) ;; *) cp "$p" /out/ ;; esac
        done
        chmod -R a+rwX /out'
}

# build repo for one target → release "v<ts>-<target>"
build_target() {
    local url="$1" owner="$2" stamp="$3" tgt="$4" repo dir src out spec
    repo=$(repo_of "$url"); dir="$CACHE_DIR/$repo"
    [[ -e "$dir/needs-build" ]] || return 0
    src="$dir/src"; out="$dir/out/$tgt"
    rm -rf "$src" "$out"; mkdir -p "$out"
    git clone --quiet "$dir/mirror.git" "$src"
    spec="${BUILD_RECIPE[$repo]-__auto__}"

    if [[ "$spec" != __auto__ ]]; then
        ts "[$repo] building for $tgt (recipe)"
        run_in_target "$tgt" "$src" "${spec%%:*}" "${spec#*:}" "$out"
    elif [[ -f "$src/PKGBUILD" ]]; then
        if [[ "$tgt" == arch* ]]; then
            ts "[$repo] makepkg for $tgt"
            makepkg_in_target "$tgt" "$src" "$out"
        else
            ts "[$repo] PKGBUILD (manual) for $tgt"
            pkgbuild_in_target "$tgt" "$src" "$out"
        fi
    elif [[ -f "$src/go.mod" ]]; then
        ts "[$repo] go build for $tgt"
        run_in_target "$tgt" "$src" "go build -trimpath -ldflags='-s -w' -o '$repo' ." "$repo" "$out"
    elif [[ -f "$src/Cargo.toml" ]]; then
        ts "[$repo] cargo build for $tgt"
        run_in_target "$tgt" "$src" 'cargo build --release' target/release "$out"
    elif [[ -e "$src/configure" || -e "$src/autogen.sh" || -f "$src/Makefile" ]]; then
        ts "[$repo] configure/make for $tgt"
        run_in_target "$tgt" "$src" '
            [[ -e configure || ! -e autogen.sh ]] || sh ./autogen.sh   # ghostpdl: also runs configure
            [[ -f Makefile || ! -e configure ]] || sh ./configure
            make -j"$(nproc)"' "" "$out"
    else
        ts "[$repo] don't know how to build; skipping"
        return 0
    fi
    [[ -n "$(find "$out" -maxdepth 1 -type f)" ]] || { echo "[$repo] $tgt produced nothing" >&2; exit 1; }
    make_release "$owner" "$repo" "$stamp-$tgt" "$out"
    rm -rf "$src"
}

# ---------------------------------------------------------------- phase 4: prune

# keep the newest $KEEP_RELEASES releases per target (old plain v<ts> counts as universal), delete the rest + tags
prune_releases() {
    local owner="$1" repo="$2" page=1 all="" r rid rtag
    while :; do
        r=$(gh_api GET "/repos/$owner/$repo/releases?per_page=100&page=$page")
        [[ "$(code "$r")" == 200 ]] || die "failed to list releases of $owner/$repo" "$r"
        [[ "$(body "$r" | jq length)" -gt 0 ]] || break
        all+="$(body "$r")"$'\n'
        ((page++))
    done
    while IFS=$'\t' read -r rid rtag; do
        [[ -n "$rid" ]] || continue
        ts "[$repo] deleting old release $rtag"
        r=$(gh_api DELETE "/repos/$owner/$repo/releases/$rid")
        [[ "$(code "$r")" == 204 ]] || die "failed to delete release $rtag" "$r"
        r=$(gh_api DELETE "/repos/$owner/$repo/git/refs/tags/$rtag")
        [[ "$(code "$r")" =~ ^(204|404|422)$ ]] || die "failed to delete tag $rtag" "$r"
    done < <(jq -rs --argjson keep "$KEEP_RELEASES" '
        add // []
        | map(select(.tag_name | test("^v[0-9]{14}(-.+)?$")))         # only our own release tags
        | group_by(.tag_name | capture("^v[0-9]{14}(-(?<t>.+))?$").t // "universal")
        | .[] | sort_by(.tag_name) | reverse | .[$keep:] | .[]
        | "\(.id)\t\(.tag_name)"' <<< "$all")
}

# ---------------------------------------------------------------- driver

run_phases() {
    local owner="$1"; shift
    local -a urls=("$@") ok=() targets=() failed=()
    local url tgt stamp rc TOKEN
    SECONDS=0
    TOKEN=$(pass business/social_networks/github_dotbins_term_token) || { echo "couldn't read token from pass" >&2; return 1; }
    stamp="v$(date +%Y%m%d%H%M%S)"
    mapfile -t targets < <(list_targets)
    ((${#targets[@]})) || ts "WARNING: no targets (no *.Dockerfile in $DOCKERFILE_DIR); only universal releases will be made"
    mkdir -p "$CACHE_DIR"

    # outer loop = releases (universal, then each target), inner loop = repos.
    # A repo is mirrored the first time it is touched, i.e. in the universal pass.
    ts "== release: universal (mirror + upstream/script assets)"
    for url in "${urls[@]}"; do
        step mirror_repo "$url" "$owner"; rc=$?
        ((rc == 0)) || { failed+=("mirror $(repo_of "$url")"); continue; }
        ok+=("$url")
        step build_universal "$url" "$owner" "$stamp"; rc=$?
        ((rc == 0)) || failed+=("universal $(repo_of "$url")")
    done

    for tgt in "${targets[@]}"; do
        ts "== release: $tgt"
        step build_image "$tgt"; rc=$?
        ((rc == 0)) || { failed+=("image $tgt"); continue; }
        for url in "${ok[@]}"; do
            step build_target "$url" "$owner" "$stamp" "$tgt"; rc=$?
            ((rc == 0)) || failed+=("$tgt $(repo_of "$url")")
        done
    done

    ts "== prune (keep $KEEP_RELEASES per target)"
    for url in "${ok[@]}"; do
        step prune_releases "$owner" "$(repo_of "$url")"; rc=$?
        ((rc == 0)) || failed+=("prune $(repo_of "$url")")
    done

    if ((${#failed[@]})); then
        ts "done with ${#failed[@]} failures:"; printf '  FAILED: %s\n' "${failed[@]}" >&2
        return 1
    fi
    ts "done"
}

github_build_all() {
    local -a urls=()
    mapfile -t urls < <(load_urls)
    ((${#urls[@]})) || { echo "no URLs found in $URLS_FILE" >&2; return 1; }
    run_phases "${1:-dotbins-term}" "${urls[@]}"
}


github_build()     { run_phases "${2:-dotbins-term}" "$1"; }

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    github_build_all "$@"
fi


