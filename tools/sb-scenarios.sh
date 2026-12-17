#!/usr/bin/env bash
#
# sb-scenarios.sh — run the Secure Boot update scenarios against an installed
# Maze VM, headless, with Secure Boot ENFORCED, and report pass/fail for each.
#
# Why: the boot chain (maze-sb-sign, the shim trial, the recovery entry, kernel
# re-signing) used to be proven only by hand on one laptop. Every change to it
# now runs here first: each scenario boots a throw-away copy of the installed
# VM, does what a real update does, REBOOTS, and checks from inside that the
# machine came back the way it should.
#
# Needs, once:
#   sudo pacman -S swtpm virt-firmware
#   tools/vm-install-test.sh install       (Calamares install: LUKS + btrfs)
#   tools/vm-install-test.sh boot          (first boot: enroll the key in
#                                           MokManager, log in once, power off)
# The installed disk, its NVRAM (with the enrolled key) and its TPM state are
# never changed: each scenario runs on a qcow2 overlay and copies of the rest.
#
# Usage:
#   MAZE_VM_LUKS='passphrase' tools/sb-scenarios.sh [SCENARIO...]
#   tools/sb-scenarios.sh --list
#   tools/sb-scenarios.sh --keep shim-trial-fail    (leave the overlay for a look)
#
# MAZE_VM_LUKS: the disk passphrase, typed at the unlock prompt of each boot
# (QMP send-key). Leave it unset when the VM unlocks by TPM.
# MAZE_VM_PKGS: folder with the packages under test (default ../../repo-tools/work).
#   The menu-* scenarios first upgrade the installed VM to the newest
#   maze-secureboot / maze-tools / maze-snapshots found there — the path every
#   existing install takes — and check the move to the boot menu on the way.
# Exit: 0 every scenario passed, 1 something failed, 2 cannot run.

set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VMDIR="${MAZE_VM_DIR:-/var/tmp/maze-vm}"
BASE_DISK="${VMDIR}/maze-install.qcow2"
BASE_VARS="${VMDIR}/OVMF_VARS.4m.fd"
BASE_TPM="${VMDIR}/tpm"
CODE=/usr/share/edk2/x64/OVMF_CODE.secboot.4m.fd
MEM="${MAZE_VM_MEM:-6G}"
CPUS="${MAZE_VM_CPUS:-4}"
LUKS_DELAY="${MAZE_VM_LUKS_DELAY:-20}"     # seconds from power-on to the prompt
BOOT_WAIT="${MAZE_VM_BOOT_WAIT:-240}"
KEEP=0

ALL=(baseline kernel-reinstall shim-trial-ok shim-trial-fail recovery-entry
     menu-migrate menu-fallback menu-keep-kernel menu-shim-trial-ok menu-shim-trial-fail
     menu-entries menu-sdboot-update-ok menu-sdboot-update-fail menu-unsigned-kernel)
PKGDIR="${MAZE_VM_PKGS:-${HERE}/../../repo-tools/work}"
PKG_PORT="${MAZE_VM_PKG_PORT:-8642}"
HTTP_PID=""

ok()  { printf '  \033[1;32m✓\033[0m %s\n' "$*"; }
bad() { printf '  \033[1;31m✗\033[0m %s\n' "$*"; FAILED=1; }
hdr() { printf '\n\033[1m== %s\033[0m\n' "$*"; }
die() { echo "sb-scenarios: $*" >&2; exit 2; }

# --- one VM ------------------------------------------------------------------
W=""; QEMU_PID=""; SWTPM_PID=""
stop_http() { [[ -n "${HTTP_PID}" ]] && kill "${HTTP_PID}" 2>/dev/null; HTTP_PID=""; }
stop_vm() {
    [[ -n "${QEMU_PID}" ]] && { kill "${QEMU_PID}" 2>/dev/null; wait "${QEMU_PID}" 2>/dev/null; }
    [[ -n "${SWTPM_PID}" ]] && kill "${SWTPM_PID}" 2>/dev/null
    QEMU_PID=""; SWTPM_PID=""
}
cleanup() {
    stop_vm
    stop_http
    if [[ -n "${W}" && -d "${W}" ]]; then
        if (( KEEP )); then echo ">> kept: ${W}"; else rm -rf "${W}"; fi
    fi
}
trap cleanup EXIT

