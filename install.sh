#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Colors
RESET="\033[0m"
BOLD="\033[1m"
DIM="\033[2m"
GREEN="\033[32m"
RED="\033[31m"
YELLOW="\033[33m"
CYAN="\033[36m"

DEST_BIN="/usr/local/bin/pm3"
SHORTCUT_BIN="/usr/local/bin/pm2"

ACTION_MODE="menu"
ASSUME_YES=false
for arg in "$@"; do
    case "$arg" in
        --install|--activate-pm3|--system)
            ACTION_MODE="install_pm3"
            ;;
        --update)
            ACTION_MODE="update_pm3"
            ;;
        --rollback|--restore-pm2)
            ACTION_MODE="restore_pm2"
            ;;
        --shortcut|--symlink-pm2)
            ACTION_MODE="create_shortcut"
            ;;
        --remove-pm2|--uninstall-pm2)
            ACTION_MODE="remove_pm2"
            ;;
        --status)
            ACTION_MODE="status_only"
            ;;
        -y|--yes)
            ASSUME_YES=true
            ;;
        -h|--help)
            cat <<EOF
Usage: sudo ./install.sh [OPTIONS]

Interactive installer, updater, and switcher between PM2 (Node.js) and PM3 (Rust).
Both share ~/.pm2 (dump.pm2, logs, pids, module_conf.json).

Options:
  (no args)        Show live status dashboard and interactive menu
  --install        Install /usr/local/bin/pm3 and migrate from PM2 to PM3
  --update         Update /usr/local/bin/pm3 and restart PM3 daemon
  --restore-pm2    Switch back from PM3 to PM2
  --shortcut       Create symlink /usr/local/bin/pm2 -> /usr/local/bin/pm3 (prompts to uninstall PM2 if present)
  --remove-pm2     Remove pm2 symlink (if shortcut) or uninstall real PM2 across system/Node managers
  --status         Print current PM2 / PM3 status and exit
  -y, --yes        Auto-confirm prompts in non-interactive runs
  -h, --help       Show this help message
EOF
            exit 0
            ;;
        *)
            echo -e "${RED}Unknown option: $arg${RESET}" >&2
            exit 1
            ;;
    esac
done

# Auto-elevate with sudo if not root (unless --status only)
if [[ "$EUID" -ne 0 && "$ACTION_MODE" != "status_only" ]]; then
    echo -e "${CYAN}[PM3] Elevating with sudo...${RESET}"
    exec sudo -E bash "$0" "$@"
fi

# Resolve real non-root target user & home directory under sudo
if [[ -n "${SUDO_USER:-}" && "${SUDO_USER}" != "root" ]]; then
    TARGET_USER="$SUDO_USER"
elif [[ "$EUID" -ne 0 ]]; then
    TARGET_USER="${USER:-$(id -un)}"
else
    LOGGED_USER="$(logname 2>/dev/null || true)"
    TARGET_USER="${LOGGED_USER:-root}"
fi

TARGET_HOME="$(getent passwd "$TARGET_USER" 2>/dev/null | cut -d: -f6 || true)"
if [[ -z "$TARGET_HOME" ]]; then
    if [[ "$TARGET_USER" == "root" ]]; then
        TARGET_HOME="/root"
    else
        TARGET_HOME="/home/$TARGET_USER"
    fi
fi

PM2_HOME_DIR="${PM2_HOME:-$TARGET_HOME/.pm2}"
BACKUP_DIR="$PM2_HOME_DIR/backups"
PM2_SERVICE="pm2-${TARGET_USER}.service"
PM3_SERVICE="pm3-${TARGET_USER}.service"
PM2_SERVICE_PATH="/etc/systemd/system/${PM2_SERVICE}"
PM3_SERVICE_PATH="/etc/systemd/system/${PM3_SERVICE}"
PM2_SERVICE_BAK="$BACKUP_DIR/${PM2_SERVICE}.bak"

