#!/usr/bin/env bash
#
# verify-iso.sh — Maze Linux ISO çıkış kapısı.
#
# Derlenen ISO'nun (veya henüz paketlenmemiş work/iso ağacının) boot zincirini
# doğrular. Root GEREKTİRMEZ, hiçbir şeyi değiştirmez, CI'da çalışacak şekilde
# yazıldı: her şey geçerse 0, tek bir kontrol düşerse 1 döner.
#
# Neden var: canlı ISO'nun boot zinciri mkarchiso'ya çalışma anında enjekte
# edilen bir fonksiyonla (_maze_sb_sign_esp) kuruluyor. O fonksiyon sessizce
# yanlış çalışırsa ISO "derlendi" der ama hiçbir makinede açılmaz. Bu script
# tam olarak o boşluğu kapatır.
#
# Kullanım:
#     tools/verify-iso.sh out/mazelinux-*.iso
#     tools/verify-iso.sh work/iso          # ISO paketlenmeden önce
#     tools/verify-iso.sh <hedef> --cert keys/secureboot/Maze.crt
#
set -uo pipefail

PROFILE_DIR="$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)"
CERT="${PROFILE_DIR}/keys/secureboot/Maze.crt"
TARGET=""
FAIL=0
TMP=""

ok()   { printf '  \033[1;32m✓\033[0m %s\n' "$*"; }
bad()  { printf '  \033[1;31m✗\033[0m %s\n' "$*"; FAIL=1; }
info() { printf '    %s\n' "$*"; }
hdr()  { printf '\n\033[1m%s\033[0m\n' "$*"; }

cleanup() { [[ -n "${TMP}" && -d "${TMP}" ]] && rm -rf "${TMP}"; }
trap cleanup EXIT

while [[ $# -gt 0 ]]; do
    case "$1" in
        --cert) CERT="$2"; shift 2 ;;
        -h|--help) sed -n '2,25p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) TARGET="$1"; shift ;;
    esac
done
[[ -n "${TARGET}" ]] || { echo "kullanim: $0 <iso|iso-agaci> [--cert <crt>]" >&2; exit 2; }
[[ -e "${TARGET}" ]] || { echo "bulunamadi: ${TARGET}" >&2; exit 2; }

for t in objcopy objdump bsdtar sbverify; do
    command -v "$t" >/dev/null 2>&1 || { echo "gerekli arac yok: $t" >&2; exit 2; }
done

# --- ESP dosyalarını eriş ------------------------------------------------
# ISO ise: firmware'in GERÇEKTEN boot ettiği şey ISO9660 ağacı değil, ISO'ya
# eklenen FAT ESP bölümüdür (GPT tipi C12A7328-…, El Torito UEFI imajı da aynı
# bloklara işaret eder). _maze_sb_sign_esp iki kopyayı ayrı ayrı yazar (mcopy →
# FAT, install → ISO9660), dolayısıyla asıl kontroller FAT'ten okunan dosyalarla
# yapılır; ISO9660 kopyasının onunla birebir aynı olduğu ayrıca doğrulanır.
# Dizin verilirse (work/iso) doğrudan o kullanılır.
TMP="$(mktemp -d)"
ESP=""
ISO_MODE=0
ESP_FILES=(EFI/BOOT/BOOTx64.EFI EFI/BOOT/grubx64.efi EFI/BOOT/mmx64.efi MOK.cer
           EFI/Linux/01-maze-lts.efi EFI/Linux/02-maze-linux.efi loader/loader.conf)
if [[ -d "${TARGET}" ]]; then
    ESP="${TARGET}"
    hdr "Kaynak: ISO ağacı — ${TARGET}"
