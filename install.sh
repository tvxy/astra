#!/bin/bash
set -euo pipefail
if [[ ! -r /etc/os-release ]]; then
    echo 'Only Ubuntu 22.04 or newer is supported.' >&2
    exit 1
fi
source /etc/os-release
if [[ "${ID:-}" != ubuntu || -z "${VERSION_ID:-}" ]]; then
    echo 'Only Ubuntu 22.04 or newer is supported.' >&2
    exit 1
fi
if [[ $(printf '%s\n' 22.04 "$VERSION_ID" | sort -V | head -n 1) != 22.04 ]]; then
    echo 'Only Ubuntu 22.04 or newer is supported.' >&2
    exit 1
fi

export LANG=C.UTF-8
export LC_ALL=C.UTF-8
umask 077

streamed_install=false
if [[ -z "${BASH_SOURCE[0]:-}" ]]; then
    streamed_install=true
fi

prompt() {
    if [[ "$streamed_install" == true ]]; then
        if ! IFS= read "$@" </dev/tty; then
            echo 'Open an interactive terminal to complete Astra setup.' >&2
            return 1
        fi
    else
        IFS= read "$@"
    fi
}

install_astra() {
    case "$(uname -m)" in
        x86_64) arch=amd64 ;;
        aarch64|arm64) arch=arm64 ;;
        *) echo 'Unsupported CPU architecture.' >&2; exit 1 ;;
    esac

    if [[ $EUID -ne 0 ]]; then
        if [[ "$streamed_install" == true ]]; then
            echo 'Root privileges are required. Run the streamed installer with curl ... | sudo bash.' >&2
            exit 1
        fi
        if ! command -v sudo >/dev/null 2>&1; then
            echo 'sudo is required. Run this script as root to prepare the environment.' >&2
            exit 1
        fi
        echo 'Requesting root privileges through sudo.'
        exec sudo /usr/bin/env \
            ASTRA_USER="${ASTRA_USER:-}" \
            ASTRA_PORT="${ASTRA_PORT:-}" \
            ASTRA_VERSION="${ASTRA_VERSION:-}" \
            SSH_CONNECTION="${SSH_CONNECTION:-}" \
            /bin/bash "$0" "$@"
    fi

    if (( $# > 1 )) || [[ ${1:-} != '' && ${1:-} != --local ]]; then
        echo 'Usage: install.sh [--local]' >&2
        exit 1
    fi

    cat <<'BANNER'
     _        _
    / \   ___| |_ _ __ __ _
   / _ \ / __| __| '__/ _` |
  / ___ \\__ \ |_| | | (_| |
 /_/   \_\___/\__|_|  \__,_|

 GitHub: https://github.com/tvxy/astra
 Server workspace for terminals, files, Homebrew, and agents.
BANNER

    show_step() {
        step_name=$2
        printf '\n[%s/7] %s\n' "$1" "$step_name"
    }

    show_step 1 'Check root privileges'
    echo 'Root privileges confirmed (UID 0).'
    exec 9>/run/lock/astra-install.lock
    flock -n 9 || { echo 'Another Astra installation is running.' >&2; exit 1; }

    show_step 2 'Choose the Linux account'
    install_dir=/opt/astra
    data="$install_dir/data"
    binary="$install_dir/astra"
    environment=/etc/astra/environment
    unit=/etc/systemd/system/astra.service
    service_user=$(systemctl show astra.service -p User --value)
    run_user=${ASTRA_USER:-$service_user}
    valid_run_user() {
        [[ "$run_user" =~ ^[a-z_][a-z0-9_-]*$ && "$run_user" != root ]]
    }
    if [[ -n "$service_user" && "$run_user" != "$service_user" ]]; then
        echo "The installed Astra service uses $service_user. Keep that user when upgrading." >&2
        exit 1
    fi
    if [[ -z "$run_user" ]]; then
        printf '%s\n' 'Astra uses this Linux account to run the service and terminal.' 'The web interface uses a separate password, which you will set later.'
        while true; do
            prompt -rp 'Linux username [astra] (press Enter for the default): ' run_user
            run_user=${run_user:-astra}
            if valid_run_user; then
                break
            fi
            echo 'Enter a valid non-root Linux username.' >&2
        done
    fi
    if ! valid_run_user; then
        echo 'Choose a valid non-root runtime user.' >&2
        exit 1
    fi
    if [[ -z "$service_user" && -f "$data/astra.db" && "$(stat -c %U "$data")" != "$run_user" ]]; then
        echo 'Choose the Linux user that owns the existing Astra data directory.' >&2
        exit 1
    fi
    printf 'Linux account: %s\n' "$run_user"

    installed_listen=''
    if [[ -r "$environment" ]]; then
        installed_listen=$(sed -n 's/^ASTRA_LISTEN=//p' "$environment" | tail -n 1)
    fi
    listen=${installed_listen:-0.0.0.0:65535}
    if [[ -n "${ASTRA_PORT:-}" ]]; then
        listen="${listen%:*}:$ASTRA_PORT"
    fi
    port=${listen##*:}
    host=${listen%:*}
    if [[ "$listen" != *:* || ! "$host" =~ ^([a-zA-Z0-9.-]*|\[[a-fA-F0-9:]+\])$ || ! "$port" =~ ^[0-9]{1,5}$ ]]; then
        echo 'Set a valid ASTRA_LISTEN address and web port.' >&2
        exit 1
    fi
    port=$((10#$port))
    if ((port < 1 || port > 65535)); then
        echo 'The web port must be between 1 and 65535.' >&2
        exit 1
    fi
    listen="$host:$port"
    case "$host" in
        ''|0.0.0.0) health_host=127.0.0.1 ;;
        '[::]') health_host='[::1]' ;;
        *) health_host=$host ;;
    esac
    was_active=false
    if systemctl is-active --quiet astra.service; then
        was_active=true
    fi
    if [[ "$was_active" == false || "${installed_listen##*:}" != "$port" ]]; then
        if ss -ltnH "sport = :$port" | grep -q .; then
            echo "Port $port is already in use." >&2
            exit 1
        fi
    fi

    generate_password() {
        local candidate
        while true; do
            candidate=$(head -c 24 /dev/urandom | base64 | LC_ALL=C tr -dc 'A-Za-z0-9')
            candidate=${candidate:0:16}
            if [[ ${#candidate} -eq 16 && "$candidate" == *[A-Z]* && "$candidate" == *[a-z]* && "$candidate" == *[0-9]* ]]; then
                printf '%s\n' "$candidate"
                return
            fi
        done
    }

    run_astra() (
        cd -- "$run_home" || exit 1
        if [[ ${1:-} == --stdin ]]; then
            shift
        else
            exec </dev/null
        fi
        runuser -u "$run_user" -- env HOME="$run_home" "$@" 9>&-
    )

    work=$(mktemp -d)
    backup=''
    data_stage=''
    changed=false
    stopped=false
    installed=false
    generated_user_password=''
    generated_web_password=''
    web_password_saved=false
    cleanup() {
        local status=$?
        set +e
        if ((status != 0)); then
            printf '\nInstallation stopped: %s\n' "$step_name" >&2
        fi
        if ((status != 0)) && [[ "$installed" == false ]]; then
            if [[ "$changed" == true ]]; then
                systemctl stop astra.service
                if [[ ! -f "$backup/astra.service" ]]; then
                    systemctl disable astra.service 2>/dev/null
                fi
                local path
                for path in "$binary" "$environment" "$unit"; do
                    if [[ -f "$backup/${path##*/}" ]]; then
                        cp -p -- "$backup/${path##*/}" "$path"
                    else
                        rm -f -- "$path"
                    fi
                done
                if [[ -f "$backup/astra.db" ]]; then
                    run_astra rm -f -- "$data/astra.db-wal" "$data/astra.db-shm"
                    run_astra --stdin tee "$data/astra.db" < "$backup/astra.db" >/dev/null
                    run_astra chmod 600 "$data/astra.db"
                fi
                systemctl daemon-reload
                echo "Installation failed. Previous files are available in $backup." >&2
            fi
            if [[ "$stopped" == true && "$was_active" == true ]]; then
                systemctl start astra.service
            fi
        fi
        if [[ -n "$data_stage" ]]; then
            run_astra rm -rf -- "$data_stage"
        fi
        if ((status != 0)) && [[ -n "$generated_user_password" ]]; then
            printf 'On retry, select %s and choose to set a new Linux password. You can also reset it with sudo passwd %s.\n' "$run_user" "$run_user" >&2
        fi
        if ((status != 0)) && [[ "$web_password_saved" == true && -n "$generated_web_password" ]] &&
            [[ "$installed" == true || ! -f "$backup/astra.db" ]]; then
            printf 'The generated web panel password was saved: %s\n' "$generated_web_password" >&2
        fi
        rm -rf -- "$work"
        exit "$status"
    }
    trap cleanup EXIT

    show_step 3 'Install Ubuntu dependencies'
    if ! { apt-get update && apt-get install -y ca-certificates curl xz-utils ufw sudo sqlite3 jq iproute2 build-essential procps file git; } </dev/null > "$work/apt.log" 2>&1; then
        tail -n 40 "$work/apt.log" >&2
        exit 1
    fi

    show_step 4 'Get and verify Astra'
    if [[ ${1:-} == --local ]]; then
        install -m755 build/astra "$work/astra"
        printf 'Local build: %s\n' "$arch"
    else
        repository=https://github.com/tvxy/astra
        version=${ASTRA_VERSION:-}
        if [[ -z "$version" ]]; then
            if ! tag=$(curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --max-time 30 \
                https://api.github.com/repos/tvxy/astra/releases/latest | jq -er '.tag_name | strings'); then
                echo "Unable to find a published Astra release at $repository/releases." >&2
                exit 1
            fi
            version=${tag#v}
        else
            version=${version#v}
            tag="v$version"
        fi
        if [[ ! "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
            echo 'Astra release version must be in vMAJOR.MINOR.PATCH format.' >&2
            exit 1
        fi
        archive="astra_${version}_linux_${arch}.tar.gz"
        printf 'Release: %s (%s)\n' "$tag" "$arch"
        base="$repository/releases/download/$tag"
        curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --max-time 180 "$base/$archive" -o "$work/$archive"
        curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --max-time 30 "$base/checksums.txt" -o "$work/checksums.txt"
        checksum=$(awk -v archive="$archive" '$2 == archive || $2 == "./" archive { print $1 }' "$work/checksums.txt")
        if [[ ! "$checksum" =~ ^[a-fA-F0-9]{64}$ ]]; then
            echo "Missing or invalid SHA-256 checksum for $archive." >&2
            exit 1
        fi
        (cd "$work" && printf '%s  %s\n' "$checksum" "$archive" | sha256sum --check --strict)
        if [[ "$(tar -tzf "$work/$archive")" != astra ]]; then
            echo "The release archive must contain exactly one astra binary." >&2
            exit 1
        fi
        tar -xOzf "$work/$archive" -- astra > "$work/astra"
    fi
    test -s "$work/astra"

    show_step 5 'Set up the Linux account and Homebrew'
    new_user=false
    set_linux_password=false
    if id "$run_user" >/dev/null 2>&1; then
        if [[ $(id -u "$run_user") -eq 0 ]]; then
            echo 'The runtime user must not have UID 0.' >&2
            exit 1
        fi
        if [[ -z "$service_user" && ! -f "$data/astra.db" ]] &&
            grep -Fxq -- "$run_user ALL=(ALL:ALL) PASSWD: ALL" /etc/sudoers.d/zz-astra-user 2>/dev/null; then
            prompt -rp "A previous install did not finish. Reset the Linux password for $run_user? [y/N]: " reset_password
            if [[ "$reset_password" == [yY] || "$reset_password" == [yY][eE][sS] ]]; then
                set_linux_password=true
            fi
        fi
    else
        new_user=true
        set_linux_password=true
    fi
    if [[ "$set_linux_password" == true ]]; then
        prompt -rsp "Linux password for $run_user (press Enter to generate a 16-character password): " linux_password
        printf '\n'
        if [[ -z "$linux_password" ]]; then
            linux_password=$(generate_password)
            generated_user_password=$linux_password
        else
            prompt -rsp 'Repeat the Linux password: ' repeat_linux_password
            printf '\n'
            if [[ "$linux_password" != "$repeat_linux_password" ]]; then
                echo 'Linux passwords do not match.' >&2
                exit 1
            fi
            unset repeat_linux_password
        fi
        if [[ "$new_user" == true ]]; then
            adduser --disabled-password --gecos '' "$run_user"
        fi
        printf '%s:%s\n' "$run_user" "$linux_password" | chpasswd
        unset linux_password
    fi
    if [[ "$new_user" == true ]]; then
        usermod -aG root,sudo "$run_user"
        printf '%s ALL=(ALL:ALL) PASSWD: ALL\n' "$run_user" > /etc/sudoers.d/zz-astra-user
        chmod 440 /etc/sudoers.d/zz-astra-user
        visudo -cf /etc/sudoers.d/zz-astra-user
    fi
    run_home=$(getent passwd "$run_user" | cut -d: -f6)
    if [[ -z "$run_home" || "$run_home" != /* || "$run_home" == / || ! -d "$run_home" ]]; then
        echo 'The runtime user must have an existing, absolute home directory.' >&2
        exit 1
    fi

    brew_parent=/home/linuxbrew
    brew_prefix="$brew_parent/.linuxbrew"
    brew_bin="$brew_prefix/bin/brew"
    if [[ ! -x "$brew_bin" ]]; then
        if [[ -L "$brew_parent" || -L "$brew_prefix" ]]; then
            echo 'The Homebrew install path must use real directories.' >&2
            exit 1
        fi
        if [[ ! -d "$brew_parent" ]]; then
            install -d -o root -g root -m755 "$brew_parent"
        fi
        if [[ ! -d "$brew_prefix" ]]; then
            install -d -o "$run_user" -g "$(id -gn "$run_user")" -m755 "$brew_prefix"
        fi
        if ! run_astra test -w "$brew_prefix" || ! run_astra test -x "$brew_prefix"; then
            printf '%s must be writable and searchable by %s to install Homebrew.\n' "$brew_prefix" "$run_user" >&2
            exit 1
        fi
        echo 'Installing Homebrew.'
        curl -fL --proto '=https' --tlsv1.2 https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh -o "$work/brew-install"
        run_astra --stdin env NONINTERACTIVE=1 HOMEBREW_NO_SUDO=1 /bin/bash -s < "$work/brew-install"
    fi
    if [[ ! -x "$brew_bin" ]]; then
        echo 'Homebrew was not found after installation.' >&2
        exit 1
    fi
    install -d -o root -g root -m755 /opt/astra
    install -d -o "$run_user" -g "$(id -gn "$run_user")" -m700 "$data"
    run_astra env PATH="$brew_prefix/bin:$brew_prefix/sbin:/usr/bin:/bin" NONINTERACTIVE=1 HOMEBREW_NO_SUDO=1 \
        "$brew_bin" install --formula tmux bun
    run_astra "$brew_prefix/bin/tmux" -V
    run_astra "$brew_prefix/bin/bun" --version

    show_step 6 'Configure and start Astra'
    install -d -o root -g root -m755 /etc/astra
    install -d -o root -g root -m700 "$install_dir/previous"
    backup=$(mktemp -d "$install_dir/previous/upgrade.XXXXXX")
    for path in "$binary" "$environment" "$unit"; do
        if [[ -f "$path" ]]; then cp -p -- "$path" "$backup/"; fi
    done
    if [[ "$was_active" == true ]]; then
        systemctl stop astra.service
        stopped=true
    fi

    password_configured=''
    unset password
    if run_astra test -f "$data/astra.db"; then
        data_stage=$(run_astra mktemp -d "$data/.upgrade.XXXXXX")
        run_astra sqlite3 -readonly "$data/astra.db" ".backup '$data_stage/astra.db'"
        run_astra cat "$data_stage/astra.db" > "$backup/astra.db"
        password_configured=$(run_astra sqlite3 -readonly "$data/astra.db" "SELECT 1 FROM settings WHERE key='password' AND length(value)>0")
    fi
    if [[ -z "$password_configured" ]]; then
        while true; do
            prompt -rsp 'Web panel password (12-72 bytes, or press Enter to generate): ' password
            printf '\n'
            if [[ -z "$password" ]]; then
                password=$(generate_password)
                generated_web_password=$password
                break
            fi
            password_bytes=$(printf '%s' "$password" | wc -c)
            if ((password_bytes < 12 || password_bytes > 72)); then
                echo 'The web login password must be 12-72 bytes.' >&2
                continue
            fi
            prompt -rsp 'Repeat the web login password: ' repeat
            printf '\n'
            if [[ "$password" == "$repeat" ]]; then
                break
            fi
            echo 'Passwords do not match. Please try again.' >&2
        done
        unset repeat
    fi

    if [[ -f "$environment" ]]; then
        sed '/^ASTRA_LISTEN=/d' "$environment" > "$work/environment"
    else
        : > "$work/environment"
    fi
    printf 'ASTRA_LISTEN=%s\n' "$listen" >> "$work/environment"
    cat > "$work/astra.service" <<UNIT
[Unit]
Description=Astra server workspace
After=network.target

[Service]
User=$run_user
WorkingDirectory=/opt/astra
Environment=PATH=$brew_prefix/bin:$brew_prefix/sbin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin
EnvironmentFile=/etc/astra/environment
ExecStart=/opt/astra/astra --listen \${ASTRA_LISTEN} --data /opt/astra/data
Restart=on-failure
RestartSec=3
UMask=0077
$(if ((port < 1024)); then printf '%s' 'AmbientCapabilities=CAP_NET_BIND_SERVICE'; fi)

[Install]
WantedBy=multi-user.target
UNIT

    changed=true
    install -o root -g root -m755 "$work/astra" "$binary"
    install -o root -g root -m644 "$work/environment" "$environment"
    install -o root -g root -m644 "$work/astra.service" "$unit"
    if [[ -z "$password_configured" ]]; then
        printf '%s\n' "$password" | run_astra --stdin "$binary" --data "$data" --set-password-stdin
        web_password_saved=true
        unset password
    fi
    systemctl daemon-reload
    systemctl start astra.service
    show_step 7 'Verify the service'
    healthy=false
    for attempt in {1..15}; do
        if systemctl is-active --quiet astra.service && {
            curl --noproxy '*' -fsS --max-time 2 "http://$health_host:$port/api/auth" |
                jq -e '.configured == true' >/dev/null
        } 2>"$work/health-check.log"; then
            healthy=true
            break
        fi
        sleep 1
    done
    if [[ "$healthy" != true ]]; then
        if [[ -s "$work/health-check.log" ]]; then
            cat "$work/health-check.log" >&2
        fi
        echo 'Astra did not pass its local health check. See journalctl -u astra for details.' >&2
        exit 1
    fi
    systemctl enable astra.service
    installed=true

    if ufw status | grep -E '^Status: active' >/dev/null; then
        ssh_ports=$(/usr/sbin/sshd -T 2>/dev/null | awk '$1 == "port" {print $2}' || true)
        if [[ -n "${SSH_CONNECTION:-}" ]]; then
            connection_port=$(printf '%s\n' "$SSH_CONNECTION" | awk '{print $4}')
            ssh_ports=$(printf '%s\n%s\n' "$ssh_ports" "$connection_port")
        fi
        while IFS= read -r ssh_port; do
            if [[ "$ssh_port" =~ ^[0-9]{1,5}$ ]] && ((10#$ssh_port >= 1 && 10#$ssh_port <= 65535)); then
                ufw allow "$ssh_port/tcp"
            fi
        done < <(printf '%s\n' "$ssh_ports" | sort -u)
        ufw allow "$port/tcp"
        echo 'Existing firewall rules were preserved; required TCP ports were allowed.'
    else
        echo 'UFW is inactive. Its activation state and existing rules were left unchanged.'
    fi

    login_host=$health_host
    case "$host" in
        ''|0.0.0.0|'[::]')
            login_address=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i=1; i<NF; i++) if ($i == "src") {print $(i+1); exit}}' || true)
            if [[ -z "$login_address" ]]; then
                login_address=$(ip -o -4 addr show scope global | awk 'NR == 1 {split($4, address, "/"); print address[1]}' || true)
            fi
            if [[ -n "$login_address" ]]; then
                login_host=$login_address
            fi
            ;;
    esac
    printf '\nAstra installed successfully\n'
    printf '\nWeb panel\n  Address: http://%s:%s/\n' "$login_host" "$port"
    if [[ -n "$generated_web_password" ]]; then
        printf '  Generated password: %s\n' "$generated_web_password"
        unset generated_web_password
    elif [[ -n "$password_configured" ]]; then
        printf '  Password: Existing web password unchanged.\n'
    else
        printf '  Password: Use the web password you set.\n'
    fi
    printf '\nLinux account\n  Username: %s\n' "$run_user"
    if [[ -n "$generated_user_password" ]]; then
        printf '  Generated password: %s\n' "$generated_user_password"
        unset generated_user_password
    elif [[ "$set_linux_password" == true ]]; then
        printf '  Password: Use the Linux password you set.\n'
    else
        printf '  Password: Existing Linux password unchanged.\n'
    fi
    printf '\nData directory: %s\n' "$data"
}

if [[ "$streamed_install" == true ]]; then
    install_astra "$@" </dev/null
else
    install_astra "$@"
fi