start_vm() {
    W="$(mktemp -d "${VMDIR}/scenario.XXXXXX")"
    qemu-img create -q -f qcow2 -F qcow2 -b "${BASE_DISK}" "${W}/disk.qcow2" || die "overlay failed"
    cp "${BASE_VARS}" "${W}/vars.fd"
    local tpm=()
    if [[ -d "${BASE_TPM}" ]] && command -v swtpm >/dev/null 2>&1; then
        cp -R "${BASE_TPM}" "${W}/tpm"
        swtpm socket --tpm2 --tpmstate "dir=${W}/tpm" --ctrl "type=unixio,path=${W}/swtpm.sock" \
            --terminate >"${W}/swtpm.log" 2>&1 &
        SWTPM_PID=$!
        for _ in $(seq 1 20); do [[ -S "${W}/swtpm.sock" ]] && break; sleep 0.25; done
        tpm=(-chardev "socket,id=chrtpm,path=${W}/swtpm.sock"
             -tpmdev "emulator,id=tpm0,chardev=chrtpm" -device "tpm-crb,tpmdev=tpm0")
    fi
    qemu-system-x86_64 -machine "q35,smm=on,accel=kvm" -cpu host -smp "${CPUS}" -m "${MEM}" \
        -global "driver=cfi.pflash01,property=secure,value=on" \
        -drive "if=pflash,format=raw,readonly=on,file=${CODE}" \
        -drive "if=pflash,format=raw,file=${W}/vars.fd" \
        -drive "file=${W}/disk.qcow2,if=virtio,format=qcow2" \
        -device virtio-net-pci,netdev=n0 -netdev user,id=n0 \
        -vga std -display none -rtc base=utc \
        -qmp "unix:${W}/qmp.sock,server=on,wait=off" \
        -chardev "socket,path=${W}/qga.sock,server=on,wait=off,id=qga0" \
        -device virtio-serial -device "virtserialport,chardev=qga0,name=org.qemu.guest_agent.0" \
        "${tpm[@]}" -name "Maze SB scenario" >"${W}/qemu.log" 2>&1 &
    QEMU_PID=$!
    BOOTS=0
}

# Type the LUKS passphrase through QMP (US layout keycodes; ASCII letters,
# digits and the common punctuation).
type_luks() {
    [[ -n "${MAZE_VM_LUKS:-}" ]] || return 0
    python3 - "${W}/qmp.sock" "${MAZE_VM_LUKS}" <<'PY'
import json, socket, sys, time
path, text = sys.argv[1], sys.argv[2]
SHIFT = {'!':'1','@':'2','#':'3','$':'4','%':'5','^':'6','&':'7','*':'8','(':'9',')':'0',
         '_':'minus','+':'equal','{':'bracket_left','}':'bracket_right',':':'semicolon',
         '"':'apostrophe','<':'comma','>':'dot','?':'slash','|':'backslash','~':'grave_accent'}
PLAIN = {'-':'minus','=':'equal','[':'bracket_left',']':'bracket_right',';':'semicolon',
         "'":'apostrophe',',':'comma','.':'dot','/':'slash','\\':'backslash','`':'grave_accent',' ':'spc'}
s = socket.socket(socket.AF_UNIX); s.connect(path); f = s.makefile('rw')
f.readline(); f.write(json.dumps({"execute": "qmp_capabilities"}) + "\n"); f.flush(); f.readline()
def key(*names):
    keys = [{"type": "qcode", "data": n} for n in names]
    f.write(json.dumps({"execute": "send-key", "arguments": {"keys": keys}}) + "\n"); f.flush()
    f.readline(); time.sleep(0.05)
for c in text:
    if c.isalpha():   key(*(['shift', c.lower()] if c.isupper() else [c]))
    elif c.isdigit(): key(c)
    elif c in SHIFT:  key('shift', SHIFT[c])
    elif c in PLAIN:  key(PLAIN[c])
key('ret')
PY
}

qga() { python3 "${HERE}/qga.py" "${W}/qga.sock" exec --timeout "${2:-120}" -- "$1"; }

# Wait for the next boot to answer, with a boot_id different from $1.
wait_boot() {
    local prev="${1:-}" t0=${SECONDS} typed=0 id
    while (( SECONDS - t0 < BOOT_WAIT )); do
        kill -0 "${QEMU_PID}" 2>/dev/null || { bad "QEMU exited (see ${W}/qemu.log)"; return 1; }
        if (( !typed && SECONDS - t0 >= LUKS_DELAY )); then type_luks; typed=1; fi
        if python3 "${HERE}/qga.py" "${W}/qga.sock" wait 5 >/dev/null 2>&1; then
            id="$(qga 'cat /proc/sys/kernel/random/boot_id' 10 2>/dev/null)"
            if [[ -n "${id}" && "${id}" != "${prev}" ]]; then
                BOOT_ID="${id}"; BOOTS=$((BOOTS + 1))
                qga 'systemctl is-system-running --wait' 180 >/dev/null 2>&1 || true
                return 0
            fi
        fi
        sleep 3
    done
    bad "no boot within ${BOOT_WAIT}s"
    return 1
}