else
    ISO_MODE=1
    hdr "Kaynak: ISO — ${TARGET} ($(du -h "${TARGET}" | cut -f1))"
    for t in sfdisk mcopy; do
        command -v "$t" >/dev/null 2>&1 || { echo "gerekli arac yok: $t" >&2; exit 2; }
    done
    # ISO9660 kopyası
    for f in "${ESP_FILES[@]}"; do
        mkdir -p "${TMP}/iso9660/$(dirname "$f")"
        bsdtar xOf "${TARGET}" "$f" > "${TMP}/iso9660/$f" 2>/dev/null || rm -f "${TMP}/iso9660/$f"
    done
    # FAT ESP bölümü: başlangıç sektörü × sektör boyutu = bayt ofseti (mtools
    # "dosya@@ofset" sözdizimi ile bağlamadan okunur, root gerekmez).
    esp_start="$(sfdisk -d "${TARGET}" 2>/dev/null \
        | awk -F'[:,]' 'tolower($0) ~ /type= *(c12a7328-f81f-11d2-ba4b-00a0c93ec93b|ef)(,|$)/ {
              for (i = 1; i <= NF; i++) if ($i ~ /start=/) { gsub(/[^0-9]/, "", $i); print $i; exit } }')"
    esp_ssz="$(sfdisk -d "${TARGET}" 2>/dev/null | awk -F': *' '/^sector-size:/{print $2; exit}')"
    mkdir -p "${TMP}/esp"
    if [[ -n "${esp_start}" ]]; then
        for f in "${ESP_FILES[@]}"; do
            mkdir -p "${TMP}/esp/$(dirname "$f")"
            mcopy -n -i "${TARGET}@@$(( esp_start * ${esp_ssz:-512} ))" "::/$f" "${TMP}/esp/$f" 2>/dev/null \
                || rm -f "${TMP}/esp/$f"
        done
    fi
    ESP="${TMP}/esp"
fi

BOOTX="${ESP}/EFI/BOOT/BOOTx64.EFI"
[[ -f "${BOOTX}" ]] || BOOTX="${ESP}/EFI/BOOT/BOOTX64.EFI"
GRUB="${ESP}/EFI/BOOT/grubx64.efi"
MM="${ESP}/EFI/BOOT/mmx64.efi"

# objcopy writes through a temp file: with /dev/stdout as the output it failed
# with "Permission denied" depending on what stdout was (a pipe, a terminal,
# root or not) — the section then read as empty and a good UKI looked broken.
sec()   { local _t; _t="$(mktemp -p "${TMP}")"
          objcopy -O binary --only-section="$2" "$1" "${_t}" 2>/dev/null && cat "${_t}"; rm -f "${_t}"; }
has()   { objdump -h "$1" 2>/dev/null | grep -qE "[[:space:]]$2[[:space:]]"; }
cnt()   { objdump -h "$1" 2>/dev/null | grep -cE "[[:space:]]$2[[:space:]]"; }

# İki düzen var (build.sh, MAZE_BOOT_MENU):
#   menü (varsayılan): grubx64.efi = Maze anahtarıyla imzalı systemd-boot, çekirdekler
#       EFI/Linux/01-maze-lts.efi (LTS + "safe graphics" profili) ve
#       EFI/Linux/02-maze-linux.efi (en yeni çekirdek) UKI'leri;
#   menüsüz (MAZE_BOOT_MENU=0): grubx64.efi doğrudan LTS UKI'si.
# Aşağıdaki UKI kontrolleri UKI değişkenindeki dosyaya (LTS) yapılır.
MENU=0
UKI="${GRUB}"
NEWEST="${ESP}/EFI/Linux/02-maze-linux.efi"
if [[ -s "${GRUB}" ]] && ! has "${GRUB}" ".linux" && has "${GRUB}" ".sdmagic"; then
    MENU=1
    UKI="${ESP}/EFI/Linux/01-maze-lts.efi"
fi

# --- 1. ESP düzeni -------------------------------------------------------
hdr "1. ESP düzeni"
if (( ISO_MODE )); then
    if [[ -n "${esp_start}" ]]; then
        ok "ISO'da FAT ESP bölümü var (sektör ${esp_start}) — kontroller firmware'in okuduğu bu kopyada"
    else
        bad "ISO'da EFI System Partition bulunamadı — USB/CD'den UEFI boot edemez"
    fi
fi
[[ -s "${BOOTX}" ]] && ok "BOOTx64.EFI var ($(du -h "${BOOTX}" | cut -f1))" \
                    || bad "BOOTx64.EFI yok — firmware açacak bir şey bulamaz"
[[ -s "${GRUB}"  ]] && ok "grubx64.efi var ($(du -h "${GRUB}" | cut -f1))" \
                    || bad "grubx64.efi yok — shim chainload edecek bir şey bulamaz"
