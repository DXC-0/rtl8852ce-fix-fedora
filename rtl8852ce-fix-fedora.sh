#!/usr/bin/env bash
set -Eeuo pipefail
umask 077
export LC_ALL=C PATH=/usr/sbin:/usr/bin:/sbin:/bin
shopt -s nullglob dotglob

readonly NAME=rtl8852ce-fix-fedora
readonly STATE=/etc/$NAME
readonly UNITDIR=/etc/systemd/system
readonly LOCK=/run/lock/$NAME.lock
readonly -a PAYLOAD=(apply "$NAME-early.service" "$NAME-apply.service" "$NAME-sleep.service" "$NAME-refresh.timer")
readonly -a UNITS=(early.service apply.service sleep.service refresh.timer)
readonly -a TARGETS=(sysinit.target multi-user.target sleep.target timers.target)
readonly -a ENABLED=(early.service apply.service sleep.service refresh.timer)

log() { printf '[%s] %s\n' "$NAME" "$*" >&2; }
die() { log "$*"; exit 1; }
exists() { [[ -e $1 || -L $1 ]]; }

[[ $# == 1 && ( $1 == --install || $1 == --uninstall ) ]] || {
    printf 'Usage: sudo bash %s --install|--uninstall\n' "$0" >&2
    exit 2
}
readonly ACTION=$1
[[ $EUID == 0 ]] || die 'Run with sudo.'
[[ -r /etc/os-release ]] || die 'Unknown operating system.'
grep -Eq "^ID=(fedora|\"fedora\"|'fedora')$" /etc/os-release && [[ ! -e /run/ostree-booted ]] || die 'Conventional Fedora only.'
for cmd in flock cmp mktemp ln readlink stat sync; do
    command -v "$cmd" >/dev/null || die "Missing command: $cmd"
done
if [[ $ACTION == --install ]]; then
    for cmd in restorecon modinfo modprobe iw; do
        command -v "$cmd" >/dev/null || die "Missing command: $cmd"
    done
fi
exec 9>"$LOCK"
flock -w 15 9 || die 'Another operation is in progress.'

stage=$(mktemp -d /etc/.rtl8852ce-fix-fedora.XXXXXXXX)
cleanup() { local f; for f in "${PAYLOAD[@]}" active; do rm -f -- "$stage/$f"; done; rmdir -- "$stage"; }
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

cat > "$stage/apply" <<'EOF'
#!/usr/bin/env bash
set -uo pipefail
export LC_ALL=C PATH=/usr/sbin:/usr/bin:/sbin:/bin
shopt -s nullglob
readonly ROOT=/etc/rtl8852ce-fix-fedora
say() { printf 'RTL8852CE: %s\n' "$*" >&2; }
exec 9>/run/lock/rtl8852ce-fix-fedora.lock
flock -w 3 9 || exit 0
[[ -f $ROOT/active ]] || exit 0
rc=0
cards=()
for p in /sys/bus/pci/devices/*; do
    [[ -r $p/vendor && -r $p/device ]] || continue
    if [[ $(<"$p/vendor") == 0x10ec && $(<"$p/device") == 0xc852 ]]; then
        cards+=("$p")
    fi
done
if (( ${#cards[@]} == 0 )); then
    say 'Card not detected; a full AC power cycle may be necessary.'
    exit 1
fi
set_attr() {
    local file=$1 want=$2 have
    if ! have=$(cat -- "$file") || [[ ! -w $file ]]; then
        say "Unavailable: $file"; rc=1; return
    fi
    [[ $have != "$want" ]] || return 0
    if printf '%s\n' "$want" > "$file" && have=$(cat -- "$file") && [[ $have == "$want" ]]; then
        say "$file=$want"
    else
        say "Could not set $file=$want"; rc=1
    fi
}
optional_attr() { [[ ! -e $1 ]] || set_attr "$1" "$2"; }
check_flags() {
    local p
    for p in rtw89_core/parameters/disable_ps_mode rtw89_pci/parameters/disable_clkreq rtw89_pci/parameters/disable_aspm_l1 rtw89_pci/parameters/disable_aspm_l1ss; do
        if [[ ! -r /sys/module/$p ]]; then
            say "Module parameter unavailable: $p"; rc=1
        elif [[ $(<"/sys/module/$p") != Y ]]; then
            say "Not enabled: $p (module may have loaded before this service)"; rc=1
        fi
    done
}
if [[ ${1:-} == early ]]; then
    for p in /sys/bus/pci/devices/*; do
        [[ -r $p/vendor && -r $p/device && -r $p/class ]] || continue
        if [[ $(<"$p/vendor") == 0x10ec && $(<"$p/class") == 0x0280* && $(<"$p/device") != 0xc852 ]]; then
            say 'Another Realtek PCI wireless adapter exists; shared module options left untouched.'
            exit 0
        fi
    done
    for p in /sys/bus/usb/devices/*/modalias; do
        [[ -r $p ]] || continue
        aliases=$(modprobe -R "$(<"$p")" 2>/dev/null) || continue
        if grep -Eq '^rtw89[_-]' <<< "$aliases"; then
            say 'Another rtw89 USB adapter exists; shared module options left untouched.'
            exit 0
        fi
    done
    if [[ ! -d /sys/module/rtw89_core ]]; then
        modprobe --use-blacklist rtw89_core disable_ps_mode=Y || rc=1
    fi
    if [[ -d /sys/module/rtw89_core && ! -d /sys/module/rtw89_pci ]]; then
        modprobe --use-blacklist rtw89_pci disable_clkreq=Y disable_aspm_l1=Y disable_aspm_l1ss=Y || rc=1
    fi
    check_flags
    exit "$rc"
fi
for p in "${cards[@]}"; do
    d=$(readlink -f -- "$p") || { rc=1; continue; }
    parent=${d%/*}
    children=("$parent"/????:??:??.?)
    dedicated=0
    if [[ -r $parent/class && $(<"$parent/class") == 0x060400 && ${#children[@]} == 1 && ${children[0]} == "$d" ]]; then
        dedicated=1
        set_attr "$parent/power/control" on
        optional_attr "$parent/d3cold_allowed" 0
    fi
    set_attr "$d/power/control" on
    set_attr "$d/d3cold_allowed" 0
    if (( dedicated )); then
        for attr in l0s_aspm l1_2_aspm l1_1_aspm l1_aspm l1_2_pcipm l1_1_pcipm clkpm; do
            optional_attr "$d/link/$attr" 0
        done
    fi
    for net in "$d"/net/*; do
        iface=${net##*/}
        if [[ -d $net/wireless || -e $net/phy80211 ]]; then
            if output=$(iw dev "$iface" get power_save 2>/dev/null); then
                if [[ $output != *'Power save: off'* ]]; then
                    iw dev "$iface" set power_save off || { say "Could not disable power saving on $iface"; rc=1; }
                fi
            else
                say "Could not read power saving on $iface"; rc=1
            fi
        fi
    done
done
if [[ ${1:-} != refresh ]]; then check_flags; fi
exit "$rc"
EOF
cat > "$stage/$NAME-early.service" <<'EOF'
[Unit]
Description=RTL8852CE early driver options
DefaultDependencies=no
ConditionPathExists=/etc/rtl8852ce-fix-fedora/active
Before=systemd-udev-trigger.service systemd-modules-load.service sysinit.target shutdown.target
Conflicts=shutdown.target

[Service]
Type=oneshot
ExecStart=/usr/bin/bash /etc/rtl8852ce-fix-fedora/apply early
TimeoutStartSec=12s
EOF
cat > "$stage/$NAME-apply.service" <<'EOF'
[Unit]
Description=RTL8852CE targeted power management
ConditionPathExists=/etc/rtl8852ce-fix-fedora/active
After=systemd-udev-trigger.service NetworkManager.service

[Service]
Type=oneshot
ExecStart=/usr/bin/bash /etc/rtl8852ce-fix-fedora/apply refresh
TimeoutStartSec=12s
EOF
cat > "$stage/$NAME-sleep.service" <<'EOF'
[Unit]
Description=RTL8852CE power management around sleep
ConditionPathExists=/etc/rtl8852ce-fix-fedora/active
Before=sleep.target
StopWhenUnneeded=yes

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=-/usr/bin/bash /etc/rtl8852ce-fix-fedora/apply pre
ExecStop=-/usr/bin/bash /etc/rtl8852ce-fix-fedora/apply post
TimeoutStartSec=12s
TimeoutStopSec=12s
EOF
cat > "$stage/$NAME-refresh.timer" <<'EOF'
[Unit]
Description=Recheck RTL8852CE power settings
ConditionPathExists=/etc/rtl8852ce-fix-fedora/active

[Timer]
OnBootSec=30s
OnUnitInactiveSec=60s
AccuracySec=10s
Unit=rtl8852ce-fix-fedora-apply.service
EOF
: > "$stage/active"
bash -n "$stage/apply"
chmod 0755 "$stage/apply"
for f in "${PAYLOAD[@]:1}" active; do chmod 0644 "$stage/$f"; done

links=() destinations=()
for unit in "${UNITS[@]}"; do
    links+=("$UNITDIR/$NAME-$unit")
    destinations+=("$STATE/$NAME-$unit")
done
for i in "${!TARGETS[@]}"; do
    links+=("$UNITDIR/${TARGETS[i]}.wants/$NAME-${ENABLED[i]}")
    destinations+=("$UNITDIR/$NAME-${ENABLED[i]}")
done

if exists "$STATE"; then
    [[ -d $STATE && ! -L $STATE && $(stat -c '%u:%a' "$STATE") == 0:755 ]] || die "Unexpected state directory: $STATE"
    for entry in "$STATE"/*; do
        name=${entry##*/}
        [[ -f $stage/$name && -f $entry && ! -L $entry ]] || die "Unrecognized state file: $entry"
        cmp -s -- "$stage/$name" "$entry" || die "Modified file: $entry. No changes made."
        [[ $(stat -c '%u:%a' "$entry") == "$(stat -c '%u:%a' "$stage/$name")" ]] || die "Unexpected ownership or permissions: $entry"
    done