reboot_vm() {
    local prev="${BOOT_ID}"
    qga 'systemctl reboot' 10 >/dev/null 2>&1 || true
    sleep 5
    wait_boot "${prev}"
}

# --- checks shared by every scenario ----------------------------------------
check_healthy() {
    local out
    out="$(qga 'mokutil --sb-state' 20 2>&1)"
    [[ "${out}" == *"SecureBoot enabled"* ]] && ok "Secure Boot enforced" || bad "Secure Boot not on: ${out}"
    if qga 'maze-boot-check --no-flag >/tmp/bc.txt 2>&1' 120; then
        ok "maze-boot-check: sound"
    else
        bad "maze-boot-check reports a problem:"; qga 'cat /tmp/bc.txt' | sed 's/^/      /'
    fi
    out="$(qga "systemctl --failed --no-legend --plain | awk '{print \$1}'" 30)"
    [[ -z "${out}" ]] && ok "no failed units" || bad "failed units: ${out//$'\n'/ }"
}

# Make the packaged shim look new: strip one signature off the last known good
# copy (the remaining Microsoft 2011 signature still starts in OVMF's db).
make_shim_candidate() {
    qga 'sbattach --remove /var/lib/maze-secureboot/shimx64.efi >/dev/null 2>&1 && maze-sb-sign >/tmp/sign.txt 2>&1' 300 \
        || { bad "maze-sb-sign failed"; qga 'cat /tmp/sign.txt' | sed 's/^/      /'; return 1; }
    if qga 'efibootmgr | grep -q "^BootNext" && test -f "$(bootctl --print-esp-path)/EFI/maze-trial/BOOTX64.EFI"' 30; then
        ok "trial armed (BootNext + EFI/maze-trial)"
    else
        bad "trial not armed"; qga 'cat /tmp/sign.txt; efibootmgr' | sed 's/^/      /'; return 1
    fi
}

# --- scenarios ---------------------------------------------------------------
sc_baseline() {
    check_healthy
}

sc_kernel-reinstall() {
    # The real path a kernel update takes: pacman, the alpm hooks, the UKI
    # build, signing, grubx64.efi refresh — then a reboot into the result.
    if qga 'pacman -Sy --noconfirm linux >/tmp/pac.txt 2>&1' 900; then
        ok "pacman -S linux"
    else
        bad "pacman failed"; qga 'tail -n 30 /tmp/pac.txt' | sed 's/^/      /'; return
    fi
    reboot_vm || return
    local run img
    run="$(qga 'uname -r' 10)"
    img="$(qga "objcopy -O binary --only-section=.uname \"\$(bootctl --print-esp-path)/EFI/BOOT/grubx64.efi\" /dev/stdout | tr -d '\\0'" 30)"
    [[ -n "${run}" && "${run}" == "${img}" ]] && ok "booted the re-signed kernel (${run})" \
        || bad "running ${run}, grubx64.efi carries ${img}"
    check_healthy
}

sc_shim-trial-ok() {
    make_shim_candidate || return
    reboot_vm || return
    if qga "cmp -s /var/lib/maze-secureboot/shimx64.efi /usr/share/shim-signed/shimx64.efi && cmp -s \"\$(bootctl --print-esp-path)/${SHIM_REL}\" /usr/share/shim-signed/shimx64.efi" 30; then
        ok "candidate promoted to ${SHIM_REL}"
    else
        bad "candidate not promoted"
    fi
    qga 'efibootmgr | grep -qE "^BootNext|shim trial"' 20 && bad "trial entry/BootNext left behind" || ok "trial cleaned up"
    check_healthy
}

sc_shim-trial-fail() {
    make_shim_candidate || return
    # The trial shim cannot start its second stage: like a shim the firmware
    # or this machine refuses. The next start must be the usual one.
    qga 'rm -f "$(bootctl --print-esp-path)/EFI/maze-trial/grubx64.efi"' 20
    reboot_vm || return
    if qga 'test -s /var/lib/maze-secureboot/shim-rejected && ! cmp -s /var/lib/maze-secureboot/shimx64.efi /usr/share/shim-signed/shimx64.efi' 30; then
        ok "came back on the old shim; candidate rejected"
    else
        bad "candidate not rejected after a failed trial"
    fi
    qga 'efibootmgr | grep -qE "^BootNext|shim trial"' 20 && bad "trial entry/BootNext left behind" || ok "trial cleaned up"
    check_healthy
}