if (( MENU )); then
    [[ -s "${UKI}" ]] && ok "EFI/Linux/01-maze-lts.efi var ($(du -h "${UKI}" | cut -f1)) — menünün varsayılanı" \
                      || bad "EFI/Linux/01-maze-lts.efi yok — menünün varsayılan girişi açılmaz"
    [[ -s "${NEWEST}" ]] && ok "EFI/Linux/02-maze-linux.efi var ($(du -h "${NEWEST}" | cut -f1)) — en yeni çekirdek girişi" \
                         || bad "EFI/Linux/02-maze-linux.efi yok — menüde 'Newest kernel' girişi olmaz"
    _lc="${ESP}/loader/loader.conf"
    if [[ -s "${_lc}" ]]; then
        grep -qE '^default[[:space:]]+01-maze-lts' "${_lc}" \
            && ok "loader.conf: varsayılan giriş LTS" || bad "loader.conf: 'default 01-maze-lts*' yok — yanlış çekirdek açılabilir"
        _to="$(awk '$1=="timeout"{print $2}' "${_lc}")"
        [[ -n "${_to}" ]] && ok "loader.conf: menü ${_to} sn görünür, sonra kendiliğinden açılır" \
                          || bad "loader.conf: timeout yok"
        grep -qE '^editor[[:space:]]+no' "${_lc}" \
            && ok "loader.conf: cmdline düzenleme kapalı" || bad "loader.conf: 'editor no' yok"
    else
        bad "loader/loader.conf yok — systemd-boot varsayılan girişi bilmez"
    fi
fi
[[ -s "${MM}"    ]] && ok "mmx64.efi var (MokManager)" \
                    || bad "mmx64.efi yok — kullanıcı anahtarı enroll edemez"
if [[ -s "${ESP}/MOK.cer" ]]; then ok "MOK.cer ESP kökünde"
else bad "MOK.cer yok — MokManager'da enroll edilecek sertifika bulunamaz"; fi

# --- 2. Zincirin doğru sırada olması ------------------------------------
hdr "2. Boot zinciri"
if [[ -s "${BOOTX}" ]]; then
    if has "${BOOTX}" ".linux"; then
        bad "BOOTx64.EFI bir UKI — shim olması gerekiyordu, zincir yanlış kurulmuş"
    else
        ok "BOOTx64.EFI bir UKI değil (shim olması beklenen)"
    fi
fi
if (( MENU )); then
    ok "grubx64.efi systemd-boot (açılış menüsü; shim onu, o UKI'leri açar)"
    for _u in "${UKI}" "${NEWEST}"; do
        [[ -s "${_u}" ]] || continue
        miss=""
        for s in .linux .initrd .cmdline .osrel; do has "${_u}" "$s" || miss="${miss} $s"; done
        if [[ -z "${miss}" ]]; then ok "$(basename "${_u}") geçerli bir UKI (.linux .initrd .cmdline .osrel)"
        else bad "$(basename "${_u}") UKI değil — eksik bölüm:${miss}"; fi
    done
    if [[ -s "${UKI}" ]]; then
        (( $(cnt "${UKI}" .profile) >= 2 && $(cnt "${UKI}" .cmdline) >= 2 )) \
            && ok "01-maze-lts.efi iki profil taşıyor (normal + safe graphics)" \
            || bad "01-maze-lts.efi'de 'Safe graphics (nomodeset)' profili yok"
    fi
elif [[ -s "${GRUB}" ]]; then
    miss=""
    for s in .linux .initrd .cmdline .osrel; do has "${GRUB}" "$s" || miss="${miss} $s"; done
    if [[ -z "${miss}" ]]; then ok "grubx64.efi geçerli bir UKI (.linux .initrd .cmdline .osrel)"
    else bad "grubx64.efi UKI değil — eksik bölüm:${miss}"; fi
fi

if (( ISO_MODE )); then
    for f in "${ESP_FILES[@]}"; do
        if [[ -f "${TMP}/esp/$f" && -f "${TMP}/iso9660/$f" ]]; then
            cmp -s "${TMP}/esp/$f" "${TMP}/iso9660/$f" \
                && ok "$f: ESP ve ISO9660 kopyaları aynı" \
                || bad "$f: ESP ve ISO9660 kopyaları FARKLI — ikisinden biri yanlış yazılmış"
        elif [[ -f "${TMP}/esp/$f" ]]; then
            bad "$f: ISO9660 ağacında yok (elle FAT'e kopyalanan kurulumlar açılmaz)"
        fi
    done
fi
if [[ -s "${BOOTX}" ]]; then
    # shim, firmware'in db'sindeki Microsoft UEFI CA ile imzalı olmalı; yoksa
    # Secure Boot açık hiçbir makinede ilk halka bile yüklenmez.
    if sbverify --list "${BOOTX}" 2>/dev/null | grep -q 'Microsoft Corporation UEFI CA'; then
        ok "BOOTx64.EFI (shim) Microsoft UEFI CA ile imzalı"
    else
        bad "BOOTx64.EFI Microsoft UEFI CA imzası taşımıyor — Secure Boot açık makinelerde açılmaz"
    fi
