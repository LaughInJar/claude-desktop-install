#!/usr/bin/env bash
#
# Installiert und aktualisiert Claude Desktop aus Anthropics offiziellem
# Debian-Repository für den aktuellen User - ohne root, ohne dpkg/apt.
#
#   install-claude-desktop.sh              installieren bzw. aktualisieren
#   install-claude-desktop.sh --force      auch bei gleicher Version neu installieren
#   install-claude-desktop.sh check        nur nachsehen, ob es ein Update gibt
#   install-claude-desktop.sh uninstall    alles wieder entfernen (außer den User-Daten)
#
# Programm:    ~/Applications/Claude-Desktop
# Integration: ~/.local/share/{applications,icons,mime} und ~/.local/bin/claude-desktop

set -euo pipefail

readonly REPO_URL="https://downloads.claude.ai/claude-desktop/apt/stable"
readonly KEY_URL="https://downloads.claude.ai/claude-desktop/key.asc"
# Siehe https://code.claude.com/docs/en/desktop-linux
readonly KEY_FINGERPRINT="31DDDE24DDFAB679F42D7BD2BAA929FF1A7ECACE"

# Der Pfad muss über Updates hinweg gleich bleiben: Die App schreibt ihn in ihren
# Autostart-Eintrag und in die Manifeste für die Browser-Erweiterung.
INSTALL_DIR="$(realpath -m "$HOME/Applications/Claude-Desktop")"
readonly INSTALL_DIR
readonly VERSION_FILE="$INSTALL_DIR/.installed-version"

readonly DATA_DIR="${XDG_DATA_HOME:-$HOME/.local/share}"
readonly BIN_LINK="$HOME/.local/bin/claude-desktop"
# Der Name ist vorgegeben (Wayland app_id, Handler für claude://-Links).
readonly DESKTOP_FILE="$DATA_DIR/applications/com.anthropic.Claude.desktop"
readonly MIME_FILE="$DATA_DIR/mime/packages/com.anthropic.Claude.xml"
readonly AUTOSTART_FILE="${XDG_CONFIG_HOME:-$HOME/.config}/autostart/claude-desktop.desktop"

WORK_DIR=""

info() { printf '\033[1;32m*\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m*\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m*\033[0m %s\n' "$*" >&2; exit 1; }

usage() { sed -n '3,12s/^# \{0,1\}//p' "${BASH_SOURCE[0]}"; }