# --- maze-secureboot 3.0: the boot menu ---------------------------------------
# The image the firmware/shim started, as systemd-boot reports it (lower case).
loader_image() {
    qga "tail -c +5 /sys/firmware/efi/efivars/LoaderImageIdentifier-4a67b082-0a4c-41cf-b6c7-440b29bb8c4f 2>/dev/null | tr -d '\\0' | tr 'A-Z/' 'a-z\\\\'" 10
}
pkg_file() { # newest <name>-*.pkg.tar.zst in PKGDIR
    ls -1v "${PKGDIR}/$1"-[0-9]*-any.pkg.tar.zst 2>/dev/null | tail -n 1 | xargs -r basename
}
# Upgrade the installed (pre-3.0) VM to the packages under test, then let the
# one-time trial move it to the boot menu: armed by the upgrade, settled by the
# start through it.
upgrade_to_menu() {
    local f files=""
    for f in maze-secureboot maze-tools maze-snapshots; do
        f="$(pkg_file "$f")"
        [[ -n "${f}" ]] || { bad "no ${f} package in ${PKGDIR}"; return 1; }
        qga "curl -fsS -o /tmp/${f} http://10.0.2.2:${PKG_PORT}/${f}" 120 || { bad "download ${f} failed"; return 1; }
        files+=" /tmp/${f}"
    done
    if qga "pacman -U --noconfirm${files} >/tmp/pac.txt 2>&1" 900; then
        ok "upgraded:${files//\/tmp\//}"
    else
        bad "pacman -U failed"; qga 'tail -n 30 /tmp/pac.txt' | sed 's/^/      /'; return 1
    fi
    # post_upgrade queues maze-sb-resign; run it to the end here.
    qga 'systemctl start maze-sb-resign.service; maze-sb-sign >/tmp/sign.txt 2>&1' 600 || true
    # Already on the boot menu (a VM installed from a 3.0 ISO): nothing to move.
    if [[ "$(qga 'cat /var/lib/maze-secureboot/layout' 10)" == maze ]]; then
        SHIM_REL="EFI/maze/shimx64.efi"
        ok "already on the boot menu layout"
        return 0
    fi
    if qga 'test -s /var/lib/maze-secureboot/layout-pending && efibootmgr | grep -q "^BootNext" && efibootmgr | grep -q "boot menu trial"' 30; then
        ok "boot menu trial armed (BootNext)"
    else
        bad "boot menu trial not armed"; qga 'cat /tmp/sign.txt; efibootmgr; cat /var/lib/maze-secureboot/layout*' | sed 's/^/      /'; return 1
    fi
    reboot_vm || return 1
    qga 'systemctl start maze-sb-resign.service; maze-sb-sign >/tmp/sign2.txt 2>&1' 600 || true
    local img; img="$(loader_image)"
    [[ "${img}" == *'\efi\maze\grubx64.efi' ]] && ok "started through the boot menu (${img})" || bad "trial start came through ${img:-no boot menu}"
    [[ "$(qga 'cat /var/lib/maze-secureboot/layout' 10)" == maze ]] && ok "layout is now: maze" \
        || { bad "layout not switched"; qga 'cat /tmp/sign2.txt' | sed 's/^/      /'; return 1; }
    SHIM_REL="EFI/maze/shimx64.efi"
    return 0
}

check_menu_layout() {
    local esp nv
    esp="$(qga 'bootctl --print-esp-path' 10)"
    qga "test ! -e ${esp}/EFI/maze-recovery && test ! -e ${esp}/EFI/BOOT/grubx64.efi.maze-kver" 10 \
        && ok "pre-3.0 pieces removed (maze-recovery, .maze-kver)" || bad "pre-3.0 pieces left on the ESP"
    qga "maze-boot-check --no-flag | grep -q 'Boot menu (systemd-boot) is signed'" 120 \
        && ok "boot menu signed with the machine key" || bad "boot menu not reported signed"
    nv="$(qga 'efibootmgr -v' 20 | tr 'A-Z' 'a-z')"
    grep -E '^boot[0-9a-f]{4}\*? maze linux\s' <<<"${nv}" | grep -F '\efi\maze\shimx64.efi' >/dev/null \
        && ok "\"Maze Linux\" starts \\EFI\\maze\\shimx64.efi" || bad "\"Maze Linux\" does not start \\EFI\\maze"
    grep -q 'recovery kernel\|boot menu trial\|^bootnext' <<<"${nv}" \
        && bad "recovery/trial entries or BootNext left behind" || ok "no recovery/trial entries, no BootNext"
}