fi
for i in "${!links[@]}"; do
    f=${links[i]}
    if exists "$f"; then
        [[ -L $f && $(readlink -- "$f") == "${destinations[i]}" ]] || die "Conflicting file: $f. No changes made."
    fi
done

if [[ $ACTION == --install ]]; then
    for old in /etc/rtl8852ce-fix-* /var/lib/rtl8852ce-fix* /var/lib/realtek-wifi-fix/installed /etc/modprobe.d/99-{realtek-wifi-fix,rtl8852ce-fix}.conf /etc/modprobe.d/99-rtl8852ce-*.conf /etc/modprobe.d/rtw89-test.conf; do
        [[ $old != "$STATE" ]] || continue
        if exists "$old"; then die "Previous fix detected: $old. Uninstall it and reboot first."; fi
    done
    found=0
    for p in /sys/bus/pci/devices/*; do
        [[ -r $p/vendor && -r $p/device ]] || continue
        if [[ $(<"$p/vendor") == 0x10ec && $(<"$p/device") == 0xc852 ]]; then
            found=1
            [[ -w $p/power/control && -w $p/d3cold_allowed ]] || die 'Required PCI power attributes are unavailable.'
        fi
    done
    (( found )) || die 'RTL8852CE not detected. Perform a cold boot first.'
    for module in rtw89_core rtw89_pci; do
        params=$(modinfo -p "$module") || die "Module not found: $module"
        if [[ $module == rtw89_core ]]; then required=(disable_ps_mode); else required=(disable_clkreq disable_aspm_l1 disable_aspm_l1ss); fi
        for p in "${required[@]}"; do grep -q "^$p:" <<< "$params" || die "Unsupported module parameter: $module.$p"; done
    done
    if ! exists "$STATE"; then mkdir -m 0755 -- "$STATE"; fi
    restorecon "$STATE"
    if exists "$STATE/active"; then
        for f in "${PAYLOAD[@]}"; do [[ -f $STATE/$f ]] || die 'Active installation is incomplete; uninstall before reinstalling.'; done
        for f in "${links[@]}"; do [[ -L $f ]] || die 'Active installation is incomplete; uninstall before reinstalling.'; done
        log 'Already installed. No changes made.'
        exit 0
    fi
    for f in "${PAYLOAD[@]}"; do
        if ! exists "$STATE/$f"; then ln -- "$stage/$f" "$STATE/$f"; fi
        restorecon "$STATE/$f"
    done
    for i in "${!links[@]}"; do
        f=${links[i]}
        if ! exists "$f"; then
            (umask 022; mkdir -p -- "${f%/*}")
            ln -sT -- "${destinations[i]}" "$f"
        fi
        restorecon "$f"
    done
    sync
    ln -- "$stage/active" "$STATE/active"
    restorecon "$STATE/active" || { rm -f -- "$STATE/active"; die 'Could not label activation marker.'; }
    sync
    log 'Installed. Shut down, disconnect AC power, then restart.'
    log 'Configured persistent Wi-Fi power management workarounds for the RTL8852CE.'
else
    if ! exists "$STATE"; then
        for f in "${links[@]}"; do
            if exists "$f"; then rm -- "$f"; fi
        done
        log 'Not installed. Any matching inactive links have been removed.'
        exit 0
    fi
    rm -f -- "$STATE/active"
    sync
    for f in "${links[@]}"; do
        if exists "$f"; then rm -- "$f"; fi
    done
    for f in "${PAYLOAD[@]}"; do rm -f -- "$STATE/$f"; done
    rmdir -- "$STATE"
    sync
    log 'Uninstalled. Reboot to reset runtime power settings and module options.'
fi