cleanup() {
    [[ -n $WORK_DIR ]] || return 0
    # Abbruch mitten im Austausch: alte Version zurückholen.
    if [[ -d $WORK_DIR/old && ! -e $INSTALL_DIR ]]; then
        mv "$WORK_DIR/old" "$INSTALL_DIR"
        warn "Die bisherige Version wurde wiederhergestellt."
    fi
    rm -rf "$WORK_DIR"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

require_tools() {
    local tool missing=()
    for tool in "$@"; do
        command -v "$tool" >/dev/null || missing+=("$tool")
    done
    [[ ${#missing[@]} -eq 0 ]] || die "Es fehlen Programme: ${missing[*]}"
}

fetch() { curl -fL --proto '=https' --retry 3 "$@"; }

check_sha256() {
    local file=$1 expected=$2
    [[ $expected =~ ^[0-9a-f]{64}$ ]] || die "Keine gültige Prüfsumme für $(basename "$file") gefunden."
    sha256sum --check --status <<<"$expected  $file" || die "Falsche Prüfsumme: $(basename "$file")"
}

debian_arch() {
    case "$(uname -m)" in
        x86_64)  echo amd64 ;;
        aarch64) echo arm64 ;;
        *)       die "Nicht unterstützte Architektur: $(uname -m)" ;;
    esac
}

installed_version() { cat "$VERSION_FILE" 2>/dev/null || true; }

is_running() {
    local exe
    for exe in /proc/[0-9]*/exe; do
        if [[ $(readlink "$exe" 2>/dev/null) == "$INSTALL_DIR"/* ]]; then
            return 0
        fi
    done
    return 1
}

ensure_not_running() {
    if is_running; then
        die "Claude Desktop läuft noch (eventuell nur im Tray). Bitte zuerst beenden."
    fi
}

# Prüft die Kette Schlüssel -> Release -> Packages und setzt
# LATEST_VERSION, DEB_PATH und DEB_SHA256.
load_latest_release() {
    local index status valid_until
    index="main/binary-$(debian_arch)/Packages"

    fetch -sS -o "$WORK_DIR/key.asc" "$KEY_URL"
    # Nicht InRelease: Dessen eingebettete Signatur lehnt GnuPG als ungültig ab (Stand 12/2026).
    fetch -sS -o "$WORK_DIR/Release" "$REPO_URL/dists/stable/Release"
    fetch -sS -o "$WORK_DIR/Release.gpg" "$REPO_URL/dists/stable/Release.gpg"
    gpg --homedir "$WORK_DIR" --batch --quiet --dearmor -o "$WORK_DIR/key.gpg" "$WORK_DIR/key.asc"

    status=$(gpgv --homedir "$WORK_DIR" --keyring "$WORK_DIR/key.gpg" --status-fd 1 \
        "$WORK_DIR/Release.gpg" "$WORK_DIR/Release" 2>/dev/null) || true
    grep -qE "^\[GNUPG:\] VALIDSIG .* $KEY_FINGERPRINT\$" <<<"$status" ||
        die "Die Signatur des Repositorys ist ungültig oder stammt von einem unbekannten Schlüssel."

    valid_until=$(sed -n 's/^Valid-Until: //p' "$WORK_DIR/Release")
    if [[ -n $valid_until && $(date -d "$valid_until" +%s) -lt $(date +%s) ]]; then
        die "Der Repository-Index ist abgelaufen (gültig bis $valid_until)."
    fi

    fetch -sS -o "$WORK_DIR/Packages" "$REPO_URL/dists/stable/$index"
    check_sha256 "$WORK_DIR/Packages" "$(awk -v path="$index" '
        /^[^ ]/ { in_sha256 = ($1 == "SHA256:") }
        in_sha256 && $3 == path { print $1 }' "$WORK_DIR/Release")"

    IFS=$'\t' read -r LATEST_VERSION DEB_PATH DEB_SHA256 < <(awk '
        BEGIN { RS = ""; FS = "\n"; OFS = "\t" }
        {
            split("", field)
            for (i = 1; i <= NF; i++)
                if (p = index($i, ": ")) field[substr($i, 1, p - 1)] = substr($i, p + 2)
            if (field["Package"] == "claude-desktop")
                print field["Version"], field["Filename"], field["SHA256"]
        }' "$WORK_DIR/Packages" | sort -t $'\t' -k1,1V | tail -n 1) ||
        die "Im Repository wurde kein claude-desktop-Paket gefunden."
}

download_and_unpack() {
    local deb="$WORK_DIR/claude-desktop.deb" data progress=(-sS)
    [[ -t 2 ]] && progress=(--progress-bar)

    info "Lade Claude Desktop $LATEST_VERSION herunter ..."
    fetch "${progress[@]}" -o "$deb" "$REPO_URL/$DEB_PATH"
    check_sha256 "$deb" "$DEB_SHA256"

    info "Entpacke ..."
    data=$(ar t "$deb" | grep '^data\.tar') || die "Unerwarteter Aufbau des Debian-Pakets."
    ar p "$deb" "$data" >"$WORK_DIR/$data"
    mkdir "$WORK_DIR/pkg"
    tar -xf "$WORK_DIR/$data" -C "$WORK_DIR/pkg"
    [[ -x $WORK_DIR/pkg/usr/lib/claude-desktop/claude-desktop ]] ||
        die "Unerwarteter Aufbau des Debian-Pakets."
}

install_program() {
    local new="$WORK_DIR/pkg/usr/lib/claude-desktop"
    echo "$LATEST_VERSION" >"$new/$(basename "$VERSION_FILE")"

    # WORK_DIR liegt neben INSTALL_DIR, beide mv sind also nur Umbenennungen.
    ensure_not_running
    if [[ -e $INSTALL_DIR ]]; then
        mv "$INSTALL_DIR" "$WORK_DIR/old"
    fi
    mv "$new" "$INSTALL_DIR"
}

refresh_desktop_caches() {
    # Aktualisierter Zeitstempel = Icon-Caches gelten als veraltet.
    [[ ! -d $DATA_DIR/icons/hicolor ]] || touch "$DATA_DIR/icons/hicolor"
    if command -v update-mime-database >/dev/null && [[ -d $DATA_DIR/mime/packages ]]; then
        update-mime-database "$DATA_DIR/mime" || warn "update-mime-database ist fehlgeschlagen."
    fi
    if command -v update-desktop-database >/dev/null && [[ -d $DATA_DIR/applications ]]; then
        update-desktop-database -q "$DATA_DIR/applications" || warn "update-desktop-database ist fehlgeschlagen."
    fi
}

# Übernimmt, was im Paket unter /usr/share liegt bzw. was das postinst-Script einrichtet.
install_integration() {
    local share="$WORK_DIR/pkg/usr/share" icon

    mkdir -p "$(dirname "$DESKTOP_FILE")"
    sed "s|^Exec=claude-desktop|Exec=\"$INSTALL_DIR/claude-desktop\"|" \
        "$share/applications/com.anthropic.Claude.desktop" >"$DESKTOP_FILE"

    for icon in "$share"/icons/hicolor/*/apps/claude-desktop.png; do
        install -Dm644 "$icon" "$DATA_DIR/icons/${icon#"$share/icons/"}"
    done

    install -Dm644 "$INSTALL_DIR/resources/linux-mime/com.anthropic.Claude.xml" "$MIME_FILE"

    if [[ -e $BIN_LINK && ! -L $BIN_LINK ]]; then
        warn "$BIN_LINK ist kein Symlink und bleibt unverändert."
    else
        mkdir -p "$(dirname "$BIN_LINK")"
        ln -sfn "$INSTALL_DIR/claude-desktop" "$BIN_LINK"
    fi

    refresh_desktop_caches
}

check_runtime() {
    local missing
    missing=$(ldd "$INSTALL_DIR/claude-desktop" | awk '/not found/ { print $1 }' | sort -u | paste -sd ' ')
    [[ -z $missing ]] || warn "Es fehlen Bibliotheken: $missing"

    # Ohne root gibt es kein SUID-chrome-sandbox, also braucht die Sandbox User-Namespaces.
    unshare --user --map-root-user true 2>/dev/null ||
        warn "User-Namespaces sind nicht verfügbar (CONFIG_USER_NS), die App wird so nicht starten."
}

prepare_work_dir() {
    require_tools curl gpg gpgv sha256sum awk sed sort ar tar xz
    mkdir -p "$(dirname "$INSTALL_DIR")"
    WORK_DIR=$(mktemp -d "$(dirname "$INSTALL_DIR")/.claude-desktop.XXXXXX")
}

cmd_install() {
    local force=$1 current
    current=$(installed_version)
    if [[ -e $INSTALL_DIR && -z $current ]]; then
        die "$INSTALL_DIR existiert bereits, stammt aber nicht von diesem Script."
    fi

    prepare_work_dir
    load_latest_release
    if [[ $current == "$LATEST_VERSION" && $force == false ]]; then
        info "Claude Desktop $current ist aktuell."
        return
    fi

    ensure_not_running
    download_and_unpack
    install_program
    install_integration
    check_runtime

    if [[ -z $current || $current == "$LATEST_VERSION" ]]; then
        info "Claude Desktop $LATEST_VERSION wurde in $INSTALL_DIR installiert."
    else
        info "Claude Desktop wurde aktualisiert: $current -> $LATEST_VERSION"
    fi
}

cmd_check() {
    local current
    current=$(installed_version)
    prepare_work_dir
    load_latest_release
    info "Installiert: ${current:-nicht installiert}"
    info "Verfügbar:   $LATEST_VERSION"
}

cmd_uninstall() {
    [[ -n $(installed_version) ]] || die "In $INSTALL_DIR ist keine Installation von diesem Script."
    ensure_not_running

    rm -rf "$INSTALL_DIR"
    rm -f "$DESKTOP_FILE" "$MIME_FILE" "$DATA_DIR"/icons/hicolor/*/apps/claude-desktop.png
    if [[ $(readlink "$BIN_LINK") == "$INSTALL_DIR/claude-desktop" ]]; then
        rm -f "$BIN_LINK"
    fi
    if grep -qsF "$INSTALL_DIR/" "$AUTOSTART_FILE"; then
        rm -f "$AUTOSTART_FILE"
    fi
    refresh_desktop_caches

    info "Claude Desktop wurde entfernt. Deine Daten liegen weiterhin in ${XDG_CONFIG_HOME:-$HOME/.config}/Claude."
}

main() {
    [[ $EUID -ne 0 ]] || die "Bitte als normaler User ausführen, nicht als root."
    case "${1:-install}" in
        install|update) cmd_install false ;;
        --force)        cmd_install true ;;
        check)          cmd_check ;;
        uninstall)      cmd_uninstall ;;
        -h|--help|help) usage ;;
        *)              usage >&2; exit 2 ;;
    esac
}

main "$@"