sc_menu-migrate() {
    upgrade_to_menu || return
    check_menu_layout
    check_healthy
    reboot_vm || return
    local img; img="$(loader_image)"
    [[ "${img}" == *'\efi\maze\grubx64.efi' || "${img}" == *'\efi\boot\grubx64.efi' ]] \
        && ok "a normal start uses the boot menu (${img})" || bad "a normal start came through ${img:-?}"
    check_healthy
}

sc_menu-fallback() {
    # A kernel that never completes a start: systemd-bless-boot cannot mark it
    # good (boot-complete.target masked on its cmdline). After /etc/kernel/tries
    # starts the menu must start another kernel by itself.
    upgrade_to_menu || return
    local dk esp tries n run
    esp="$(qga 'bootctl --print-esp-path' 10)"
    dk="$(qga "cat ${esp}/EFI/maze/default-kernel" 10)"
    tries="$(qga 'cat /etc/kernel/tries' 10)"
    qga "cp /etc/kernel/cmdline /tmp/cmdline.orig && sed -i '1s/\$/ systemd.mask=boot-complete.target/' /etc/kernel/cmdline \
         && kernel-install add ${dk} /usr/lib/modules/${dk}/vmlinuz >/tmp/ki.txt 2>&1; rc=\$?; cp /tmp/cmdline.orig /etc/kernel/cmdline; maze-sb-sign >/tmp/sign3.txt 2>&1; exit \$rc" 600 \
        || { bad "could not build the failing image"; qga 'cat /tmp/ki.txt' | sed 's/^/      /'; return; }
    qga "ls ${esp}/EFI/Linux/ | grep -q -- '-${dk}+${tries}.efi'" 10 && ok "new image of ${dk} has ${tries} tries" \
        || { bad "no boot-counted image"; qga "ls ${esp}/EFI/Linux/" | sed 's/^/      /'; return; }
    for n in $(seq 1 "${tries}"); do
        reboot_vm || return
        run="$(qga 'uname -r' 10)"
        [[ "${run}" == "${dk}" ]] || { bad "try ${n}: started ${run}, expected the failing ${dk}"; return; }
    done
    ok "${dk} used up its ${tries} tries"
    reboot_vm || return
    run="$(qga 'uname -r' 10)"
    [[ "${run}" != "${dk}" ]] && ok "the menu skipped it and started ${run}" || { bad "still starting ${dk}"; return; }
    qga "ls ${esp}/EFI/Linux/ | grep -q -- '-${dk}+0-${tries}.efi'" 10 && ok "marked as failed (+0-${tries})" || bad "no +0-${tries} image"
    qga 'maze-sb-sign 2>&1 | grep -q "did not start"' 300 && ok "maze-sb-sign reports the failed kernel" || bad "no warning from maze-sb-sign"
    qga "maze-sb-sign --retry-kernels >/dev/null 2>&1; ls ${esp}/EFI/Linux/ | grep -q -- '-${dk}+${tries}.efi'" 300 \
        && ok "--retry-kernels gives it ${tries} new tries" || bad "--retry-kernels did not reset the counter"
}

sc_menu-keep-kernel() {
    # An LTS update replaces the running version: the replaced version must stay
    # startable from the menu (its modules kept), and come up with them.
    upgrade_to_menu || return
    local cur kold older run esp
    esp="$(qga 'bootctl --print-esp-path' 10)"
    cur="$(qga 'pacman -Q linux-lts | cut -d" " -f2' 10)"
    kold="$(qga 'for d in /usr/lib/modules/*/; do [ "$(cat "${d}pkgbase" 2>/dev/null)" = linux-lts ] && basename "$d"; done' 10)"
    [[ -n "${cur}" && -n "${kold}" ]] || { bad "no linux-lts installed"; return; }
    older="$(qga "curl -fsS https://archive.archlinux.org/packages/l/linux-lts/ | grep -o 'linux-lts-[0-9][^\"]*-x86_64.pkg.tar.zst' | sort -uV | while read -r p; do v=\${p#linux-lts-}; v=\${v%-x86_64.pkg.tar.zst}; [ \$(vercmp \$v ${cur}) -lt 0 ] && echo \$p; done | tail -n 1" 120)"
    [[ -n "${older}" ]] || { bad "no older linux-lts in the Arch archive"; return; }
    qga "pacman -U --noconfirm https://archive.archlinux.org/packages/l/linux-lts/${older} >/tmp/pac.txt 2>&1" 900 \
        && ok "linux-lts ${cur} replaced by ${older%-x86_64.pkg.tar.zst}" \
        || { bad "pacman -U ${older} failed"; qga 'tail -n 20 /tmp/pac.txt' | sed 's/^/      /'; return; }
    qga "test -e /usr/lib/modules/.maze-kept/${kold}/modules.dep && test ! -e /usr/lib/modules/${kold}" 10 \
        && ok "modules of ${kold} kept aside" || { bad "${kold} not kept"; qga 'tail -n 20 /tmp/pac.txt' | sed 's/^/      /'; return; }
    qga "ls ${esp}/EFI/Linux/ | grep -q -- '-${kold}'" 10 && ok "its image stays in the menu" || { bad "image of ${kold} pruned"; return; }
    qga "bootctl set-oneshot '*-${kold}.efi'" 20 || { bad "bootctl set-oneshot failed"; return; }
    reboot_vm || return
    run="$(qga 'uname -r' 10)"
    [[ "${run}" == "${kold}" ]] && ok "started the kept ${kold} from the menu" || { bad "started ${run}, expected ${kold}"; return; }
    qga "findmnt /usr/lib/modules/${kold} >/dev/null && findmnt ${esp} >/dev/null && lsmod | grep -q ." 20 \
        && ok "its modules are in place (ESP mounted, modules loaded)" || bad "modules of the kept kernel not usable"
    reboot_vm || return
    run="$(qga 'uname -r' 10)"
    [[ "${run}" != "${kold}" ]] && ok "the next start is the default kernel again (${run})" || bad "still on the kept kernel"
    check_healthy
}

