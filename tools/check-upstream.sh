#!/usr/bin/env bash
#
# check-upstream.sh — which of the packages WE have to update are out of date?
#
# Most of a Maze system is updated by Arch. The packages below are not: they are
# other people's software that reaches users only when we build and publish it.
# Nobody else will notice when one falls behind, so build.sh runs this first and
# every release asks once. It also runs by itself, as a normal user:
#   ./tools/check-upstream.sh
#
# It only reads: nothing is installed, changed or published.
#
# Versions are compared with what is PUBLISHED in [mazelinux] (that is what the
# users have), with ./localrepo for what only the ISO carries, and with ./aur
# for the pins of what the installer builds on the target.
#
# A new outside package? Add a line at the bottom; until then it is listed as
# having no check, so that it cannot be forgotten.
#
# Exit status: 0 all current, 10 something is out of date, 2 nothing is known to
# be out of date but at least one check could not be made.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="$(dirname "${HERE}")"
KOJI="https://kojipkgs.fedoraproject.org/packages/shim"
old=0 unsure=0

declare -A seen=()
row()    { [[ -z "$1" ]] || seen["$1"]=1; printf '   %-16s %-22s %s\n' "$1" "$2" "$3"; }
ok()     { row "$1" "$2" "OK${3:+ ($3)}"; }
behind() { old=$((old + 1)); row "$1" "$2" ">> NEW: $3"; [[ -z "${4:-}" ]] || row "" "" "   $4"; }
unsure() { unsure=$((unsure + 1)); row "$1" "${2:-?}" "NOT CHECKED (${3:-no answer from upstream})"; }
get()    { curl -fsSL --proto '=https' --max-time 25 "$@" 2>/dev/null; }
is_ver() { [[ "$1" =~ ^[0-9][0-9A-Za-z.+_~-]*$ ]]; }

# compare NAME OURS UPSTREAM [HINT]
compare() {
    if ! is_ver "${2}"; then unsure "$1" "" "our own version is unknown"
    elif ! is_ver "${3}"; then unsure "$1" "$2"
    elif (( $(vercmp "$3" "$2") > 0 )); then behind "$1" "$2" "$3" "${4:-}"
    else ok "$1" "$2"; fi
}

# ── what we have ──────────────────────────────────────────────────────────────
declare -A pub=() outside=()
while read -r n v u; do
    pub["$n"]="$v"
    # Not ours if its homepage is somebody else's.
    [[ -z "$u" || "$u" =~ mazelinux|berk-?kucuk ]] || outside["$n"]=1
done < <(
    get "https://repo.mazelinux.com.tr/packages/mazelinux.db" | bsdtar -xOf - '*/desc' 2>/dev/null \
        | awk '/^%NAME%$/{getline n; u=""} /^%VERSION%$/{getline v} /^%URL%$/{getline u}
               /^%ARCH%$/{print n, v, u}')
published() { local v="${pub[$1]:-}"; echo "${v%-*}"; }              # without pkgrel
in_localrepo() {
    local f; f="$(printf '%s\n' "${HERE}"/localrepo/"$1"-[0-9]*.pkg.tar.zst | sort -V | tail -1)"
    bsdtar -xOf "$f" .PKGINFO 2>/dev/null | sed -n 's/^pkgver = \(.*\)-[^-]*$/\1/p'
}

# ── what is out there ─────────────────────────────────────────────────────────
github()   { get "https://api.github.com/repos/$1/releases/latest" | jq -r '.tag_name // empty' | sed 's/^v//'; }
codeberg() { get "https://codeberg.org/api/v1/repos/$1/releases/latest" | jq -r '.tag_name // empty' | sed 's/^v//'; }
aur()      { get "https://aur.archlinux.org/rpc/v5/info?arg[]=$1" | jq -r '.results[0].Version // empty' | sed 's/-[^-]*$//'; }

# Packages the installer builds from the AUR on the user's machine, at the commit
# our clone in ./aur stands on: an old clone means an old version is installed.
# pin NAME spare: only a fallback, so an old pin is shown but is no reason to ask.
pin() {
    local dir="${HERE}/aur/$1" have there ver
    have="$(git -C "${dir}" rev-parse HEAD 2>/dev/null)" || { unsure "$1" "" "no clone in ./aur"; return; }
    ver="$(sed -n 's/^pkgver=\([^ #]*\).*/\1/p' "${dir}/PKGBUILD" | tr -d "\"'")"
    there="$(timeout 25 git ls-remote "https://aur.archlinux.org/$1.git" HEAD 2>/dev/null | awk '{print $1; exit}')"
    if [[ -z "${there}" ]]; then unsure "$1" "${ver}"
    elif [[ "${there}" == "${have}" ]]; then ok "$1" "${ver}" "AUR pin"
    elif [[ "${2:-}" == "spare" ]]; then ok "$1" "${ver}" "only a fallback for paru; $(aur "$1") is out"
    else behind "$1" "${ver}" "$(aur "$1") in the AUR, our pin is older" "./tools/build-aur.sh moves the pin"; fi
}