# Build comprehensive PATH covering system + user Node/Rust version managers (NVM, FNM, Volta, Bun, pnpm, Yarn, asdf, mise, Cargo)
build_user_path() {
    local extra_dirs=(
        "$TARGET_HOME/.local/bin"
        "$TARGET_HOME/.npm-global/bin"
        "$TARGET_HOME/.npm-packages/bin"
        "$TARGET_HOME/.local/share/pnpm"
        "$TARGET_HOME/Library/pnpm"
        "$TARGET_HOME/.yarn/bin"
        "$TARGET_HOME/.config/yarn/global/node_modules/.bin"
        "$TARGET_HOME/.bun/bin"
        "$TARGET_HOME/.volta/bin"
        "$TARGET_HOME/.fnm/current/bin"
        "$TARGET_HOME/.asdf/shims"
        "$TARGET_HOME/.local/share/mise/shims"
        "$TARGET_HOME/.cargo/bin"
        "/snap/bin"
        "/opt/homebrew/bin"
        "/home/linuxbrew/.linuxbrew/bin"
        "/usr/local/sbin"
        "/usr/local/bin"
        "/usr/sbin"
        "/usr/bin"
        "/sbin"
        "/bin"
    )
    local glob_dirs=(
        "$TARGET_HOME/.nvm/versions/node"/*/bin
        "$TARGET_HOME/.local/share/fnm/node-versions"/*/installation/bin
        "$TARGET_HOME/.fnm/node-versions"/*/installation/bin
        "$TARGET_HOME/.asdf/installs/nodejs"/*/bin
        "$TARGET_HOME/.local/share/mise/installs/node"/*/bin
    )
    local d
    for d in "${glob_dirs[@]}"; do
        if [[ -d "$d" ]]; then
            extra_dirs=("$d" "${extra_dirs[@]}")
        fi
    done
    local joined
    joined="$(IFS=:; echo "${extra_dirs[*]}")"
    echo "${joined}:${PATH}"
}

USER_PATH="$(build_user_path)"

run_as_user() {
    if [[ "$EUID" -eq 0 && "$TARGET_USER" != "root" ]]; then
        sudo -u "$TARGET_USER" -H env HOME="$TARGET_HOME" USER="$TARGET_USER" LOGNAME="$TARGET_USER" PM2_HOME="$PM2_HOME_DIR" PATH="$USER_PATH" "$@"
    else
        env HOME="$TARGET_HOME" PM2_HOME="$PM2_HOME_DIR" PATH="$USER_PATH" "$@"
    fi
}

find_in_user_path() {
    local bin_name="$1"
    PATH="$USER_PATH" command -v "$bin_name" 2>/dev/null || true
}

has_systemd() {
    [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null 2>&1
}

pid_is_alive() {
    local pid_file="$1"
    if [[ -f "$pid_file" ]]; then
        local pid
        pid="$(tr -d '[:space:]' < "$pid_file" 2>/dev/null || true)"
        if [[ "$pid" =~ ^[0-9]+$ && "$pid" -gt 0 ]] && kill -0 "$pid" 2>/dev/null; then
            echo "$pid"
            return 0
        fi
    fi
    return 1
}

pid_rss_human() {
    local pid="$1"
    if [[ -r "/proc/$pid/status" ]]; then
        local kb
        kb="$(awk '/^VmRSS:/ {print $2}' "/proc/$pid/status" 2>/dev/null || echo 0)"
        if [[ "$kb" -ge 1024 ]]; then
            awk -v k="$kb" 'BEGIN { printf "%.1f MB", k / 1024.0 }'
        else
            echo "${kb} KB"
        fi
    else
        echo "-"
    fi
}

count_dump_apps() {
    local dump="$PM2_HOME_DIR/dump.pm2"
    if [[ ! -f "$dump" ]]; then
        echo "0 (no dump.pm2 yet)"
        return
    fi
    local cnt
    cnt="$(grep -o '"pm_exec_path"' "$dump" 2>/dev/null | wc -l | tr -d ' ')"
    echo "${cnt} saved service(s)"
}

# Checks whether a given path is a symlink pointing to pm3
is_pm3_shortcut() {
    local path="$1"
    if [[ -L "$path" ]]; then
        local target
        target="$(readlink -f "$path" 2>/dev/null || readlink "$path" 2>/dev/null || true)"
        if [[ "$target" == "$DEST_BIN" || "$(basename "$target")" == "pm3" ]]; then
            return 0
        fi
    fi
    return 1
}

# Finds ALL distinct real (non-pm3-shortcut) pm2 executables across system & user Node directories.
# Deduplicates canonical target paths (e.g. /usr/bin/pm2 and /usr/sbin/pm2 on merged-/usr distros).
find_all_real_pm2_bins() {
    local seen_real=""
    local IFS=':'
    for dir in $USER_PATH; do
        [[ -z "$dir" || ! -d "$dir" ]] && continue
        local cand="$dir/pm2"
        if [[ -x "$cand" || -L "$cand" ]]; then
            if is_pm3_shortcut "$cand"; then
                continue
            fi
            if [[ -e "$cand" ]]; then
                local canon
                canon="$(readlink -f "$cand" 2>/dev/null || echo "$cand")"
                case ":$seen_real:" in
                    *":$canon:"*) ;;
                    *)
                        seen_real="${seen_real}:${canon}"
                        echo "$cand"
                        ;;
                esac
            fi
        fi
    done
}

find_real_pm2_bin() {
    find_all_real_pm2_bins | head -n1
}

has_any_pm3_shortcut() {
    if is_pm3_shortcut "$SHORTCUT_BIN"; then
        return 0
    fi
    local found
    found="$(find_in_user_path pm2)"
    if [[ -n "$found" ]] && is_pm3_shortcut "$found"; then
        return 0
    fi
    return 1
}

# Classifies where a real pm2 binary came from for clear user display
describe_pm2_origin() {
    local bin_path="$1"
    local canon
    canon="$(readlink -f "$bin_path" 2>/dev/null || echo "$bin_path")"

    if command -v pacman >/dev/null 2>&1 && pacman -Qoq "$bin_path" >/dev/null 2>&1; then
        echo "pacman package ($(pacman -Qoq "$bin_path" 2>/dev/null))"
    elif command -v dpkg >/dev/null 2>&1 && dpkg -S "$bin_path" >/dev/null 2>&1; then
        echo "apt/dpkg package ($(dpkg -S "$bin_path" 2>/dev/null | cut -d: -f1 | head -n1))"
    elif command -v rpm >/dev/null 2>&1 && rpm -qf "$bin_path" >/dev/null 2>&1; then
        echo "rpm/dnf/zypper package ($(rpm -qf "$bin_path" 2>/dev/null | head -n1))"
    elif command -v apk >/dev/null 2>&1 && apk info --who-owns "$bin_path" >/dev/null 2>&1; then
        echo "Alpine apk package"
    elif [[ "$bin_path" == /snap/* || "$canon" == /snap/* ]]; then
        echo "Snap package"
    elif [[ "$bin_path" == *"/.nvm/"* ]]; then
        echo "NVM Node.js global npm"
    elif [[ "$bin_path" == *"fnm"* ]]; then
        echo "FNM Node.js global npm"
    elif [[ "$bin_path" == *"/.volta/"* ]]; then
        echo "Volta package manager"
    elif [[ "$bin_path" == *"/.bun/"* ]]; then
        echo "Bun global package"
    elif [[ "$bin_path" == *"pnpm"* ]]; then
        echo "pnpm global package"
    elif [[ "$bin_path" == *"yarn"* ]]; then
        echo "Yarn global package"
    elif [[ "$bin_path" == *"/.asdf/"* || "$bin_path" == *"mise"* ]]; then
        echo "asdf/mise Node.js global npm"
    elif [[ "$canon" == *"homebrew"* || "$canon" == *"linuxbrew"* ]]; then
        echo "Homebrew formula"
    elif [[ "$canon" == *"node_modules/pm2"* ]]; then
        echo "Node.js npm global"
    else
        echo "standalone binary"
    fi
}

normalize_ver() {
    local v="${1:-}"
    v="$(echo "$v" | tr -d '[:space:]')"
    echo "${v#v}"
}

get_installed_pm3_version() {
    if [[ -x "$DEST_BIN" ]]; then
        normalize_ver "$("$DEST_BIN" --version 2>/dev/null || echo "")"
    else
        local found
        found="$(find_in_user_path pm3)"
        if [[ -n "$found" ]]; then
            normalize_ver "$("$found" --version 2>/dev/null || echo "")"
        else
            echo ""
        fi
    fi
}

get_available_pm3_version() {
    if [[ -x "$SCRIPT_DIR/pm3" ]]; then
        normalize_ver "$("$SCRIPT_DIR/pm3" --version 2>/dev/null || echo "")"
        return
    fi
    if [[ -x "$SCRIPT_DIR/target/release/pm3" ]]; then
        normalize_ver "$("$SCRIPT_DIR/target/release/pm3" --version 2>/dev/null || echo "")"
        return
    fi
    if [[ -f "$SCRIPT_DIR/Cargo.toml" ]]; then
        local cver
        cver="$(sed -n 's/^version[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' "$SCRIPT_DIR/Cargo.toml" | head -n1)"
        if [[ -n "$cver" ]]; then
            normalize_ver "$cver"
            return
        fi
    fi
    if command -v curl >/dev/null 2>&1; then
        local tag
        tag="$(curl -fsSL --max-time 3 https://api.github.com/repos/masoud92m/pm3/releases/latest 2>/dev/null | sed -n 's/.*"tag_name":[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1 || true)"
        if [[ -n "$tag" ]]; then
            normalize_ver "$tag"
            return
        fi
    fi
    echo ""
}

service_state_label() {
    local svc_name="$1"
    local svc_path="$2"
    local bak_path="${3:-}"
    if ! has_systemd; then
        echo -e "${DIM}no-systemd${RESET}"
        return
    fi
    if [[ -f "$svc_path" ]]; then
        local en act
        en="$(systemctl is-enabled "$svc_name" 2>/dev/null || echo disabled)"
        act="$(systemctl is-active "$svc_name" 2>/dev/null || echo inactive)"
        if [[ "$en" == "enabled" ]]; then
            echo -e "${GREEN}enabled${RESET} (${act})"
        else
            echo -e "${YELLOW}${en}${RESET} (${act})"
        fi
    elif [[ -n "$bak_path" && -f "$bak_path" ]]; then
        echo -e "${YELLOW}disabled (backed up for rollback)${RESET}"
    else
        echo -e "${DIM}not installed${RESET}"
    fi
}

print_status_dashboard() {
    local real_bins=()
    while IFS= read -r line; do
        [[ -n "$line" ]] && real_bins+=("$line")
    done < <(find_all_real_pm2_bins)

    local shortcut_active=false
    if has_any_pm3_shortcut; then
        shortcut_active=true
    fi

    INSTALLED_PM3_VER="$(get_installed_pm3_version)"
    AVAILABLE_PM3_VER="$(get_available_pm3_version)"
    local pm2_pid pm3_pid
    pm2_pid="$(pid_is_alive "$PM2_HOME_DIR/pm2.pid" || true)"
    pm3_pid="$(pid_is_alive "$PM2_HOME_DIR/pm3.pid" || true)"

    local active_mgr
    if [[ -n "$pm3_pid" && -n "$pm2_pid" ]]; then
        active_mgr="${YELLOW}BOTH RUNNING (ready to consolidate)${RESET}"
    elif [[ -n "$pm3_pid" ]]; then
        active_mgr="${BOLD}${GREEN}PM3 (Rust)${RESET}"
    elif [[ -n "$pm2_pid" ]]; then
        active_mgr="${BOLD}${YELLOW}PM2 (Node.js)${RESET}"
    else
        active_mgr="${DIM}NONE RUNNING${RESET}"
    fi

    echo ""
    echo -e "${BOLD}${CYAN}╔══════════════════════════════════════════════════════════════════════════╗${RESET}"
    echo -e "${BOLD}${CYAN}║               PM3 / PM2 Manager — Live System Status                    ║${RESET}"
    echo -e "${BOLD}${CYAN}╚══════════════════════════════════════════════════════════════════════════╝${RESET}"
    echo -e "  Target User      : ${BOLD}${TARGET_USER}${RESET} (${TARGET_HOME})"
    echo -e "  Shared Folder    : ${BOLD}${PM2_HOME_DIR}${RESET}  [$(count_dump_apps)]"
    echo -e "  Active Manager   : ${active_mgr}"
    echo -e "${DIM}  ────────────────────────────────────────────────────────────────────────${RESET}"

    # PM3 section
    if [[ -n "$INSTALLED_PM3_VER" ]]; then
        local ver_note=""
        if [[ -n "$AVAILABLE_PM3_VER" && "$AVAILABLE_PM3_VER" != "$INSTALLED_PM3_VER" ]]; then
            ver_note="  ${BOLD}${YELLOW}★ Update available: v${INSTALLED_PM3_VER} → v${AVAILABLE_PM3_VER}${RESET}"
        elif [[ -n "$AVAILABLE_PM3_VER" ]]; then
            ver_note="  ${DIM}(up to date: v${AVAILABLE_PM3_VER})${RESET}"
        fi
        echo -e "  ${BOLD}PM3 (Rust)${RESET}       : ${GREEN}installed${RESET} (${DEST_BIN} v${INSTALLED_PM3_VER})${ver_note}"
    else
        local new_note=""
        if [[ -n "$AVAILABLE_PM3_VER" ]]; then
            new_note=" (available: v${AVAILABLE_PM3_VER})"
        fi
        echo -e "  ${BOLD}PM3 (Rust)${RESET}       : ${YELLOW}not installed in /usr/local/bin yet${RESET}${new_note}"
    fi
    if [[ -n "$pm3_pid" ]]; then
        echo -e "    ├─ Daemon      : ${GREEN}RUNNING${RESET} (PID ${pm3_pid}, RAM $(pid_rss_human "$pm3_pid"))"
    else
        echo -e "    ├─ Daemon      : ${DIM}stopped${RESET}"
    fi
    echo -e "    └─ Boot Startup: $(service_state_label "$PM3_SERVICE" "$PM3_SERVICE_PATH")"

    # PM2 section
    if [[ "${#real_bins[@]}" -gt 0 ]]; then
        local first_origin
        first_origin="$(describe_pm2_origin "${real_bins[0]}")"
        echo -e "  ${BOLD}PM2 (Node.js)${RESET}    : ${GREEN}installed${RESET} — ${real_bins[0]} ${DIM}[${first_origin}]${RESET}"
        local idx
        for ((idx = 1; idx < ${#real_bins[@]}; idx++)); do
            echo -e "    ├─ Extra Binary: ${real_bins[$idx]} ${DIM}[$(describe_pm2_origin "${real_bins[$idx]}")]${RESET}"
        done
    elif [[ "$shortcut_active" == true ]]; then
        local target_link
        target_link="$(readlink -f "$SHORTCUT_BIN" 2>/dev/null || echo "$DEST_BIN")"
        echo -e "  ${BOLD}PM2 Command${RESET}      : ${CYAN}SHORTCUT → PM3${RESET} (${SHORTCUT_BIN} → ${target_link})"
    else
        echo -e "  ${BOLD}PM2 (Node.js)${RESET}    : ${DIM}not installed${RESET}"
    fi

    if [[ "$shortcut_active" == true && "${#real_bins[@]}" -gt 0 ]]; then
        echo -e "    ├─ Shortcut    : ${YELLOW}WARNING: ${SHORTCUT_BIN} → pm3 exists alongside real PM2${RESET}"
    fi
    if [[ -n "$pm2_pid" ]]; then
        echo -e "    ├─ Daemon      : ${YELLOW}RUNNING${RESET} (PID ${pm2_pid}, RAM $(pid_rss_human "$pm2_pid"))"
    else
        echo -e "    ├─ Daemon      : ${DIM}stopped${RESET}"
    fi
    echo -e "    └─ Boot Startup: $(service_state_label "$PM2_SERVICE" "$PM2_SERVICE_PATH" "$PM2_SERVICE_BAK")"
    echo -e "${DIM}  ────────────────────────────────────────────────────────────────────────${RESET}"
}

resolve_or_build_pm3_binary() {
    if [[ -x "$SCRIPT_DIR/pm3" ]]; then
        echo "$SCRIPT_DIR/pm3"
        return 0
    fi
    if [[ -x "$SCRIPT_DIR/target/release/pm3" ]]; then
        echo "$SCRIPT_DIR/target/release/pm3"
        return 0
    fi
    local cargo_bin
    cargo_bin="$(find_in_user_path cargo)"
    if [[ -f "$SCRIPT_DIR/Cargo.toml" && -n "$cargo_bin" ]]; then
        echo -e "${CYAN}[PM3] Building optimized release binary with Cargo (as ${TARGET_USER})...${RESET}" >&2
        (cd "$SCRIPT_DIR" && run_as_user "$cargo_bin" build --release) >&2
        echo "$SCRIPT_DIR/target/release/pm3"
        return 0
    fi

    local arch target_triple tmp_dl
    arch="$(uname -m)"
    case "$arch" in
        x86_64|amd64)  target_triple="x86_64-unknown-linux-musl" ;;
        aarch64|arm64) target_triple="aarch64-unknown-linux-musl" ;;
        *)
            echo -e "${RED}[PM3] Unsupported architecture '$arch' and Cargo not found.${RESET}" >&2
            return 1
            ;;
    esac
    tmp_dl="$(mktemp -d)"
    local url="https://github.com/masoud92m/pm3/releases/latest/download/pm3-${target_triple}.tar.gz"
    echo -e "${CYAN}[PM3] Downloading static portable binary (${target_triple})...${RESET}" >&2
    curl -fsSL "$url" | tar -xz -C "$tmp_dl" --strip-components=1 "pm3-${target_triple}/pm3"
    chmod +x "$tmp_dl/pm3"
    echo "$tmp_dl/pm3"
}

install_binary_and_completions() {
    local bin_src
    bin_src="$(resolve_or_build_pm3_binary)"
    install -Dm755 "$bin_src" "$DEST_BIN"

    run_as_user mkdir -p "$PM2_HOME_DIR" "$BACKUP_DIR"

    if [[ -d "$TARGET_HOME/.config/fish" ]]; then
        run_as_user mkdir -p "$TARGET_HOME/.config/fish/completions"
        run_as_user bash -c "'$DEST_BIN' completion fish > '$TARGET_HOME/.config/fish/completions/pm3.fish'"
    fi
    echo -e "  ${GREEN}✔ Installed ${DEST_BIN} (v$("$DEST_BIN" --version))${RESET}"
}

install_and_activate_pm3() {
    echo ""
    echo -e "${BOLD}${CYAN}==> Step 1/4: Installing PM3 binary to ${DEST_BIN}...${RESET}"
    install_binary_and_completions

    echo -e "${BOLD}${CYAN}==> Step 2/4: Saving & gracefully disabling PM2 (keeping PM2 installed for rollback)...${RESET}"
    local real_pm2_bin pm2_pid
    real_pm2_bin="$(find_real_pm2_bin || true)"
    pm2_pid="$(pid_is_alive "$PM2_HOME_DIR/pm2.pid" || true)"

    if [[ -n "$real_pm2_bin" && -n "$pm2_pid" ]]; then
        echo "  Saving active PM2 process list to $PM2_HOME_DIR/dump.pm2..."
        run_as_user "$real_pm2_bin" save >/dev/null 2>&1 || true
    fi

    if [[ -f "$PM2_HOME_DIR/dump.pm2" ]]; then
        run_as_user cp -f "$PM2_HOME_DIR/dump.pm2" "$BACKUP_DIR/pre-pm3-switch.dump.pm2"
    fi

    if has_systemd && [[ -f "$PM2_SERVICE_PATH" ]]; then
        echo "  Backing up ${PM2_SERVICE_PATH} -> ${PM2_SERVICE_BAK}"
        cp -f "$PM2_SERVICE_PATH" "$PM2_SERVICE_BAK"
        chown "$TARGET_USER":"$(id -gn "$TARGET_USER")" "$PM2_SERVICE_BAK" 2>/dev/null || true
        systemctl disable --now "$PM2_SERVICE" >/dev/null 2>&1 || true
        rm -f "$PM2_SERVICE_PATH"
        systemctl daemon-reload
        echo -e "  ${GREEN}✔ Unstartup & stopped ${PM2_SERVICE} (backup saved)${RESET}"
    fi

    if [[ -n "$real_pm2_bin" ]] && pid_is_alive "$PM2_HOME_DIR/pm2.pid" >/dev/null 2>&1; then
        run_as_user "$real_pm2_bin" kill >/dev/null 2>&1 || true
    fi
    if pm2_pid="$(pid_is_alive "$PM2_HOME_DIR/pm2.pid" || true)" && [[ -n "$pm2_pid" ]]; then
        kill -TERM "$pm2_pid" 2>/dev/null || true
        sleep 0.5
    fi

    echo -e "${BOLD}${CYAN}==> Step 3/4: Registering PM3 boot startup & resurrecting services...${RESET}"
    if pid_is_alive "$PM2_HOME_DIR/pm3.pid" >/dev/null 2>&1; then
        run_as_user "$DEST_BIN" save >/dev/null 2>&1 || true
        run_as_user "$DEST_BIN" kill >/dev/null 2>&1 || true
    fi

    if has_systemd; then
        env PATH="$USER_PATH" "$DEST_BIN" startup systemd -u "$TARGET_USER" --hp "$TARGET_HOME"
        if [[ -f "$PM2_HOME_DIR/dump.pm2" ]]; then
            systemctl restart "$PM3_SERVICE"
        else
            run_as_user "$DEST_BIN" ping >/dev/null
            run_as_user "$DEST_BIN" save --force >/dev/null 2>&1 || true
            run_as_user "$DEST_BIN" kill >/dev/null 2>&1 || true
            systemctl restart "$PM3_SERVICE"
        fi
    else
        if [[ -f "$PM2_HOME_DIR/dump.pm2" ]]; then
            run_as_user "$DEST_BIN" resurrect
        else
            run_as_user "$DEST_BIN" ping
        fi
    fi

    run_as_user "$DEST_BIN" save --force >/dev/null 2>&1 || true

    echo -e "${BOLD}${CYAN}==> Step 4/4: Verifying active PM3 processes:${RESET}"
    run_as_user "$DEST_BIN" ls
    echo ""
    echo -e "${BOLD}${GREEN}✔ Migration complete! PM3 is now active on ${PM2_HOME_DIR} and enabled on boot.${RESET}"
}

update_pm3() {
    echo ""
    local old_ver new_ver
    old_ver="$(get_installed_pm3_version)"
    new_ver="$(get_available_pm3_version)"
    echo -e "${BOLD}${CYAN}==> Updating PM3 binary (current: ${old_ver:-not installed} → new: ${new_ver:-latest})...${RESET}"

    local was_running=false
    if [[ -x "$DEST_BIN" ]] && pid_is_alive "$PM2_HOME_DIR/pm3.pid" >/dev/null 2>&1; then
        was_running=true
        echo "  Saving active PM3 process list..."
        run_as_user "$DEST_BIN" save >/dev/null 2>&1 || true
    fi

    install_binary_and_completions

    if [[ "$was_running" == true ]]; then
        if has_systemd && [[ -f "$PM3_SERVICE_PATH" ]]; then
            systemctl restart "$PM3_SERVICE"
        else
            run_as_user "$DEST_BIN" update >/dev/null 2>&1 || {
                run_as_user "$DEST_BIN" kill >/dev/null 2>&1 || true
                run_as_user "$DEST_BIN" resurrect >/dev/null 2>&1 || true
            }
        fi
    fi

    local final_ver
    final_ver="$(get_installed_pm3_version)"
    echo -e "${BOLD}${GREEN}✔ PM3 is now at v${final_ver} (was: ${old_ver:-none})!${RESET}"
    if pid_is_alive "$PM2_HOME_DIR/pm3.pid" >/dev/null 2>&1; then
        run_as_user "$DEST_BIN" ls
    fi
}

# Universal PM2 uninstaller across ALL system & Node.js package managers:
#   - OS repos: pacman (Arch/Manjaro), apt/dpkg (Debian/Ubuntu), dnf/yum/rpm (Fedora/RHEL), zypper (openSUSE), apk (Alpine), snap, Homebrew
#   - Node managers: system npm, user npm, NVM (all installed Node versions), FNM (all versions), asdf/mise, Volta, Bun, pnpm, Yarn
#   - Leftover manual global node_modules/pm2 symlinks
# NEVER deletes ~/.pm2 (dump.pm2, logs, pids, backups, module_conf.json).
uninstall_all_real_pm2() {
    local real_bins=()
    while IFS= read -r line; do
        [[ -n "$line" ]] && real_bins+=("$line")
    done < <(find_all_real_pm2_bins)

    if [[ "${#real_bins[@]}" -eq 0 ]]; then
        echo -e "  ${DIM}No real PM2 (Node.js) installation found.${RESET}"
        return 0
    fi

    echo -e "${BOLD}${YELLOW}==> Uninstalling all detected PM2 (Node.js) installations...${RESET}"
    echo -e "  ${DIM}(Your ${PM2_HOME_DIR} folder, dump.pm2, backups, and logs will NOT be touched.)${RESET}"

    local primary_pm2="${real_bins[0]}"

    # 1. Save & stop running PM2 daemon + disable boot service
    if pid_is_alive "$PM2_HOME_DIR/pm2.pid" >/dev/null 2>&1; then
        echo "  Saving active PM2 process list before stopping..."
        run_as_user "$primary_pm2" save >/dev/null 2>&1 || true
    fi

    if has_systemd && [[ -f "$PM2_SERVICE_PATH" ]]; then
        systemctl disable --now "$PM2_SERVICE" >/dev/null 2>&1 || true
        rm -f "$PM2_SERVICE_PATH"
        systemctl daemon-reload
        echo -e "  ${GREEN}✔ Disabled & removed ${PM2_SERVICE}${RESET}"
    fi

    if pid_is_alive "$PM2_HOME_DIR/pm2.pid" >/dev/null 2>&1; then
        run_as_user "$primary_pm2" kill >/dev/null 2>&1 || true
    fi
    local leftover_pid
    if leftover_pid="$(pid_is_alive "$PM2_HOME_DIR/pm2.pid" || true)" && [[ -n "$leftover_pid" ]]; then
        kill -TERM "$leftover_pid" 2>/dev/null || true
        sleep 0.4
    fi

    # 2. Check OS package managers owning any detected pm2 binary
    local bin pkg
    for bin in "${real_bins[@]}"; do
        # Arch / Manjaro (pacman)
        if command -v pacman >/dev/null 2>&1; then
            pkg="$(pacman -Qoq "$bin" 2>/dev/null || true)"
            if [[ -n "$pkg" ]]; then
                echo "  Removing Arch/Manjaro package '$pkg' via pacman..."
                pacman -Rns --noconfirm "$pkg" || pacman -R --noconfirm "$pkg" || true
                continue
            fi
        fi

        # Debian / Ubuntu (dpkg + apt-get)
        if command -v dpkg >/dev/null 2>&1 && command -v apt-get >/dev/null 2>&1; then
            pkg="$(dpkg -S "$bin" 2>/dev/null | cut -d: -f1 | head -n1 || true)"
            if [[ -n "$pkg" ]]; then
                echo "  Removing Debian/Ubuntu package '$pkg' via apt-get..."
                DEBIAN_FRONTEND=noninteractive apt-get remove -y "$pkg" || true
                continue
            fi
        fi

        # Fedora / RHEL / Rocky / CentOS / openSUSE (rpm + dnf/yum/zypper)
        if command -v rpm >/dev/null 2>&1; then
            pkg="$(rpm -qf "$bin" 2>/dev/null | head -n1 || true)"
            if [[ -n "$pkg" && "$pkg" != *"not owned"* ]]; then
                if command -v dnf >/dev/null 2>&1; then
                    echo "  Removing RPM package '$pkg' via dnf..."
                    dnf remove -y "$pkg" || true
                elif command -v zypper >/dev/null 2>&1; then
                    echo "  Removing RPM package '$pkg' via zypper..."
                    zypper --non-interactive remove "$pkg" || true
                elif command -v yum >/dev/null 2>&1; then
                    echo "  Removing RPM package '$pkg' via yum..."
                    yum remove -y "$pkg" || true
                fi
                continue
            fi
        fi

        # Alpine (apk)
        if command -v apk >/dev/null 2>&1; then
            pkg="$(apk info --who-owns "$bin" 2>/dev/null | awk '/is owned by/ {print $NF}' | sed 's/-[0-9].*//' | head -n1 || true)"
            if [[ -n "$pkg" ]]; then
                echo "  Removing Alpine package '$pkg' via apk..."
                apk del "$pkg" || true
                continue
            fi
        fi

        # Snap
        if [[ "$bin" == /snap/* ]] && command -v snap >/dev/null 2>&1; then
            echo "  Removing Snap package 'pm2'..."
            snap remove pm2 || true
            continue
        fi
    done

    # Homebrew / Linuxbrew
    local brew_bin
    brew_bin="$(find_in_user_path brew)"
    if [[ -n "$brew_bin" ]] && run_as_user "$brew_bin" list --formula pm2 >/dev/null 2>&1; then
        echo "  Removing Homebrew formula 'pm2'..."
        run_as_user "$brew_bin" uninstall pm2 || true
    fi

    # 3. Node.js / JS package managers (system-global & user-global)
    # System npm & user npm
    if command -v npm >/dev/null 2>&1 && [[ -n "$(find_all_real_pm2_bins)" ]]; then
        npm uninstall -g pm2 >/dev/null 2>&1 || true
    fi
    local user_npm
    user_npm="$(find_in_user_path npm)"
    if [[ -n "$user_npm" && -n "$(find_all_real_pm2_bins)" ]]; then
        run_as_user "$user_npm" uninstall -g pm2 >/dev/null 2>&1 || true
    fi

    # Per-version NVM / FNM / asdf / mise Node installations
    local ver_bin_dir
    for ver_bin_dir in \
        "$TARGET_HOME/.nvm/versions/node"/*/bin \
        "$TARGET_HOME/.local/share/fnm/node-versions"/*/installation/bin \
        "$TARGET_HOME/.fnm/node-versions"/*/installation/bin \
        "$TARGET_HOME/.asdf/installs/nodejs"/*/bin \
        "$TARGET_HOME/.local/share/mise/installs/node"/*/bin; do
        if [[ -d "$ver_bin_dir" && -e "$ver_bin_dir/pm2" ]] && ! is_pm3_shortcut "$ver_bin_dir/pm2"; then
            echo "  Removing PM2 from Node environment: $ver_bin_dir"
            if [[ -x "$ver_bin_dir/node" && -e "$ver_bin_dir/npm" ]]; then
                run_as_user env PATH="$ver_bin_dir:$USER_PATH" "$ver_bin_dir/npm" uninstall -g pm2 >/dev/null 2>&1 || true
            fi
            rm -rf "$ver_bin_dir/pm2" "$ver_bin_dir/pm2-dev" "$ver_bin_dir/pm2-docker" "$ver_bin_dir/pm2-runtime" \
                   "$(dirname "$ver_bin_dir")/lib/node_modules/pm2" 2>/dev/null || true
        fi
    done

    # Volta
    local volta_bin
    volta_bin="$(find_in_user_path volta)"
    if [[ -n "$volta_bin" && -e "$TARGET_HOME/.volta/bin/pm2" ]] && ! is_pm3_shortcut "$TARGET_HOME/.volta/bin/pm2"; then
        echo "  Removing PM2 from Volta..."
        run_as_user "$volta_bin" uninstall pm2 >/dev/null 2>&1 || true
        rm -rf "$TARGET_HOME/.volta/bin/pm2" "$TARGET_HOME/.volta/bin/pm2-"* \
               "$TARGET_HOME/.volta/tools/image/packages/pm2" 2>/dev/null || true
    fi

    # Bun global
    local bun_bin
    bun_bin="$(find_in_user_path bun)"
    if [[ -n "$bun_bin" && -e "$TARGET_HOME/.bun/bin/pm2" ]] && ! is_pm3_shortcut "$TARGET_HOME/.bun/bin/pm2"; then
        echo "  Removing PM2 from Bun global..."
        run_as_user "$bun_bin" remove -g pm2 >/dev/null 2>&1 || true
        rm -f "$TARGET_HOME/.bun/bin/pm2" "$TARGET_HOME/.bun/bin/pm2-"* 2>/dev/null || true
    fi

    # pnpm global
    local pnpm_bin
    pnpm_bin="$(find_in_user_path pnpm)"
    if [[ -n "$pnpm_bin" && -n "$(find_all_real_pm2_bins)" ]]; then
        pnpm remove -g pm2 >/dev/null 2>&1 || true
        run_as_user "$pnpm_bin" remove -g pm2 >/dev/null 2>&1 || true
    fi

    # Yarn global
    local yarn_bin
    yarn_bin="$(find_in_user_path yarn)"
    if [[ -n "$yarn_bin" && -n "$(find_all_real_pm2_bins)" ]]; then
        yarn global remove pm2 >/dev/null 2>&1 || true
        run_as_user "$yarn_bin" global remove pm2 >/dev/null 2>&1 || true
    fi

    # 4. Clean any remaining orphaned node_modules/pm2 binaries (e.g. manual tarball or stale global prefix)
    local rem_bin canon_rem
    while IFS= read -r rem_bin; do
        [[ -z "$rem_bin" ]] && continue
        canon_rem="$(readlink -f "$rem_bin" 2>/dev/null || echo "$rem_bin")"
        if [[ "$canon_rem" == */node_modules/pm2/* ]]; then
            local nm_pm2_dir="${canon_rem%%/node_modules/pm2/*}/node_modules/pm2"
            local bin_dir
            bin_dir="$(dirname "$rem_bin")"
            echo "  Cleaning leftover npm directory: $nm_pm2_dir"
            rm -rf "$nm_pm2_dir" \
                   "$bin_dir/pm2" "$bin_dir/pm2-dev" "$bin_dir/pm2-docker" "$bin_dir/pm2-runtime" 2>/dev/null || true
        fi
    done < <(find_all_real_pm2_bins)

    # 5. Final verification
    local still_left=()
    while IFS= read -r line; do
        [[ -n "$line" ]] && still_left+=("$line")
    done < <(find_all_real_pm2_bins)

    if [[ "${#still_left[@]}" -eq 0 ]]; then
        echo -e "${BOLD}${GREEN}✔ All real PM2 (Node.js) installations removed! (${PM2_HOME_DIR} preserved.)${RESET}"
        return 0
    else
        echo -e "${RED}[ERROR] Could not automatically remove PM2 at: ${still_left[*]}${RESET}"
        echo "Please remove it manually and try again."
        return 1
    fi
}

create_pm2_shortcut() {
    echo ""
    if [[ ! -x "$DEST_BIN" ]]; then
        echo -e "${YELLOW}[PM3] ${DEST_BIN} is not installed yet. Installing it first...${RESET}"
        install_binary_and_completions
    fi

    # Deterministic check: NEVER shadow a real PM2 installation silently!
    local real_bins=()
    while IFS= read -r line; do
        [[ -n "$line" ]] && real_bins+=("$line")
    done < <(find_all_real_pm2_bins)

    if [[ "${#real_bins[@]}" -gt 0 ]]; then
        echo -e "${BOLD}${YELLOW}⚠ Real PM2 (Node.js) is currently installed on this system:${RESET}"
        local b
        for b in "${real_bins[@]}"; do
            echo -e "    • ${BOLD}${b}${RESET}  ${DIM}[$(describe_pm2_origin "$b")]${RESET}"
        done
        echo ""
        echo -e "  To avoid PATH priority conflicts, real PM2 must be uninstalled before creating"
        echo -e "  the ${BOLD}pm2 → pm3${RESET} shortcut. ${DIM}(Your ${PM2_HOME_DIR} dumps & logs will NOT be deleted.)${RESET}"
        echo ""

        local confirm="n"
        if [[ "$ASSUME_YES" == true ]]; then
            confirm="y"
        else
            read -rp "  Uninstall PM2 now and create pm2 → pm3 shortcut? [y/N]: " confirm
        fi

        if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
            echo -e "${YELLOW}Cancelled — PM2 was kept and NO shortcut was created.${RESET}"
            return 0
        fi

        if ! uninstall_all_real_pm2; then
            echo -e "${RED}Aborted shortcut creation because real PM2 is still present.${RESET}"
            return 1
        fi

        # If PM3 wasn't active yet, ensure PM3 takes over saved ~/.pm2 services seamlessly
        if ! pid_is_alive "$PM2_HOME_DIR/pm3.pid" >/dev/null 2>&1; then
            echo -e "${CYAN}==> Ensuring PM3 startup & services are active after removing PM2...${RESET}"
            if has_systemd; then
                env PATH="$USER_PATH" "$DEST_BIN" startup systemd -u "$TARGET_USER" --hp "$TARGET_HOME"
                systemctl restart "$PM3_SERVICE" || run_as_user "$DEST_BIN" resurrect || true
            else
                run_as_user "$DEST_BIN" resurrect || true
            fi
        fi
    fi

    if is_pm3_shortcut "$SHORTCUT_BIN"; then
        echo -e "${GREEN}✔ Shortcut is active: ${SHORTCUT_BIN} → $(readlink -f "$SHORTCUT_BIN")${RESET}"
        return 0
    fi

    ln -sfn "$DEST_BIN" "$SHORTCUT_BIN"
    hash -r 2>/dev/null || true
    echo -e "${BOLD}${GREEN}✔ Created clean shortcut: ${SHORTCUT_BIN} → ${DEST_BIN}${RESET}"
    echo -e "  Zero conflicts: running ${BOLD}pm2 ls${RESET}, ${BOLD}pm2 logs${RESET}, etc. now always runs ${BOLD}pm3${RESET}!"
}

remove_pm2_or_shortcut() {
    echo ""
    local real_bins=()
    while IFS= read -r line; do
        [[ -n "$line" ]] && real_bins+=("$line")
    done < <(find_all_real_pm2_bins)

    if has_any_pm3_shortcut && [[ "${#real_bins[@]}" -eq 0 ]]; then
        echo -e "${BOLD}${CYAN}==> Removing PM2 shortcut symlink (${SHORTCUT_BIN} → pm3)...${RESET}"
        rm -f "$SHORTCUT_BIN"
        echo -e "${BOLD}${GREEN}✔ Shortcut removed! (${SHORTCUT_BIN} deleted; pm3 itself was NOT touched.)${RESET}"
        return 0
    fi

    if [[ "${#real_bins[@]}" -eq 0 ]]; then
        echo -e "${DIM}Neither PM2 (Node.js) nor a pm2 → pm3 shortcut is installed.${RESET}"
        return 0
    fi

    # If both a shortcut and real PM2 somehow exist, clean real PM2 (or ask)
    echo -e "${BOLD}${YELLOW}Detected real PM2 installation(s):${RESET}"
    local b
    for b in "${real_bins[@]}"; do
        echo -e "  • ${BOLD}${b}${RESET}  ${DIM}[$(describe_pm2_origin "$b")]${RESET}"
    done
    local confirm="y"
    if [[ "$ASSUME_YES" != true ]]; then
        read -rp "  Confirm uninstalling PM2 (keeping ${PM2_HOME_DIR} intact)? [y/N]: " confirm
    fi
    if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
        echo "Cancelled."
        return 0
    fi
    uninstall_all_real_pm2
}

rollback_to_pm2() {
    echo ""
    local real_pm2_bin
    real_pm2_bin="$(find_real_pm2_bin || true)"
    if [[ -z "$real_pm2_bin" ]]; then
        echo -e "${RED}[ERROR] Real 'pm2' (Node.js) is not installed on this system.${RESET}"
        echo "Install PM2 first (e.g. 'sudo npm i -g pm2' or via your distro package manager), then run Rollback again."
        exit 1
    fi

    # Remove pm2 -> pm3 shortcut if present so real pm2 is never shadowed
    if is_pm3_shortcut "$SHORTCUT_BIN"; then
        rm -f "$SHORTCUT_BIN"
        echo -e "  ${GREEN}✔ Removed ${SHORTCUT_BIN} → pm3 shortcut${RESET}"
    fi

    echo -e "${BOLD}${CYAN}==> Step 1/4: Saving current PM3 process list to ${PM2_HOME_DIR}/dump.pm2...${RESET}"
    if [[ -x "$DEST_BIN" ]] && pid_is_alive "$PM2_HOME_DIR/pm3.pid" >/dev/null 2>&1; then
        run_as_user "$DEST_BIN" save >/dev/null 2>&1 || true
    fi

    echo -e "${BOLD}${CYAN}==> Step 2/4: Stopping PM3 & removing PM3 boot startup...${RESET}"
    if has_systemd && [[ -f "$PM3_SERVICE_PATH" ]]; then
        systemctl disable --now "$PM3_SERVICE" >/dev/null 2>&1 || true
        rm -f "$PM3_SERVICE_PATH"
        systemctl daemon-reload
        echo -e "  ${GREEN}✔ Disabled & removed ${PM3_SERVICE}${RESET}"
    fi
    if [[ -x "$DEST_BIN" ]] && pid_is_alive "$PM2_HOME_DIR/pm3.pid" >/dev/null 2>&1; then
        run_as_user "$DEST_BIN" kill >/dev/null 2>&1 || true
    fi

    echo -e "${BOLD}${CYAN}==> Step 3/4: Re-enabling PM2 boot startup & resurrecting services...${RESET}"
    if has_systemd; then
        if [[ -f "$PM2_SERVICE_BAK" ]]; then
            cp -f "$PM2_SERVICE_BAK" "$PM2_SERVICE_PATH"
            chmod 644 "$PM2_SERVICE_PATH"
            systemctl daemon-reload
            systemctl enable "$PM2_SERVICE"
            systemctl restart "$PM2_SERVICE"
            echo -e "  ${GREEN}✔ Restored original ${PM2_SERVICE} from backup and started it${RESET}"
        else
            env PATH="$USER_PATH" "$real_pm2_bin" startup systemd -u "$TARGET_USER" --hp "$TARGET_HOME" || true
            if [[ -f "$PM2_SERVICE_PATH" ]]; then
                systemctl enable "$PM2_SERVICE" >/dev/null 2>&1 || true
                systemctl restart "$PM2_SERVICE" || run_as_user "$real_pm2_bin" resurrect
            else
                run_as_user "$real_pm2_bin" resurrect
            fi
        fi
    else
        run_as_user "$real_pm2_bin" resurrect
    fi

    run_as_user "$real_pm2_bin" save >/dev/null 2>&1 || true

    echo -e "${BOLD}${CYAN}==> Step 4/4: Verifying active PM2 processes:${RESET}"
    run_as_user "$real_pm2_bin" ls
    echo ""
    echo -e "${BOLD}${GREEN}✔ Switched back to PM2! (${PM2_SERVICE} is active and managing ${PM2_HOME_DIR}).${RESET}"
}

# Execute non-interactive mode if requested via flag
case "$ACTION_MODE" in
    status_only)
        print_status_dashboard
        exit 0
        ;;
    install_pm3)
        print_status_dashboard
        install_and_activate_pm3
        exit 0
        ;;
    update_pm3)
        print_status_dashboard
        update_pm3
        exit 0
        ;;
    restore_pm2)
        print_status_dashboard
        rollback_to_pm2
        exit 0
        ;;
    create_shortcut)
        print_status_dashboard
        create_pm2_shortcut
        exit 0
        ;;
    remove_pm2)
        print_status_dashboard
        remove_pm2_or_shortcut
        exit 0
        ;;
esac

# Interactive menu
print_status_dashboard

REAL_PM2_FIRST="$(find_real_pm2_bin || true)"
SHORTCUT_ACTIVE=false
if has_any_pm3_shortcut; then
    SHORTCUT_ACTIVE=true
fi

UPDATE_BADGE=""
if [[ -n "$INSTALLED_PM3_VER" && -n "$AVAILABLE_PM3_VER" ]]; then
    if [[ "$INSTALLED_PM3_VER" != "$AVAILABLE_PM3_VER" ]]; then
        UPDATE_BADGE="${BOLD}${YELLOW}[UPDATE AVAILABLE: v${INSTALLED_PM3_VER} → v${AVAILABLE_PM3_VER}]${RESET}"
    else
        UPDATE_BADGE="${DIM}(installed: v${INSTALLED_PM3_VER} | new: v${AVAILABLE_PM3_VER} — same version)${RESET}"
    fi
elif [[ -n "$INSTALLED_PM3_VER" ]]; then
    UPDATE_BADGE="${DIM}(installed: v${INSTALLED_PM3_VER} | new: unknown)${RESET}"
elif [[ -n "$AVAILABLE_PM3_VER" ]]; then
    UPDATE_BADGE="${DIM}(installed: none | new: v${AVAILABLE_PM3_VER})${RESET}"
fi

if [[ -n "$REAL_PM2_FIRST" ]]; then
    SHORTCUT_LABEL="Create PM2 Shortcut → PM3 ${DIM}(will ask to uninstall real PM2 first)${RESET}"
    REMOVE_LABEL="Uninstall PM2 (Node.js)   ${DIM}(detected: ${REAL_PM2_FIRST})${RESET}"
elif [[ "$SHORTCUT_ACTIVE" == true ]]; then
    SHORTCUT_LABEL="Create PM2 Shortcut → PM3 ${DIM}(already active: ${SHORTCUT_BIN} → pm3)${RESET}"
    REMOVE_LABEL="Remove PM2 Shortcut       ${DIM}(delete symlink ${SHORTCUT_BIN} → pm3)${RESET}"
else
    SHORTCUT_LABEL="Create PM2 Shortcut → PM3 ${DIM}(symlink ${SHORTCUT_BIN} → ${DEST_BIN})${RESET}"
    REMOVE_LABEL="Uninstall PM2 / Shortcut  ${DIM}(none installed)${RESET}"
fi

echo ""
echo -e "  ${BOLD}Select an action:${RESET}"
echo -e "    ${BOLD}${GREEN}1)${RESET} Install & Switch to ${BOLD}PM3${RESET}       ${DIM}(Copy to /usr/local/bin, stop/unstartup PM2, startup PM3 & resurrect)${RESET}"
echo -e "    ${BOLD}${CYAN}2)${RESET} Update ${BOLD}PM3${RESET}                    ${UPDATE_BADGE}"
echo -e "    ${BOLD}${CYAN}3)${RESET} ${SHORTCUT_LABEL}"
echo -e "    ${BOLD}${RED}4)${RESET} ${REMOVE_LABEL}"
echo -e "    ${BOLD}${YELLOW}5)${RESET} Rollback & Switch to ${BOLD}PM2${RESET}      ${DIM}(Save state, unstartup PM3, restore PM2 startup & resurrect)${RESET}"
echo -e "    ${BOLD}6)${RESET} Exit"
echo ""
read -rp "  Enter choice [1-6]: " choice

case "${choice:-6}" in
    1)
        install_and_activate_pm3
        ;;
    2)
        update_pm3
        ;;
    3)
        create_pm2_shortcut
        ;;
    4)
        remove_pm2_or_shortcut
        ;;
    5)
        rollback_to_pm2
        ;;
    6|q|Q|"")
        echo "Exited without changes."
        exit 0
        ;;
    *)
        echo -e "${RED}Invalid choice: $choice${RESET}" >&2
        exit 1
        ;;
esac