sc_menu-entries() {
    # The menu lists the installed kernels and nothing else: other systems
    # (Windows) and the firmware's "EFI default loader" stay out of it.
    upgrade_to_menu || return
    reboot_vm || return
    local ents k missing=""
    ents="$(qga "tail -c +5 /sys/firmware/efi/efivars/LoaderEntries-4a67b082-0a4c-41cf-b6c7-440b29bb8c4f | iconv -f UTF-16LE -t UTF-8 | tr '\\0' ' '" 10)"
    for k in $(qga 'ls /usr/lib/modules | grep -v "^\\."' 10); do
        grep -qF -- "-${k}" <<<"${ents}" || missing+=" ${k}"
    done
    [[ -z "${missing}" ]] && ok "every installed kernel is listed" || bad "kernels missing from the menu:${missing}"
    qga "grep -qx 'editor no' \$(bootctl --print-esp-path)/loader/loader.conf && grep -qx 'secure-boot-enroll off' \$(bootctl --print-esp-path)/loader/loader.conf" 10 \
        && ok "menu: no command-line editor, no key enrolment" || bad "loader.conf lacks editor no / secure-boot-enroll off"
    grep -qE 'auto-(windows|efi-default|efi-shell|osx)' <<<"${ents}" \
        && bad "other systems listed: ${ents}" || ok "nothing else listed (${ents})"
    # A run with nothing to change must leave the firmware entries alone (3.0.0-4
    # deleted and recreated them on every run: awk -v ate the backslashes).
    local before after sign
    before="$(qga 'efibootmgr | grep -i maze' 20)"
    sign="$(qga 'maze-sb-sign 2>&1' 600)"
    after="$(qga 'efibootmgr | grep -i maze' 20)"
    if [[ "${before}" == "${after}" ]] && ! grep -qE 'now starts|removed firmware boot entry|awk: warning' <<<"${sign}"; then
        ok "second run leaves the firmware entries as they are"
    else
        bad "second run rewrote the firmware entries:"; grep -E 'now starts|removed firmware|awk' <<<"${sign}" | sed 's/^/      /'
    fi
    check_healthy
}

# A systemd update with a new systemd-boot build: until it has started the
# machine once, EFI/BOOT/grubx64.efi (the disk's own entry in the firmware boot
# menu) keeps the previous menu. A "new build" here is the packaged file with
# padding appended: a different sha256, same code.
new_sdboot_build() {
    qga 'f=/usr/lib/systemd/boot/efi/systemd-bootx64.efi; cp -n $f /root/sdboot.orig; cp /root/sdboot.orig $f; head -c 512 /dev/zero >> $f; maze-sb-sign >/tmp/sd.txt 2>&1' 600
}
esp_sha() { qga "sha256sum \"\$(bootctl --print-esp-path)/$1\" | cut -d' ' -f1" 20; }