fi

# --- 3. Kesilme testi ----------------------------------------------------
hdr "3. Bütünlük"
for _u in "${UKI}" $( (( MENU )) && echo "${NEWEST}"); do
    [[ -s "${_u}" ]] || continue
    fsz=$(stat -c %s "${_u}"); maxend=0
    while read -r _ _ size _ _ off _; do
        [[ "$size" =~ ^[0-9a-f]+$ && "$off" =~ ^[0-9a-f]+$ ]] || continue
        end=$(( 0x$off + 0x$size )); (( end > maxend )) && maxend=$end
    done < <(objdump -h "${_u}" 2>/dev/null | sed -n 's/^ *\([0-9]\+\) \+\(\.[a-z]*\) \+\([0-9a-f]\+\) \+\([0-9a-f]\+\) \+\([0-9a-f]\+\) \+\([0-9a-f]\+\).*/\1 \2 \3 \4 \5 \6/p')
    if (( maxend > 0 && fsz >= maxend )); then
        ok "$(basename "${_u}") kesilmemiş (bölüm sonu ${maxend} ≤ dosya ${fsz})"
    else
        bad "$(basename "${_u}") KESİLMİŞ — bölümler ${maxend} bayta gidiyor, dosya ${fsz}"
    fi
    lin=$(sec "${_u}" .linux  | wc -c)
    ini=$(sec "${_u}" .initrd | wc -c)
    (( lin > 1000000 )) && ok "gömülü çekirdek makul ($(numfmt --to=iec "$lin"))" \
                        || bad "gömülü çekirdek çok küçük ($lin bayt)"
    (( ini > 1000000 )) && ok "gömülü initramfs makul ($(numfmt --to=iec "$ini"))" \
                        || bad "gömülü initramfs çok küçük ($ini bayt)"
done

# --- 4. Secure Boot imzası ----------------------------------------------
hdr "4. Secure Boot imzası"
if [[ ! -r "${CERT}" ]]; then
    bad "sertifika okunamadı: ${CERT}"
else
    for _u in "${GRUB}" $( (( MENU )) && echo "${UKI} ${NEWEST}"); do
        [[ -s "${_u}" ]] || continue
        if sbverify --cert "${CERT}" "${_u}" >/dev/null 2>&1; then
            ok "$(basename "${_u}") $(basename "${CERT}") ile imzalı"
        else
            bad "$(basename "${_u}") imzasız veya imza sertifikayla eşleşmiyor — Secure Boot açıkken açılmaz"
        fi
    done
fi

