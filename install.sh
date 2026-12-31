#!/usr/bin/env bash
# Review this file and independently verify the repository fingerprint before installing.
set -euo pipefail
export LC_ALL=C
base=https://raw.githubusercontent.com/kunaui/kunaui/pacman
config=/etc/pacman.conf

fail() { echo "Kunaui: $*" >&2; exit 1; }
fetch() {
    curl -q --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
        --connect-timeout 15 --max-time 90 --retry 2 "$base/$1"
}

case ${1:-} in
    --fingerprint|--remove|'') (( $# <= 1 )) || fail 'Expected at most one argument.' ;;
    *) fail 'Usage: sudo bash install.sh [--remove | --fingerprint]' ;;
esac
if [[ ${1:-} != --fingerprint ]]; then
    (( EUID == 0 )) || fail 'Review the script and run it with sudo bash.'
    [[ -f $config && ! -L $config ]] || fail 'Expected a regular /etc/pacman.conf.'
    exec 9>/run/lock/kunaui-repo.lock
    flock -n 9 || fail 'Another installer is running.'
fi

fingerprint=$(sed -n 's/^# BEGIN Kunaui //p' "$config")
existing=false
if [[ -n $fingerprint ]]; then
    existing=true
elif [[ ${1:-} == --remove ]]; then
    echo 'No managed Kunaui repository to remove.'
    exit 0
else
    fingerprint=$(fetch fingerprint) || fail 'No published Kunaui repository fingerprint available.'
fi
[[ $fingerprint =~ ^[0-9A-F]{40}$ ]] || fail 'Invalid or ambiguous signing fingerprint.'
if [[ ${1:-} == --fingerprint ]]; then
    echo "$fingerprint"
    exit 0
fi

block="# BEGIN Kunaui $fingerprint
[kunaui]
SigLevel = Required TrustedOnly
Server = $base/\$arch
# END Kunaui"
if $existing; then
    current=$(sed -n '/^# BEGIN Kunaui /,/^# END Kunaui$/p' "$config")
    [[ $current == "$block" ]] || fail 'The managed entry was edited. Review pacman.conf manually.'
else
    repos=$(pacman-conf --config "$config" --repo-list)
    if grep -Fxq kunaui <<< "$repos"; then fail 'A different [kunaui] repository already exists.'; fi
fi

work=$(mktemp -d)
next=''
cleanup() {
    if [[ -n $next ]]; then rm -f -- "$next"; fi
    rm -rf -- "$work"
}
trap cleanup EXIT
update_config() {
    next=$(mktemp "$config.XXXXXX")
    cp --preserve=mode,ownership "$config" "$next"
    if [[ $1 == add ]]; then
        if [[ -s $config && -n $(tail -c 1 "$config") ]]; then printf '\n' >> "$next"; fi
        printf '%s\n' "$block" >> "$next"
    else
        sed '/^# BEGIN Kunaui /,/^# END Kunaui$/d' "$config" > "$next"
    fi
    pacman-conf --config "$next" --repo-list >/dev/null
    mv -fT "$next" "$config"
    next=''
}

if [[ ${1:-} == --remove ]]; then
    update_config remove
    pacman-key --delete "$fingerprint"
    echo 'Removed the repository and its dedicated signing key. Installed packages were kept.'
    exit 0
fi

arch=$(uname -m)
case $arch in aarch64|x86_64) ;; *) fail "Unsupported architecture: $arch" ;; esac
fetch kunaui.asc > "$work/kunaui.asc"
fetch "$arch/kunaui.db" > "$work/kunaui.db" || fail "No reachable repository for $arch."
fetch "$arch/kunaui.db.sig" > "$work/kunaui.db.sig"
# Verify with only the expected public key before changing system trust.
gpg --no-options --batch --homedir "$work" --dearmor -o "$work/keyring.gpg" "$work/kunaui.asc"
actual=$(gpg --no-options --batch --homedir "$work" --with-colons --show-keys "$work/keyring.gpg" |
    awk -F: '$1=="pub" {primary=1} $1=="fpr" && primary {print $10; primary=0}')
[[ $actual == "$fingerprint" ]] || fail 'Unexpected signing key. No changes made.'
gpgv --homedir "$work" --keyring "$work/keyring.gpg" "$work/kunaui.db.sig" "$work/kunaui.db"

printf 'Repository: %s/%s\nDedicated pacman signing key: %s\n' "$base" "$arch" "$fingerprint"
if ! $existing; then
    echo 'Check this fingerprint independently before trusting it system-wide. A full pacman upgrade will run.'
    read -r -p 'Trust the verified fingerprint and continue? [y/N] ' answer
    [[ $answer == y || $answer == Y ]] || exit 1
    pacman-key --add "$work/kunaui.asc"
    pacman-key --lsign-key "$fingerprint"
    update_config add
fi
if ! pacman -Syu --needed kunaui/kunaui; then
    fail 'Installation incomplete. Re-run to retry or use --remove to unregister the repository.'
fi