sc_menu-sdboot-update-ok() {
    upgrade_to_menu || return
    local before
    before="$(esp_sha EFI/BOOT/grubx64.efi)"
    new_sdboot_build || { bad "could not install the new build"; return; }
    qga 'test -s /var/lib/maze-secureboot/sdboot-pending' 10 && ok "new boot menu build is pending" \
        || { bad "no sdboot-pending"; qga 'cat /tmp/sd.txt' | sed 's/^/      /'; return; }
    [[ "$(esp_sha EFI/BOOT/grubx64.efi)" == "${before}" ]] && ok "EFI/BOOT keeps the previous menu" || { bad "EFI/BOOT replaced before a start"; return; }
    reboot_vm || return
    qga 'maze-sb-sign >/tmp/sd2.txt 2>&1; true' 600
    [[ "$(loader_image)" == *'\efi\maze\grubx64.efi' ]] && ok "started through the new menu" || bad "started through $(loader_image)"
    qga 'test ! -e /var/lib/maze-secureboot/sdboot-pending' 10 && ok "new build promoted" || { bad "still pending"; qga 'cat /tmp/sd2.txt' | sed 's/^/      /'; }
    [[ "$(esp_sha EFI/BOOT/grubx64.efi)" == "$(esp_sha EFI/maze/grubx64.efi)" ]] && ok "EFI/BOOT now has the new menu" || bad "EFI/BOOT not updated"
    check_healthy
}

sc_menu-sdboot-update-fail() {
    # The new build "does not start": the next start comes in through the
    # disk's own firmware entry (the removable path) instead.
    upgrade_to_menu || return
    local before disk
    before="$(esp_sha EFI/BOOT/grubx64.efi)"
    new_sdboot_build || { bad "could not install the new build"; return; }
    # What the firmware's entry for the disk itself starts: the removable path.
    disk="$(qga 'esp=$(bootctl --print-esp-path); dev=$(findmnt -no SOURCE "$esp"); efibootmgr --quiet --create --disk /dev/$(lsblk -rno PKNAME "$dev" | head -n1) --part $(lsblk -rno PARTN "$dev" | head -n1) --label "test removable path" --loader "\\EFI\\BOOT\\BOOTX64.EFI" >/dev/null 2>&1; efibootmgr | sed -n "s/^Boot\\([0-9A-Fa-f]\\{4\\}\\).*test removable path.*/\\1/p" | head -n 1' 30)"
    [[ -n "${disk}" ]] || { bad "could not make a firmware entry for the removable path"; return; }
    qga "efibootmgr --quiet --bootnext ${disk}" 20 || { bad "could not set BootNext"; return; }
    reboot_vm || return
    [[ "$(loader_image)" == *'\efi\boot\grubx64.efi' ]] && ok "the disk's own entry started the previous menu" || { bad "started through $(loader_image)"; return; }
    qga 'maze-sb-sign 2>&1 | grep -q "previous boot menu"' 600 && ok "maze-sb-sign says so" || bad "no warning from maze-sb-sign"
    qga 'test -s /var/lib/maze-secureboot/sdboot-pending' 10 && ok "new build still pending" || bad "new build promoted without starting"
    [[ "$(esp_sha EFI/BOOT/grubx64.efi)" == "${before}" ]] && ok "EFI/BOOT still has the previous menu" || bad "EFI/BOOT replaced"
    check_healthy
}

press_enter() {
    python3 - "${W}/qmp.sock" <<'PY'
import json, socket, sys
s = socket.socket(socket.AF_UNIX); s.connect(sys.argv[1]); f = s.makefile('rw')
f.readline(); f.write(json.dumps({"execute": "qmp_capabilities"}) + "\n"); f.flush(); f.readline()
f.write(json.dumps({"execute": "send-key", "arguments": {"keys": [{"type": "qcode", "data": "ret"}]}}) + "\n"); f.flush(); f.readline()
PY
}