# Fedora often rebuilds shim without changing the binary, so a higher release
# number alone means nothing: the new shimx64.efi is compared with ours.
listing() { get "$1/" | grep -oE 'href="[0-9][0-9a-zA-Z._~^]*/"' | sed 's/^href="//; s,/"$,,' | sort -V; }
shim() {
    local have ours ver rel new a b
    have="$(published shim-signed)"
    is_ver "${have}" || { unsure shim-signed "" "our own version is unknown"; return; }
    ours="$(printf '%s\n' "${HERE}/pkgbuilds/shim-signed/shim-signed-${have}"-*.pkg.tar.zst | sort -V | tail -1)"
    have="${have/+fedora+/-}"
    ver="$(listing "${KOJI}" | tail -1)"
    [[ -n "${ver}" ]] && rel="$(listing "${KOJI}/${ver}" | tail -1)"
    [[ -n "${rel:-}" ]] || { unsure shim-signed "${have}"; return; }
    new="${ver}-${rel}"
    (( $(vercmp "${new}" "${have}") > 0 )) || { ok shim-signed "${have}"; return; }
    a="$(bsdtar -xOf "${ours}" usr/share/shim-signed/shimx64.efi 2>/dev/null | sha256sum)" \
        || { unsure shim-signed "${have}" "${new} is out; our own package is not in pkgbuilds/ to compare"; return; }
    b="$(get "${KOJI}/${ver}/${rel}/x86_64/shim-x64-${new}.x86_64.rpm" \
            | bsdtar -xOf - '*/EFI/fedora/shimx64.efi' 2>/dev/null | sha256sum)" \
        || { unsure shim-signed "${have}" "${new} is out but could not be read"; return; }
    if [[ "${a}" == "${b}" ]]; then ok shim-signed "${have}" "${new} carries the same shimx64.efi"
    else behind shim-signed "${have}" "${new}, a different shimx64.efi" \
        "steps: pkgbuilds/shim-signed/PKGBUILD; test with Secure Boot on"; fi
}

# maze-python is built for one Python version. The day the next one reaches core,
# `pacman -Syu` stops on every Maze machine until a rebuilt maze-python is out.
python_bump() {
    local limit next
    limit="$(sed -n "s/.*'python<\([0-9.]*\)'.*/\1/p" "${SRC}/maze-python/PKGBUILD" 2>/dev/null | head -1)"
    # core-testing has no python entry most of the time; then core's is the newest.
    next="$({ for r in core core-testing; do
                get "https://geo.mirror.pkgbuild.com/${r}/os/x86_64/${r}.db" | bsdtar -tf - 2>/dev/null
              done; } | sed -n 's,^python-\([0-9][0-9.]*\)-[0-9.]*/$,\1,p' | sort -V | tail -1)"
    if [[ -z "${limit}" || -z "${next}" ]]; then unsure maze-python "python<${limit:-?}"
    elif (( $(vercmp "${next}" "${limit}") >= 0 )); then
        behind maze-python "python<${limit}" "Python ${next} is in Arch (core or core-testing)" \
            "rebuild maze-python before it reaches core, or every -Syu stops"
    else ok maze-python "python<${limit}" "Arch: ${next}"; fi
}

for t in curl jq git bsdtar vercmp; do
    command -v "$t" >/dev/null || { echo "   Outside packages: NOT CHECKED ('$t' is missing)"; exit 2; }
done

echo ">> Packages that only we update:"
# on the ISO
shim
compare calamares       "$(in_localrepo calamares)"  "$(codeberg Calamares/calamares)" "update aur/calamares, then ./tools/build-aur.sh"
compare obfs4proxy      "$(in_localrepo obfs4proxy)" "$(aur obfs4proxy)"               "./tools/build-aur.sh"
compare paru            "$(published paru)"          "$(github Morganamilo/paru)"      "repo-packages/update.sh paru"
pin     onlyoffice-bin
pin     yay spare
# only in the repo
compare mullvad-browser "$(published mullvad-browser)" "$(github mullvad/mullvad-browser)" "mullvad-browser/mullvad-browser/PKGBUILD"
compare ledger-udev     "$(published ledger-udev)" \
    "$(get 'https://api.github.com/repos/LedgerHQ/udev-rules/commits?path=20-hw1.rules&per_page=1' \
        | jq -r '.[0].commit.committer.date // empty' | cut -c1-10 | tr -d -)" "ledger-udev/PKGBUILD"
python_bump

# Outside packages nobody wrote a check for: published ones, ISO-only ones, pins.
RETIRED=" ledger-live "      # leaving the repo (2026-12), not updated any more
for f in "${HERE}"/localrepo/*.pkg.tar.zst; do
    n="$(basename "$f" | sed 's/-[^-]*-[^-]*-[^-]*$//')"
    # Leftovers that no package list names do not ship.
    [[ -n "${pub[$n]:-}" ]] || ! grep -qxF "$n" "${HERE}/packages.x86_64" || outside["$n"]=1
done
for f in "${HERE}"/aur/*/; do outside["$(basename "$f")"]=1; done
for n in "${!outside[@]}"; do
    [[ -n "${seen[$n]:-}" || "${RETIRED}" == *" $n "* || "$n" == *-debug ]] && continue
    unsure "$n" "${pub[$n]:-}" "no check for it in tools/check-upstream.sh"
done

(( old == 0 )) || { echo "   ${old} package(s) out of date."; exit 10; }
(( unsure == 0 )) || exit 2