# --- 5. Gömülü cmdline ---------------------------------------------------
hdr "5. Gömülü kernel cmdline"
if [[ -s "${UKI}" ]]; then
    cmd="$(sec "${UKI}" .cmdline | tr -d '\0')"
    if [[ -z "${cmd}" ]]; then
        bad "cmdline boş — çekirdek canlı ortamı bulamaz"
    else
        info "${cmd}"
        idir="$(grep -oP '(?<=^install_dir=")[^"]+' "${PROFILE_DIR}/profiledef.sh" 2>/dev/null || echo maze)"
        grep -q "archisobasedir=${idir}" <<<"${cmd}" \
            && ok "archisobasedir=${idir} — profiledef ile uyumlu" \
            || bad "archisobasedir profiledef'teki install_dir='${idir}' ile uyuşmuyor"
        grep -q "archisosearchuuid=" <<<"${cmd}" \
            && ok "archisosearchuuid gömülü (medyum bulunabilir)" \
            || bad "archisosearchuuid yok — canlı medyum bulunamaz"
        grep -qw "copytoram=n" <<<"${cmd}" \
            && ok "copytoram=n — imaj RAM'e kopyalanmaz (boş splash'ta dakikalarca bekleme yok)" \
            || bad "copytoram=n yok — imaj 4 GiB altındaysa açılışta sessizce RAM'e kopyalanır"
        grep -qw "systemd.tpm2_measured_os=0" <<<"${cmd}" \
            && ok "systemd.tpm2_measured_os=0 — canlı ortam makinenin TPM'ine yazmaz" \
            || bad "systemd.tpm2_measured_os=0 yok — canlı ortam açıldığı makinenin TPM'ine SRK/EK yazar ve NvPCR birimleri canlıda FAIL olur"
        grep -qw "plymouth.use-simpledrm" <<<"${cmd}" \
            && ok "plymouth.use-simpledrm — splash firmware framebuffer'ında hemen açılır" \
            || bad "plymouth.use-simpledrm yok — initramfs'te kms hook'u olmadığından gerçek donanımda USB okunurken splash yerine boş/gri ekran"
        grep -qw "plymouth.ignore-serial-consoles" <<<"${cmd}" \
            && ok "plymouth.ignore-serial-consoles — VM'de seri konsol splash'ı yazı moduna düşürmez" \
            || bad "plymouth.ignore-serial-consoles yok — VM'de (systemd-stub console=ttyS0/hvc0 ekler) splash yerine boot mesajları akar"
        [[ "$(printf '%s' "${cmd}" | wc -l)" -eq 0 ]] \
            && ok "cmdline tek satır" || bad "cmdline birden fazla satır"
    fi
fi

# --- 6. Gömülü çekirdek sürümü ------------------------------------------
hdr "6. Gömülü çekirdek"
if (( MENU )) && [[ -s "${NEWEST}" ]]; then
    _nk="$(sec "${NEWEST}" .uname | tr -d '\0' | tr -d '[:space:]')"
    [[ -n "${_nk}" && "${_nk}" != *-lts ]] && ok "en yeni çekirdek girişi: ${_nk}" \
        || info "(en yeni çekirdek girişinin sürümü: ${_nk:-okunamadı})"
fi
if [[ -s "${UKI}" ]]; then
    kver="$(sec "${UKI}" .uname | tr -d '\0' | tr -d '[:space:]')"
    if [[ "${kver}" == *-lts ]]; then ok "çekirdek ${kver} (LTS)"
    elif [[ -n "${kver}" ]]; then bad "çekirdek ${kver} — live medium linux-lts ile açılmalı (build.sh)"
    else info "(.uname bölümü yok — ukify sürümüne göre normal olabilir)"; fi
fi

# --- 7. systemd-boot artığı kalmamış olmalı -----------------------------
hdr "7. Artık dosyalar"
if (( ISO_MODE )); then
    if [[ -n "${esp_start}" ]] \
       && mdir -i "${TARGET}@@$(( esp_start * ${esp_ssz:-512} ))" ::/EFI/systemd >/dev/null 2>&1; then
        bad "ESP'de EFI/systemd/ duruyor — _maze_sb_sign_esp systemd-boot'u silmemiş"
    elif bsdtar tf "${TARGET}" 2>/dev/null | grep -qi '^EFI/systemd/'; then
        bad "ISO9660 ağacında EFI/systemd/ duruyor — _maze_sb_sign_esp systemd-boot'u silmemiş"
    else
        ok "systemd-boot ESP'den ve ISO9660 ağacından kaldırılmış"
    fi
else
    [[ -d "${ESP}/EFI/systemd" ]] \
        && bad "ESP'de EFI/systemd/ duruyor — systemd-boot silinmemiş" \
        || ok "systemd-boot ESP'den kaldırılmış"
fi

if (( MENU )); then
    if (( ISO_MODE )); then
        if [[ -n "${esp_start}" ]] \
           && mdir -i "${TARGET}@@$(( esp_start * ${esp_ssz:-512} ))" ::/loader/entries >/dev/null 2>&1; then
            bad "ESP'de loader/entries duruyor — menüde silinmiş çekirdeklere giden bozuk girişler çıkar"
        else
            ok "ESP'de eski archiso menü girişleri yok"
        fi
    else
        [[ -d "${ESP}/loader/entries" ]] \
            && bad "loader/entries duruyor — menüde bozuk girişler çıkar" \
            || ok "eski archiso menü girişleri yok"
    fi
fi

# --- Sonuç ---------------------------------------------------------------
echo
if (( FAIL == 0 )); then
    printf '\033[1;32m  ISO boot zinciri DOĞRULANDI.\033[0m\n'
    printf '  Not: bu kontrol ISO'"'"'nun ESP düzenini doğrular, kurulumun\n'
    printf '  doğruluğunu değil. Kurulum testi için VM denemesi gerekir.\n'
    exit 0
else
    printf '\033[1;31m  DOĞRULAMA BAŞARISIZ — bu ISO yayınlanmamalı.\033[0m\n'
    exit 1
fi