sc_menu-unsigned-kernel() {
    # Secure Boot holds through the menu: a kernel image nobody signed, put on
    # the ESP and chosen for the next start, must not run.
    upgrade_to_menu || return
    local prev
    qga 'systemctl stop maze-sb-resign.path
         esp=$(bootctl --print-esp-path); tok=$(cat /etc/kernel/entry-token 2>/dev/null || cat /etc/machine-id)
         src=$(ls "$esp"/EFI/Linux/*-$(uname -r)*.efi | head -n 1); dst="$esp/EFI/Linux/$tok-0.0.0-unsigned.efi"
         cp "$src" "$dst"; while sbverify --list "$dst" 2>/dev/null | grep -q "signature [0-9]"; do sbattach --remove "$dst" || break; done
         ! sbverify --list "$dst" 2>/dev/null | grep -q "signature [0-9]" && bootctl set-oneshot "$tok-0.0.0-unsigned.efi"' 60 \
        && ok "unsigned copy of the kernel chosen for the next start" || { bad "could not stage the unsigned image"; return; }
    prev="${BOOT_ID}"
    qga 'systemctl reboot' 10 >/dev/null 2>&1 || true
    sleep 60
    # The menu refused it and waits (or already went on to the default). Enter
    # starts the highlighted default; at a LUKS prompt it is just an empty try.
    press_enter
    wait_boot "${prev}" || return
    local sel
    sel="$(qga "tail -c +5 /sys/firmware/efi/efivars/LoaderEntrySelected-4a67b082-0a4c-41cf-b6c7-440b29bb8c4f | iconv -f UTF-16LE -t UTF-8 | tr -d '\\0'" 10)"
    [[ "${sel}" != *unsigned* ]] && ok "the unsigned image did not run (started: ${sel})" || bad "the UNSIGNED image started: ${sel}"
    qga 'maze-boot-check --no-flag 2>&1 | grep -q "not signed with the machine key: .*0.0.0-unsigned"' 120 \
        && ok "maze-boot-check points at the unsigned image" || bad "maze-boot-check did not notice the unsigned image"
    qga 'rm -f "$(bootctl --print-esp-path)"/EFI/Linux/*-0.0.0-unsigned.efi' 20
    check_healthy
}

sc_menu-shim-trial-ok() {
    upgrade_to_menu || return
    sc_shim-trial-ok
}

sc_menu-shim-trial-fail() {
    upgrade_to_menu || return
    sc_shim-trial-fail
}

sc_recovery-entry() {
    # The firmware entry for the recovery kernel must really start it.
    local num
    num="$(qga "efibootmgr | sed -n 's/^Boot\\([0-9A-F]\\{4\\}\\)\\* Maze Linux (recovery kernel).*/\\1/p' | head -n1" 20)"
    [[ -n "${num}" ]] || { bad "no recovery entry"; return; }
    qga "efibootmgr --bootnext ${num} >/dev/null" 20
    reboot_vm || return
    local run lts
    run="$(qga 'uname -r' 10)"
    lts="$(qga 'cat /var/lib/maze-secureboot/recovery-kernel 2>/dev/null || ls /usr/lib/modules | grep -m1 lts' 10)"
    [[ "${run}" == *lts* ]] && ok "recovery entry started ${run}" || bad "recovery entry started ${run} (expected ${lts:-an lts kernel})"
    reboot_vm || return
    [[ "$(qga 'uname -r' 10)" != *lts* ]] && ok "next start is the default kernel again" \
        || bad "still on the recovery kernel after a normal restart"
}

# --- main --------------------------------------------------------------------
while [[ $# -gt 0 && "$1" == --* ]]; do
    case "$1" in
        --list) printf '%s\n' "${ALL[@]}"; exit 0 ;;
        --keep) KEEP=1; shift ;;
        *) die "unknown option $1" ;;
    esac
done
SCEN=("$@"); (( ${#SCEN[@]} )) || SCEN=("${ALL[@]}")
if [[ " ${SCEN[*]}" == *" menu-"* ]]; then
    [[ -n "$(pkg_file maze-secureboot)" ]] || die "no maze-secureboot package in ${PKGDIR} (MAZE_VM_PKGS)"
    python3 -m http.server "${PKG_PORT}" --bind 127.0.0.1 --directory "${PKGDIR}" >/dev/null 2>&1 &
    HTTP_PID=$!
fi

for t in qemu-system-x86_64 qemu-img python3; do command -v "$t" >/dev/null || die "missing: $t"; done
[[ -f "${CODE}" ]] || die "no Secure Boot OVMF (${CODE}); install edk2-ovmf"
[[ -f "${BASE_DISK}" && -f "${BASE_VARS}" ]] || die "no installed VM in ${VMDIR} (tools/vm-install-test.sh install, then boot once)"
command -v swtpm >/dev/null || echo ">> NOTE: swtpm not installed — scenarios run without a TPM" >&2

TOTAL_FAIL=0
for sc in "${SCEN[@]}"; do
    declare -F "sc_${sc}" >/dev/null || die "unknown scenario: ${sc} (see --list)"
    hdr "${sc}"
    FAILED=0; BOOT_ID=""; SHIM_REL="EFI/BOOT/BOOTX64.EFI"
    start_vm
    if wait_boot ""; then
        "sc_${sc}"
    fi
    stop_vm
    if (( KEEP )); then echo ">> kept: ${W}"; else rm -rf "${W}"; fi
    W=""
    (( FAILED )) && TOTAL_FAIL=$((TOTAL_FAIL + 1))
done

echo
if (( TOTAL_FAIL )); then
    printf '\033[1;31m%d of %d scenario(s) failed\033[0m\n' "${TOTAL_FAIL}" "${#SCEN[@]}"; exit 1
fi
printf '\033[1;32mall %d scenario(s) passed\033[0m\n' "${#SCEN[@]}"
