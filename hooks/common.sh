#!/bin/bash
# OpenClaw Juju Charm - Common Functions

set -e

# Logging functions
log_info() {
    juju-log -l INFO "$1"
    echo "[INFO] $1" >&2
}

log_error() {
    juju-log -l ERROR "$1"
    echo "[ERROR] $1" >&2
}

log_debug() {
    juju-log -l DEBUG "$1"
    echo "[DEBUG] $1" >&2
}

log_warn() {
    juju-log -l WARNING "$1"
    echo "[WARN] $1" >&2
}

# Run systemctl --user command as ubuntu with proper environment
run_systemctl_user() {
    systemctl --user --machine=ubuntu@ "$@"
}

# Check if charm should manage OpenClaw configuration
# Returns: "true" if charm manages config (manual=false), "false" if user manages (manual=true)
should_manage_config() {
    local manual_mode
    local manual_raw
    manual_raw="$(config-get manual)"
    manual_mode="$(echo "$manual_raw" | tr '[:upper:]' '[:lower:]')"
    
    log_debug "manual config check: raw='$manual_raw' normalized='$manual_mode'"
    
    if [ "$manual_mode" = "true" ]; then
        log_debug "Manual mode enabled - charm will not manage configuration"
        echo "false"
    else
        log_debug "Automatic mode - charm manages configuration"
        echo "true"
    fi
}

# Check if this unit is the leader
is_leader() {
    local result
    result=$(is-leader 2>/dev/null || echo "False")
    log_debug "is-leader output: $result"
    
    if [ "$result" = "True" ]; then
        echo "true"
    else
        echo "false"
    fi
}

# Get the role of this unit (gateway or node)
get_unit_role() {
    local leader_status
    leader_status="$(is_leader)"
    log_debug "Leader status: $leader_status"
    
    if [ "$leader_status" = "true" ]; then
        log_debug "Unit role: gateway"
        echo "gateway"
    else
        log_debug "Unit role: node"
        echo "node"
    fi
}

# Get the IP address for this unit's gateway endpoint.
# Uses network-get for accurate binding address (respects Juju spaces),
# falls back to unit-get public-address (shown in juju status),
# then unit-get private-address as last resort.
get_unit_ip() {
    local ip
    ip=$(network-get gateway --bind-address 2>/dev/null)
    # Prefer public-address if network-get returns the same stale value as private-address
    local public_addr private_addr
    public_addr=$(unit-get public-address 2>/dev/null || echo "")
    private_addr=$(unit-get private-address 2>/dev/null || echo "")
    if [ -z "$ip" ] || [ "$ip" = "$private_addr" ]; then
        ip="${public_addr:-$private_addr}"
    fi
    echo "$ip"
}

# Get Gateway connection info from peer relation
# Returns: gateway_unit gateway_host gateway_port gateway_token (space-separated)
# Usage: read -r gateway_unit gateway_host gateway_port gateway_token <<< "$(get_gateway_info)"
get_gateway_info() {
    local gateway_unit="" gateway_host="" gateway_port="" gateway_token="" relation_id
    
    # Get the peer relation ID
    relation_id=$(relation-ids openclaw-cluster 2>/dev/null | head -1)
    if [ -z "$relation_id" ]; then
        log_debug "No peer relation found"
        echo "   "
        return 1
    fi
    
    # Find the leader unit in the relation (unit that has gateway-host set)
    for unit in $(relation-list -r "$relation_id" 2>/dev/null); do
        local test_host
        test_host="$(relation-get -r "$relation_id" gateway-host "$unit" 2>/dev/null || echo '')"
        if [ -n "$test_host" ]; then
            gateway_unit="$unit"
            gateway_host="$test_host"
            gateway_port="$(relation-get -r "$relation_id" gateway-port "$unit" 2>/dev/null || echo '')"
            gateway_token="$(relation-get -r "$relation_id" gateway-token "$unit" 2>/dev/null || echo '')"
            log_debug "Found Gateway: $unit at ${gateway_host}:${gateway_port}"
            break
        fi
    done
    
    echo "$gateway_unit $gateway_host $gateway_port $gateway_token"
}

# Check if deployment has multiple units
# Returns: 0 (true) if multiple units exist, 1 (false) otherwise
is_multi_unit() {
    local relation_id unit_count
    relation_id=$(relation-ids openclaw-cluster 2>/dev/null | head -1)
    
    if [ -z "$relation_id" ]; then
        # No peer relation = single unit
        return 1
    fi
    
    # Count units in relation (including self)
    unit_count=$(relation-list -r "$relation_id" 2>/dev/null | wc -l)
    # Add 1 for current unit
    unit_count=$((unit_count + 1))
    
    if [ "$unit_count" -gt 1 ]; then
        log_debug "Multi-unit deployment detected: $unit_count units"
        return 0
    else
        log_debug "Single-unit deployment"
        return 1
    fi
}

# Validate gateway-bind setting for multi-unit deployments
# Returns: 0 if valid, 1 if invalid with warning message
validate_gateway_bind() {
    local bind
    bind="$(config-get gateway-bind)"
    
    if ! is_multi_unit; then
        # Single unit - any bind mode is fine
        return 0
    fi
    
    # Multi-unit deployment - check bind mode
    if [ "$bind" = "loopback" ]; then
        log_warn "Multi-unit deployment detected with gateway-bind=loopback - Nodes cannot connect!"
        log_warn "Recommendation: Set gateway-bind=lan for multi-unit deployments"
        return 1
    fi
    
    return 0
}

# Install Node.js using NodeSource repository
install_nodejs() {
    local node_version
    node_version="$(config-get node-version)"
    
    log_info "Installing Node.js version $node_version via nvm for ubuntu user"
    
    # Check if nvm is already installed
    local nvm_dir="/home/ubuntu/.nvm"
    if [ -d "$nvm_dir" ]; then
        log_info "nvm already installed at $nvm_dir"
    else
        # Install nvm as ubuntu user
        log_info "Installing nvm for ubuntu user"
        sudo -u ubuntu bash -l -c 'curl -o- https://raw.githubusercontent.com/nvm-sh/nvm/v0.40.1/install.sh | bash'
        
        if [ ! -d "$nvm_dir" ]; then
            log_error "nvm installation failed - directory not found"
            exit 1
        fi
        
        chown -R ubuntu:ubuntu "$nvm_dir"
        log_info "nvm installed successfully"
    fi
    
    # Install Node.js using nvm
    log_info "Installing Node.js v${node_version} via nvm"
    sudo -u ubuntu bash -l -c "
        export NVM_DIR=\"$nvm_dir\"
        [ -s \"\$NVM_DIR/nvm.sh\" ] && . \"\$NVM_DIR/nvm.sh\"
        nvm install ${node_version}
        nvm alias default ${node_version}
        nvm use default
    " >&2
    
    # Verify installation
    local installed_version
    installed_version=$(sudo -u ubuntu bash -l -c "
        export NVM_DIR=\"$nvm_dir\"
        [ -s \"\$NVM_DIR/nvm.sh\" ] && . \"\$NVM_DIR/nvm.sh\"
        node --version
    ")
    
    if [ -z "$installed_version" ]; then
        log_error "Node.js installation failed - command not found"
        exit 1
    fi
    
    log_info "Node.js installed via nvm: $installed_version"
}

# Upgrade Node.js to the latest patch of the configured major version via nvm.
# After upgrading, the nvm default alias is updated to the new version.
# NOTE: callers are responsible for reinstalling global npm packages (e.g. openclaw)
# in the new version, since nvm globals are per-node-version.
upgrade_nodejs() {
    local node_version nvm_dir
    node_version="$(config-get node-version)"
    nvm_dir="/home/ubuntu/.nvm"

    if [ ! -d "$nvm_dir" ]; then
        log_error "nvm directory not found at $nvm_dir - cannot upgrade Node.js"
        return 1
    fi

    log_info "Upgrading Node.js to latest v${node_version}.x via nvm"

    local before_version after_version latest_patch
    before_version="$(sudo -u ubuntu bash -l -c "
        export NVM_DIR=\"$nvm_dir\"
        [ -s \"\$NVM_DIR/nvm.sh\" ] && . \"\$NVM_DIR/nvm.sh\"
        node --version 2>/dev/null || echo unknown
    " 2>/dev/null | tail -1)"

    # Resolve the latest remote patch explicitly — nvm install <major> may
    # short-circuit to the already-installed version instead of fetching the
    # newest patch from the remote index.
    latest_patch="$(sudo -u ubuntu bash -l -c "
        export NVM_DIR=\"$nvm_dir\"
        [ -s \"\$NVM_DIR/nvm.sh\" ] && . \"\$NVM_DIR/nvm.sh\"
        nvm ls-remote ${node_version} 2>/dev/null \
            | grep -oE 'v[0-9]+\.[0-9]+\.[0-9]+' \
            | sort -V | tail -1
    " 2>/dev/null | tail -1)"

    if [ -z "$latest_patch" ]; then
        log_error "Could not resolve latest remote Node.js v${node_version}.x — falling back to 'nvm install ${node_version}'"
        latest_patch="${node_version}"
    else
        log_info "Latest remote Node.js v${node_version}.x is ${latest_patch}"
    fi

    if [ "$before_version" = "$latest_patch" ]; then
        log_info "Node.js is already at latest v${node_version}.x (${before_version})"
        update_node_current_and_services "$before_version"
        echo "$before_version"
        return 0
    fi

    sudo -u ubuntu bash -l -c "
        set -e
        export NVM_DIR=\"$nvm_dir\"
        [ -s \"\$NVM_DIR/nvm.sh\" ] && . \"\$NVM_DIR/nvm.sh\"
        nvm install ${latest_patch}
    " >&2

    # Stop running OpenClaw services before switching default / uninstalling the old
    # Node.js version so files are never removed out from under a running process.
    stop_active_openclaw_services

    sudo -u ubuntu bash -l -c "
        set -e
        export NVM_DIR=\"$nvm_dir\"
        [ -s \"\$NVM_DIR/nvm.sh\" ] && . \"\$NVM_DIR/nvm.sh\"
        nvm alias default ${node_version}
        nvm use default
    " >&2

    after_version="$(sudo -u ubuntu bash -l -c "
        export NVM_DIR=\"$nvm_dir\"
        [ -s \"\$NVM_DIR/nvm.sh\" ] && . \"\$NVM_DIR/nvm.sh\"
        node --version 2>/dev/null || echo unknown
    " 2>/dev/null | tail -1)"

    if [ "$after_version" != "$latest_patch" ]; then
        log_error "Node.js upgrade verification failed: expected $latest_patch but got $after_version"
        return 1
    fi

    # Remove all installed versions of the same major that are not the active one
    sudo -u ubuntu bash -l -c "
        export NVM_DIR=\"$nvm_dir\"
        [ -s \"\$NVM_DIR/nvm.sh\" ] && . \"\$NVM_DIR/nvm.sh\"
        nvm ls --no-colors 2>/dev/null \
            | grep -oE 'v${node_version}[0-9.]*' \
            | grep -v '${after_version}' \
            | while read -r old; do
                echo \"Uninstalling old Node.js \$old\" >&2
                nvm uninstall \"\$old\" >&2 || true
              done
    " || log_warn "Failed during cleanup of old Node.js v${node_version}.x versions — continuing"

    update_node_current_and_services "$after_version"
    log_info "Node.js upgraded: $before_version -> $after_version"
    echo "$after_version"
}

# Install Bun runtime
install_bun() {
    log_info "Installing Bun runtime"
    
    # Check if Bun is already installed
    if command -v bun >/dev/null 2>&1; then
        local current_version
        current_version=$(bun --version)
        log_info "Bun already installed: v$current_version"
        return 0
    fi
    
    # Install Bun to /home/ubuntu/.bun as ubuntu user
    export BUN_INSTALL="/home/ubuntu/.bun"
    mkdir -p "$BUN_INSTALL"
    chown -R ubuntu:ubuntu "$BUN_INSTALL"
    
    sudo -u ubuntu bash -l -c "curl -fsSL https://bun.sh/install | bash"
    
    if [ ! -f "$BUN_INSTALL/bin/bun" ]; then
        log_error "Bun installation failed - binary not found"
        exit 1
    fi
    
    # Make bun accessible system-wide
    ln -sf "$BUN_INSTALL/bin/bun" /usr/local/bin/bun
    
    # Verify installation
    if ! command -v bun >/dev/null 2>&1; then
        log_error "Bun installation failed - command not available"
        exit 1
    fi
    
    local installed_version
    installed_version=$(bun --version)
    log_info "Bun installed: v$installed_version"
}

# Install browser for browser automation
# Supports: chrome, chromium, firefox
install_browser() {
    local browser="$1"
    
    log_info "Checking if $browser needs to be installed"
    
    case "$browser" in
        chrome)
            if command -v google-chrome >/dev/null 2>&1; then
                local chrome_version
                chrome_version=$(google-chrome --version 2>/dev/null || echo "unknown")
                log_info "Chrome already installed: $chrome_version"
                return 0
            fi
            
            log_info "Installing Google Chrome for browser automation"
            
            wget -q -O - https://dl.google.com/linux/linux_signing_key.pub | apt-key add -
            echo "deb [arch=amd64] http://dl.google.com/linux/chrome/deb/ stable main" > /etc/apt/sources.list.d/google-chrome.list
            
            apt-get update
            apt-get install -y google-chrome-stable
            
            if ! command -v google-chrome >/dev/null 2>&1; then
                log_error "Chrome installation failed - command not found"
                return 1
            fi
            
            local chrome_version
            chrome_version=$(google-chrome --version)
            log_info "Chrome installed successfully: $chrome_version"
            
            # Disable AppArmor for Chrome (required for browser automation in containers)
            log_info "Disabling AppArmor for Chrome to enable browser automation"
            if [ -f /etc/apparmor.d/chrome ]; then
                if [ ! -d /etc/apparmor.d/disable ]; then
                    mkdir -p /etc/apparmor.d/disable
                fi
                ln -sf /etc/apparmor.d/chrome /etc/apparmor.d/disable/ 2>/dev/null || true
                apparmor_parser -R /etc/apparmor.d/chrome 2>/dev/null || true
                log_info "AppArmor disabled for Chrome"
            else
                log_debug "AppArmor profile for Chrome not found - skipping"
            fi
            
            return 0
            ;;
            
        chromium)
            if command -v chromium-browser >/dev/null 2>&1 || command -v chromium >/dev/null 2>&1; then
                local chromium_version
                chromium_version=$(chromium-browser --version 2>/dev/null || chromium --version 2>/dev/null || echo "unknown")
                log_info "Chromium already installed: $chromium_version"
                return 0
            fi
            
            log_info "Installing Chromium for browser automation"
            
            apt-get update
            apt-get install -y chromium-browser
            
            if ! command -v chromium-browser >/dev/null 2>&1 && ! command -v chromium >/dev/null 2>&1; then
                log_error "Chromium installation failed - command not found"
                return 1
            fi
            
            local chromium_version
            chromium_version=$(chromium-browser --version 2>/dev/null || chromium --version 2>/dev/null)
            log_info "Chromium installed successfully: $chromium_version"
            return 0
            ;;
            
        firefox)
            if command -v firefox >/dev/null 2>&1; then
                local firefox_version
                firefox_version=$(firefox --version 2>/dev/null || echo "unknown")
                log_info "Firefox already installed: $firefox_version"
                return 0
            fi
            
            log_info "Installing Firefox for browser automation"
            
            apt-get update
            apt-get install -y firefox
            
            if ! command -v firefox >/dev/null 2>&1; then
                log_error "Firefox installation failed - command not found"
                return 1
            fi
            
            local firefox_version
            firefox_version=$(firefox --version)
            log_info "Firefox installed successfully: $firefox_version"
            return 0
            ;;
            
        *)
            log_error "Unsupported browser: $browser (supported: chrome, chromium, firefox)"
            return 1
            ;;
    esac
}

install_tailscale() {
    if command -v tailscale >/dev/null 2>&1; then
        log_info "Tailscale already installed"
        return 0
    fi
    log_info "Installing Tailscale"
    curl -fsSL https://tailscale.com/install.sh | sh
}

install_homebrew() {
    local brew_prefix=""
    if [ -f /home/linuxbrew/.linuxbrew/bin/brew ]; then
        brew_prefix="/home/linuxbrew/.linuxbrew"
    elif [ -f /home/ubuntu/.linuxbrew/bin/brew ]; then
        brew_prefix="/home/ubuntu/.linuxbrew"
    elif command -v brew >/dev/null 2>&1; then
        brew_prefix="$(brew --prefix 2>/dev/null || true)"
    fi

    if [ -n "$brew_prefix" ]; then
        log_info "Homebrew already installed at $brew_prefix"
        # Ensure .profile has shellenv so brew is available in login shells.
        # Ubuntu's ~/.bashrc exits early for non-interactive shells (case $- check), so login-shell
        # commands like 'sudo -u ubuntu bash -l -c "brew ..."' won't see brew unless we also
        # configure .profile (which bash reads for login shells).
        if ! grep -q "brew shellenv" /home/ubuntu/.profile 2>/dev/null; then
            # shellcheck disable=SC2016
            echo "eval \"\$(${brew_prefix}/bin/brew shellenv)\"" >> /home/ubuntu/.profile
            chown ubuntu:ubuntu /home/ubuntu/.profile
        fi
        return 0
    fi

    log_info "Installing Homebrew"
    
    apt-get update
    apt-get install -y build-essential curl git
    
    # Needs to be non-interactive and run as a non-root user (ubuntu)
    # Use sudo (not su) to avoid TTY/PAM failures in Juju hook context
    # shellcheck disable=SC2016
    sudo -u ubuntu bash -l -c "NONINTERACTIVE=1 /bin/bash -c \"\$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)\""

    if [ -f /home/linuxbrew/.linuxbrew/bin/brew ]; then
        brew_prefix="/home/linuxbrew/.linuxbrew"
    elif [ -f /home/ubuntu/.linuxbrew/bin/brew ]; then
        brew_prefix="/home/ubuntu/.linuxbrew"
    else
        log_warn "Homebrew installation completed but brew binary not found at expected paths"
        return 1
    fi

    if ! grep -q "brew shellenv" /home/ubuntu/.bashrc; then
        # shellcheck disable=SC2016
        echo "eval \"\$(${brew_prefix}/bin/brew shellenv)\"" >> /home/ubuntu/.bashrc
        chown ubuntu:ubuntu /home/ubuntu/.bashrc
    fi

    # Add to .profile (for login shells, including non-interactive login shells).
    # Ubuntu's .bashrc contains 'case $- in *i*) ;; *) return;; esac' which causes it to
    # exit immediately for non-interactive shells. When 'sudo -u ubuntu bash -l -c ...' is
    # used (login but non-interactive), bash reads .profile but NOT the rest of .bashrc, so
    # brew's shellenv would never be set. Writing directly to .profile fixes this.
    if ! grep -q "brew shellenv" /home/ubuntu/.profile 2>/dev/null; then
        # shellcheck disable=SC2016
        echo "eval \"\$(${brew_prefix}/bin/brew shellenv)\"" >> /home/ubuntu/.profile
        chown ubuntu:ubuntu /home/ubuntu/.profile
    fi
}

ensure_pkgs_installed() {
    if [ "$(should_manage_config)" = "false" ]; then
        log_info "Manual mode enabled - skipping pkgs installation management"
        return 0
    fi
    
    local install_pkgs
    install_pkgs="$(config-get install-pkgs)"
    
    if [ -z "$install_pkgs" ]; then
        log_debug "install-pkgs is empty - skipping package installations"
        return 0
    fi
    
    log_info "install-pkgs is set to '$install_pkgs' - ensuring packages are installed"
    
    # install_pkgs can be comma separated, like "chrome,tailscale,homebrew"
    IFS=',' read -ra PKGS <<< "$install_pkgs"
    for pkg in "${PKGS[@]}"; do
        # Trim whitespace
        pkg=$(echo "$pkg" | xargs)
        case "$pkg" in
            chrome|chromium|firefox)
                install_browser "$pkg"
                ;;
            tailscale)
                install_tailscale
                ;;
            homebrew|brew)
                install_homebrew
                ;;
            *)
                if [ -n "$pkg" ]; then
                    log_warn "Unknown package in install-pkgs: $pkg"
                fi
                ;;
        esac
    done
}

# Ensure systemd user service directories, drop-in directories, drop-in files,
# and gateway.systemd.env are owned by ubuntu and not group/world-writable.
# Ubuntu's default umask 0002 creates 0775/0664 artifacts, which OpenClaw's
# updater refuses with `SERVICE_DEFINITION_UNKNOWN: [unsafe-permissions]`.
ensure_safe_service_permissions() {
    local dir file
    for dir in /home/ubuntu/.config /home/ubuntu/.config/systemd /home/ubuntu/.config/systemd/user; do
        if [ -d "$dir" ]; then
            chown ubuntu:ubuntu "$dir"
            chmod go-w "$dir"
        fi
    done

    for dir in /home/ubuntu/.config/systemd/user/openclaw-*.service.d; do
        if [ -d "$dir" ]; then
            chown ubuntu:ubuntu "$dir"
            chmod 700 "$dir"
            for file in "$dir"/*.conf; do
                if [ -f "$file" ]; then
                    chown ubuntu:ubuntu "$file"
                    chmod go-w "$file"
                fi
            done
        fi
    done

    if [ -f /home/ubuntu/.openclaw/gateway.systemd.env ]; then
        chown ubuntu:ubuntu /home/ubuntu/.openclaw/gateway.systemd.env
        chmod go-w /home/ubuntu/.openclaw/gateway.systemd.env
    fi
}

# Ensure OpenClaw temp workspace ancestors (~/.cache, ~/.openclaw, ~/.openclaw/tmp)
# are owned by ubuntu and not group/world-writable without a sticky bit.
# Ubuntu's default umask 0002 creates 0775 directories, which OpenClaw >= 2026.11.4
# refuses as unsafe temp ancestors.
ensure_safe_temp_ancestors() {
    local dir
    for dir in /home/ubuntu/.cache /home/ubuntu/.openclaw /home/ubuntu/.openclaw/tmp; do
        mkdir -p "$dir"
        chown ubuntu:ubuntu "$dir"
        chmod go-w "$dir"
    done
    chmod 700 /home/ubuntu/.openclaw /home/ubuntu/.openclaw/tmp
    if [ -d /home/ubuntu/.cache/openclaw ]; then
        chown ubuntu:ubuntu /home/ubuntu/.cache/openclaw
        chmod 700 /home/ubuntu/.cache/openclaw
    fi
    ensure_safe_service_permissions
}

# Ensure environment file exists (required by systemd service)
ensure_environment_file() {
    local env_file="/home/ubuntu/.openclaw/environment"
    local gateway_port gateway_bind
    
    gateway_port="$(config-get gateway-port)"
    gateway_bind="$(config-get gateway-bind)"
    
    # Ensure .openclaw and temp ancestor directories exist with safe permissions
    ensure_safe_temp_ancestors
    
    # Create environment file
    cat > "$env_file" <<EOF
# OpenClaw Environment Variables
NODE_ENV=production
NODE_VERSION=$(config-get node-version)
OPENCLAW_GATEWAY_PORT=${gateway_port}
OPENCLAW_GATEWAY_BIND=${gateway_bind}
EOF
    
    chown ubuntu:ubuntu "$env_file"
    chmod 600 "$env_file"
    log_debug "Environment file created at $env_file"
}

# Update OpenClaw configuration
update_config() {
    # Always ensure environment file exists (required by systemd)
    ensure_environment_file
    
    if [ "$(should_manage_config)" = "false" ]; then
        log_info "Manual mode enabled - skipping OpenClaw configuration generation"
        return 0
    fi
    
    local config_file="/home/ubuntu/.openclaw/openclaw.json"
    local temp_file="${config_file}.tmp"
    local ai_provider ai_model api_key
    local gateway_port gateway_bind log_level dm_scope install_pkgs ai_context_window
    
    ai_provider="$(config-get ai-provider)"
    ai_model="$(config-get ai-model)"
    api_key="$(config-get ai-api-key)"
    gateway_port="$(config-get gateway-port)"
    gateway_bind="$(config-get gateway-bind)"
    log_level="$(config-get log-level)"
    dm_scope="$(config-get dm-scope)"
    
    install_pkgs="$(config-get install-pkgs)"
    ai_context_window="$(config-get ai-context-window)"
    
    log_info "Updating OpenClaw configuration using jq"
    
    # Determine the order of slots
    local order
    order="$(config-get ai-providers-order)"
    
    local -a slots=()
    local -A seen_slots
    if [ -n "$order" ]; then
        # Parse order and handle empty fields (primary slot)
        while IFS= read -r slot; do
            slots+=("$slot")
            local key="$slot"; [ -z "$key" ] && key="primary"
            seen_slots["$key"]=1
        done < <(echo "$order" | tr ',' '\n')
    fi
    # Append missing default slots: "" (primary), 0, 1, 2, 3, 4, 5, 6, 7, 8, 9
    for default_slot in "" 0 1 2 3 4 5 6 7 8 9; do
        local key="$default_slot"; [ -z "$key" ] && key="primary"
        if [ -z "${seen_slots["$key"]}" ]; then
            slots+=("$default_slot")
            seen_slots["$key"]=1
        fi
    done

    # Collect all models in order
    local -a all_full_models=()
    for slot in "${slots[@]}"; do
        local s_provider s_model
        if [ -z "$slot" ]; then
            s_provider="$(config-get ai-provider)"
            s_model="$(config-get ai-model)"
        else
            s_provider="$(config-get "ai${slot}-provider")"
            s_model="$(config-get "ai${slot}-model")"
        fi
        
        if [ -n "$s_provider" ] && [ -n "$s_model" ]; then
            # Handle comma-separated models in slot
            while IFS= read -r m; do
                m=$(echo "$m" | xargs)
                [ -z "$m" ] && continue
                local full_m
                if echo "$m" | grep -q '^[a-z0-9-]*/' && [ "$s_provider" != "openrouter" ]; then
                    full_m="$m"
                else
                    full_m="${s_provider}/${m}"
                fi
                all_full_models+=("$full_m")
            done < <(echo "$s_model" | tr ',' '\n')
        fi
    done
    
    # Deduplicate while preserving order
    local -a unique_models=()
    local -A seen_models
    for m in "${all_full_models[@]}"; do
        if [ -z "${seen_models["$m"]}" ]; then
            unique_models+=("$m")
            seen_models["$m"]=1
        fi
    done

    local global_primary_model=""
    if [ ${#unique_models[@]} -gt 0 ]; then
        global_primary_model="${unique_models[0]}"
        log_info "Global primary model: ${global_primary_model}"
    else
        log_error "No AI models configured"
        global_primary_model="none/none"
    fi

    # Parse primary slot first model (for ai-base-url logic)
    local primary_model=""
    if [ -n "$ai_model" ]; then
        local first_m
        first_m=$(echo "$ai_model" | cut -d',' -f1 | xargs)
        if echo "$first_m" | grep -q '^[a-z0-9-]*/' && [ "$ai_provider" != "openrouter" ]; then
            primary_model="$first_m"
        else
            primary_model="${ai_provider}/${first_m}"
        fi
    fi
    
    local gateway_token
    if [ -f "$config_file" ]; then
        gateway_token=$(jq -r '.gateway.auth.token // empty' "$config_file" 2>/dev/null || echo "")
        if [ -n "$gateway_token" ]; then
            log_info "Preserving existing gateway token"
        fi
        cp "$config_file" "$temp_file"
    else
        echo '{}' > "$temp_file"
    fi
    
    if [ -z "$gateway_token" ]; then
        gateway_token=$(openssl rand -hex 24)
        log_info "Generated new gateway token"
    fi
    
    jq \
        --arg token "$gateway_token" \
        --arg bind "$gateway_bind" \
        --argjson port "$gateway_port" \
        '.gateway.mode = "local"
        | .gateway.auth.mode = "token"
        | .gateway.auth.token = $token
        | .gateway.bind = $bind
        | .gateway.port = $port' \
        "$temp_file" > "${temp_file}.2" && mv "${temp_file}.2" "$temp_file"
    
    local control_ui_origins
    control_ui_origins="$(config-get control-ui-allowed-origins)"
    if [ -n "$control_ui_origins" ]; then
        local origins_json
        origins_json=$(echo "$control_ui_origins" | tr ',' '\n' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' | grep -v '^$' | jq -R . | jq -s .)
        jq --argjson origins "$origins_json" \
           '.gateway.controlUi.allowedOrigins = $origins' \
           "$temp_file" > "${temp_file}.2" && mv "${temp_file}.2" "$temp_file"
    else
        local gateway_ip
        if [ "$gateway_bind" = "loopback" ]; then
            gateway_ip="127.0.0.1"
        else
            gateway_ip=$(get_unit_ip)
        fi
        local default_origin
        default_origin="http://${gateway_ip}:${gateway_port}"
        jq --arg origin "$default_origin" \
           '.gateway.controlUi.allowedOrigins = [$origin]' \
           "$temp_file" > "${temp_file}.2" && mv "${temp_file}.2" "$temp_file"
    fi
    
    jq \
        --arg model "${global_primary_model}" \
        --arg log_level "$log_level" \
        --arg dm_scope "$dm_scope" \
        '.agents.defaults.model.primary = $model
        | .session.dmScope = $dm_scope
        | .logging.level = $log_level' \
        "$temp_file" > "${temp_file}.2" && mv "${temp_file}.2" "$temp_file"
    
    # Update models and fallbacks (these are managed by the charm)
    jq '.agents.defaults.model.fallbacks = [] | .agents.defaults.models = {}' \
        "$temp_file" > "${temp_file}.2" && mv "${temp_file}.2" "$temp_file"
    jq --arg model "${global_primary_model}" \
        '.agents.defaults.models[$model] = {}' \
        "$temp_file" > "${temp_file}.2" && mv "${temp_file}.2" "$temp_file"

    # Check if a browser is in install_pkgs
    local has_browser=false
    if [ -n "$install_pkgs" ]; then
        IFS=',' read -ra PKGS <<< "$install_pkgs"
        for pkg in "${PKGS[@]}"; do
            pkg=$(echo "$pkg" | xargs)
            if [ "$pkg" = "chrome" ] || [ "$pkg" = "chromium" ] || [ "$pkg" = "firefox" ]; then
                has_browser=true
                break
            fi
        done
    fi

    if [ "$has_browser" = true ]; then
        # A root `browser` block only auto-activates the bundled browser plugin
        # under a restrictive plugins.allow allowlist. Explicitly enable the
        # plugin entry too, so `openclaw browser ...` is always available.
        jq '.browser = {enabled: true, headless: true, defaultProfile: "openclaw"}
           | .plugins.entries.browser.enabled = true' \
           "$temp_file" > "${temp_file}.2" && mv "${temp_file}.2" "$temp_file"
    else
        jq 'del(.browser) | del(.plugins.entries.browser)' \
           "$temp_file" > "${temp_file}.2" && mv "${temp_file}.2" "$temp_file"
    fi
    
    # Initialize channels if not exists
    jq 'if .channels == null then .channels = {} else . end' "$temp_file" > "${temp_file}.2" && mv "${temp_file}.2" "$temp_file"
    
    # Add fallback models in order
    for (( i=1; i<${#unique_models[@]}; i++ )); do
        local fallback_model="${unique_models[$i]}"
        log_info "Adding fallback model: ${fallback_model}"
        jq --arg model "${fallback_model}" \
           '.agents.defaults.model.fallbacks += [$model]
           | .agents.defaults.models[$model] = {}' \
           "$temp_file" > "${temp_file}.2" && mv "${temp_file}.2" "$temp_file"
    done
    
    local telegram_bot_token discord_bot_token slack_bot_token slack_app_token
    local line_channel_access_token line_channel_secret
    telegram_bot_token="$(config-get telegram-bot-token)"
    discord_bot_token="$(config-get discord-bot-token)"
    slack_bot_token="$(config-get slack-bot-token)"
    slack_app_token="$(config-get slack-app-token)"
    line_channel_access_token="$(config-get line-channel-access-token)"
    line_channel_secret="$(config-get line-channel-secret)"
    
    if [ -n "$telegram_bot_token" ]; then
        jq --arg token "$telegram_bot_token" \
           '.channels.telegram.botToken = $token' \
           "$temp_file" > "${temp_file}.2" && mv "${temp_file}.2" "$temp_file"
    else
        jq 'del(.channels.telegram.botToken)' \
           "$temp_file" > "${temp_file}.2" && mv "${temp_file}.2" "$temp_file"
    fi
    
    if [ -n "$discord_bot_token" ]; then
        jq --arg token "$discord_bot_token" \
           '.channels.discord.token = $token' \
           "$temp_file" > "${temp_file}.2" && mv "${temp_file}.2" "$temp_file"
    else
        jq 'del(.channels.discord.token)' \
           "$temp_file" > "${temp_file}.2" && mv "${temp_file}.2" "$temp_file"
    fi
    
    if [ -n "$slack_bot_token" ] && [ -n "$slack_app_token" ]; then
        jq --arg bot_token "$slack_bot_token" \
           --arg app_token "$slack_app_token" \
           '.channels.slack.botToken = $bot_token | .channels.slack.appToken = $app_token' \
           "$temp_file" > "${temp_file}.2" && mv "${temp_file}.2" "$temp_file"
    else
        jq 'del(.channels.slack.botToken, .channels.slack.appToken)' \
           "$temp_file" > "${temp_file}.2" && mv "${temp_file}.2" "$temp_file"
    fi
    
    if [ -n "$line_channel_access_token" ] && [ -n "$line_channel_secret" ]; then
        jq --arg access_token "$line_channel_access_token" \
           --arg secret "$line_channel_secret" \
           '.channels.line.dmPolicy = "pairing" | .channels.line.channelAccessToken = $access_token | .channels.line.channelSecret = $secret' \
           "$temp_file" > "${temp_file}.2" && mv "${temp_file}.2" "$temp_file"
    else
        jq 'del(.channels.line.channelAccessToken, .channels.line.channelSecret)' \
           "$temp_file" > "${temp_file}.2" && mv "${temp_file}.2" "$temp_file"
    fi
    
    # Update providers (managed by the charm)
    jq '.models.providers = {}' "$temp_file" > "${temp_file}.2" && mv "${temp_file}.2" "$temp_file"
    
    local base_url
    base_url="$(config-get ai-base-url)"
    
    if [ -n "$base_url" ] && [ -n "$ai_provider" ]; then
        log_info "Adding custom base URL for primary provider ($ai_provider): $base_url"
        if [ -n "$ai_context_window" ] && [ "$ai_context_window" -gt 0 ]; then
            local model_id
            model_id="${primary_model#*/}"
            log_info "Applying ai-context-window=$ai_context_window for model $ai_provider/$model_id"
            jq --arg provider "$ai_provider" \
               --arg baseUrl "$base_url" \
               --arg modelId "$model_id" \
               --argjson ctx "$ai_context_window" \
               '.models.providers[$provider] = {baseUrl: $baseUrl, models: [{id: $modelId, name: $modelId, api: "openai-completions", contextWindow: $ctx}]}' \
               "$temp_file" > "${temp_file}.2" && mv "${temp_file}.2" "$temp_file"
        else
            jq --arg provider "$ai_provider" \
               --arg baseUrl "$base_url" \
               '.models.providers[$provider] = {baseUrl: $baseUrl, models: []}' \
               "$temp_file" > "${temp_file}.2" && mv "${temp_file}.2" "$temp_file"
        fi
    fi
    
    for i in 0 1 2 3 4 5 6 7 8 9; do
        local slot_provider slot_base_url slot_context_window
        slot_provider="$(config-get "ai${i}-provider")"
        slot_base_url="$(config-get "ai${i}-base-url")"
        slot_context_window="$(config-get "ai${i}-context-window")"
        
        if [ -n "$slot_provider" ] && [ -n "$slot_base_url" ]; then
            log_info "Adding custom base URL for slot $i provider ($slot_provider): $slot_base_url"
            if [ -n "$slot_context_window" ] && [ "$slot_context_window" -gt 0 ]; then
                local slot_first_model slot_model_id
                slot_first_model="$(config-get "ai${i}-model" | cut -d',' -f1 | xargs)"
                slot_model_id="${slot_first_model#*/}"
                log_info "Applying ai${i}-context-window=$slot_context_window for model $slot_provider/$slot_model_id"
                jq --arg provider "$slot_provider" \
                   --arg baseUrl "$slot_base_url" \
                   --arg modelId "$slot_model_id" \
                   --argjson ctx "$slot_context_window" \
                   '.models.providers[$provider] = {baseUrl: $baseUrl, models: [{id: $modelId, name: $modelId, api: "openai-completions", contextWindow: $ctx}]}' \
                   "$temp_file" > "${temp_file}.2" && mv "${temp_file}.2" "$temp_file"
            else
                jq --arg provider "$slot_provider" \
                   --arg baseUrl "$slot_base_url" \
                   '.models.providers[$provider] = {baseUrl: $baseUrl, models: []}' \
                   "$temp_file" > "${temp_file}.2" && mv "${temp_file}.2" "$temp_file"
            fi
        fi
    done
    
    mv "$temp_file" "$config_file"

    # Set ownership and permissions (600 for config as it contains token)
    chown ubuntu:ubuntu "$config_file"
    chmod 600 "$config_file"

    # Create agent directory structure
    local agent_dir="/home/ubuntu/.openclaw/agents/main/agent"
    local session_dir="/home/ubuntu/.openclaw/agents/main/sessions"
    mkdir -p "$agent_dir" "$session_dir"
    chown -R ubuntu:ubuntu "$agent_dir" "$session_dir"

    # Newer OpenClaw releases persist auth profiles in the agent's sqlite
    # store (agent/openclaw-agent.sqlite) rather than agent/auth-profiles.json,
    # and only expose that store through the `openclaw models auth` CLI.
    # Feed the key over stdin (never as a CLI argument) so it never appears
    # in `ps` output or shell history.
    if [ -n "$api_key" ] && [ -n "$ai_provider" ]; then
        configure_model_auth_profile "$ai_provider" "${ai_provider}:manual" "$api_key"
    fi

    for i in 0 1 2 3 4 5 6 7 8 9; do
        local slot_provider slot_model slot_api_key
        slot_provider="$(config-get "ai${i}-provider")"
        slot_model="$(config-get "ai${i}-model")"
        slot_api_key="$(config-get "ai${i}-api-key")"

        if [ -n "$slot_provider" ] && [ -n "$slot_model" ] && [ -n "$slot_api_key" ]; then
            log_info "Configuring auth profile for slot $i: $slot_provider/$slot_model"
            configure_model_auth_profile "$slot_provider" "${slot_provider}:slot${i}" "$slot_api_key"
        fi
    done

    # Set proper ownership and permissions for all OpenClaw directories
    chown -R ubuntu:ubuntu /home/ubuntu/.openclaw
    chmod 700 /home/ubuntu/.openclaw

    log_info "Configuration updated at $config_file"
}

# Update OpenClaw Node configuration
update_node_config() {
    local config_file="/home/ubuntu/.openclaw/node.json"
    local gateway_host gateway_port gateway_token
    local relation_id leader_unit
    local node_id display_name
    
    log_info "Generating OpenClaw Node configuration (peer relations work in both automatic and manual modes)"
    
    # Get the peer relation ID
    relation_id=$(relation-ids openclaw-cluster 2>/dev/null | head -1)
    if [ -z "$relation_id" ]; then
        log_error "Peer relation not found"
        return 1
    fi
    
    # Find the leader unit in the relation
    for unit in $(relation-list -r "$relation_id" 2>/dev/null); do
        local test_host
        test_host="$(relation-get -r "$relation_id" gateway-host "$unit" 2>/dev/null || echo '')"
        if [ -n "$test_host" ]; then
            leader_unit="$unit"
            break
        fi
    done
    
    if [ -z "$leader_unit" ]; then
        log_error "Gateway connection info not available from leader"
        return 1
    fi
    
    gateway_host="$(relation-get -r "$relation_id" gateway-host "$leader_unit" 2>/dev/null || echo '')"
    gateway_port="$(relation-get -r "$relation_id" gateway-port "$leader_unit" 2>/dev/null || echo '')"
    gateway_token="$(relation-get -r "$relation_id" gateway-token "$leader_unit" 2>/dev/null || echo '')"
    
    if [ -z "$gateway_host" ] || [ -z "$gateway_port" ]; then
        log_error "Gateway connection info incomplete"
        return 1
    fi
    
    log_info "Configuring Node to connect to Gateway: ${gateway_host}:${gateway_port}"
    
    # Generate or reuse node ID
    if [ -f "$config_file" ]; then
        node_id=$(jq -r '.nodeId // empty' "$config_file" 2>/dev/null || echo "")
    fi
    
    if [ -z "$node_id" ]; then
        node_id=$(uuidgen)
    fi
    
    # Use Juju unit name for display (e.g., openclaw/1) to match Juju status
    display_name="${JUJU_UNIT_NAME:-$(hostname)}"
    
    mkdir -p /home/ubuntu/.openclaw
    
    jq -n \
        --arg version "1" \
        --arg nodeId "$node_id" \
        --arg displayName "$display_name" \
        --arg host "$gateway_host" \
        --argjson port "$gateway_port" \
        '{
            version: ($version | tonumber),
            nodeId: $nodeId,
            displayName: $displayName,
            gateway: {
                host: $host,
                port: $port,
                tls: false
            }
        }' > "$config_file"
    
    chown ubuntu:ubuntu "$config_file"
    chmod 600 "$config_file"
    
    log_info "Node configuration generated at $config_file"
}

create_systemd_service() {
    local service_dir="/home/ubuntu/.config/systemd/user"
    local service_file="$service_dir/openclaw-gateway.service"
    local exec_start

    if [ -f "$service_file" ] && grep -q "OPENCLAW_SERVICE_MARKER=openclaw" "$service_file" 2>/dev/null; then
        log_info "Preserving OpenClaw-managed systemd service file: $service_file"
        ensure_safe_service_permissions
        loginctl enable-linger ubuntu || log_warn "Failed to enable lingering for ubuntu user"
        return 0
    fi

    log_info "Creating systemd user service for OpenClaw Gateway"

    sudo -u ubuntu bash -l -c "mkdir -p $service_dir"
    ensure_safe_service_permissions
    
    if [ -d "/home/ubuntu/.nvm" ]; then
        exec_start="/home/ubuntu/.nvm/nvm-exec openclaw gateway --verbose"
    elif [ -d "/home/ubuntu/.bun" ]; then
        exec_start="/home/ubuntu/.bun/bin/bun run openclaw gateway --verbose"
    else
        exec_start="openclaw gateway --verbose"
    fi
    
    local systemd_path="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
    if [ -d "/home/ubuntu/.bun" ]; then
        systemd_path="/home/ubuntu/.bun/bin:${systemd_path}"
    fi
    if [ -d "/home/ubuntu/.nvm" ]; then
        if [ -L "/home/ubuntu/.nvm/current" ]; then
            systemd_path="/home/ubuntu/.nvm/current/bin:${systemd_path}"
        else
            local nvm_node_version
            # shellcheck disable=SC2012
            nvm_node_version="$(ls -1 /home/ubuntu/.nvm/versions/node | sort -V | tail -1)"
            systemd_path="/home/ubuntu/.nvm/versions/node/${nvm_node_version}/bin:${systemd_path}"
        fi
    fi
    
    sudo -u ubuntu bash -l -c "cat > $service_file" <<EOF
[Unit]
Description=OpenClaw Gateway - Personal AI Assistant
Documentation=https://docs.openclaw.ai
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=%h
Environment=PATH=${systemd_path}
EnvironmentFile=%h/.openclaw/environment
ExecStart=$exec_start
Restart=always
RestartSec=10
StandardOutput=journal
StandardError=journal
SyslogIdentifier=openclaw-gateway

NoNewPrivileges=true
PrivateTmp=true
UMask=0022

LimitNOFILE=65535
LimitNPROC=4096

[Install]
WantedBy=default.target
EOF
    
    chown ubuntu:ubuntu "$service_file"
    chmod 644 "$service_file"
    
    loginctl enable-linger ubuntu || log_warn "Failed to enable lingering for ubuntu user"
    
    log_info "Systemd user service file created: openclaw-gateway.service (will be enabled on start)"
}

create_node_systemd_service() {
    local service_dir="/home/ubuntu/.config/systemd/user"
    local service_file="$service_dir/openclaw-node.service"
    local exec_start

    if [ -f "$service_file" ] && grep -q "OPENCLAW_SERVICE_MARKER=openclaw" "$service_file" 2>/dev/null; then
        log_info "Preserving OpenClaw-managed Node systemd service file: $service_file"
        ensure_safe_service_permissions
        loginctl enable-linger ubuntu || log_warn "Failed to enable lingering for ubuntu user"
        return 0
    fi

    log_info "Creating OpenClaw Node systemd user service"

    sudo -u ubuntu bash -l -c "mkdir -p $service_dir"
    ensure_safe_service_permissions
    
    if [ -d "/home/ubuntu/.nvm" ]; then
        exec_start="/home/ubuntu/.nvm/nvm-exec openclaw node run"
    elif [ -d "/home/ubuntu/.bun" ]; then
        exec_start="/home/ubuntu/.bun/bin/bun run openclaw node run"
    else
        exec_start="openclaw node run"
    fi
    
    local systemd_path="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
    if [ -d "/home/ubuntu/.bun" ]; then
        systemd_path="/home/ubuntu/.bun/bin:${systemd_path}"
    fi
    if [ -d "/home/ubuntu/.nvm" ]; then
        if [ -L "/home/ubuntu/.nvm/current" ]; then
            systemd_path="/home/ubuntu/.nvm/current/bin:${systemd_path}"
        else
            local nvm_node_version
            # shellcheck disable=SC2012
            nvm_node_version="$(ls -1 /home/ubuntu/.nvm/versions/node | sort -V | tail -1)"
            systemd_path="/home/ubuntu/.nvm/versions/node/${nvm_node_version}/bin:${systemd_path}"
        fi
    fi
    
    sudo -u ubuntu bash -l -c "cat > $service_file" <<EOF
[Unit]
Description=OpenClaw Node - Remote Capabilities Host
Documentation=https://docs.openclaw.ai
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=%h
Environment=PATH=${systemd_path}
Environment="NODE_VERSION=$(config-get node-version)"
ExecStart=$exec_start
Restart=always
RestartSec=10
StandardOutput=journal
StandardError=journal
SyslogIdentifier=openclaw-node

NoNewPrivileges=true
PrivateTmp=true
UMask=0022

LimitNOFILE=65535
LimitNPROC=4096

[Install]
WantedBy=default.target
EOF
    
    chown ubuntu:ubuntu "$service_file"
    chmod 644 "$service_file"
    
    loginctl enable-linger ubuntu || log_warn "Failed to enable lingering for ubuntu user"
    
    log_info "Node systemd user service file created: openclaw-node.service (will be enabled on start)"
}

update_node_service_token() {
    local gateway_token relation_id leader_unit
    local override_dir="/home/ubuntu/.config/systemd/user/openclaw-node.service.d"
    local override_file="$override_dir/gateway-token.conf"
    
    relation_id=$(relation-ids openclaw-cluster 2>/dev/null | head -1)
    if [ -z "$relation_id" ]; then
        log_warn "Peer relation not found - cannot set gateway token"
        return 0
    fi
    
    for unit in $(relation-list -r "$relation_id" 2>/dev/null); do
        local test_host
        test_host="$(relation-get -r "$relation_id" gateway-host "$unit" 2>/dev/null || echo '')"
        if [ -n "$test_host" ]; then
            leader_unit="$unit"
            break
        fi
    done
    
    if [ -z "$leader_unit" ]; then
        log_warn "Gateway unit not found - cannot retrieve token"
        return 0
    fi
    
    gateway_token="$(relation-get -r "$relation_id" gateway-token "$leader_unit" 2>/dev/null || echo '')"
    
    if [ -z "$gateway_token" ]; then
        log_warn "Gateway token not available yet"
        return 0
    fi
    
    log_info "Updating Node service with gateway token via systemd drop-in"
    
    sudo -u ubuntu bash -l -c "mkdir -p $override_dir"
    
    sudo -u ubuntu bash -l -c "cat > $override_file" <<EOF
[Service]
Environment="OPENCLAW_GATEWAY_TOKEN=${gateway_token}"
EOF
    
    chown ubuntu:ubuntu "$override_dir" "$override_file"
    chmod 700 "$override_dir"
    chmod 600 "$override_file"
    ensure_safe_service_permissions
    
    log_info "Gateway token set in systemd drop-in: $override_file"
}

# Wait for openclaw-gateway.service to either bind its port or fail.
# Gives OpenClaw enough time (~60s) to complete pre-flight DB/schema admission
# checks (which can take ~25-30s before exiting 78 on schema mismatch) instead
# of returning a false positive after 5 seconds.
wait_for_gateway_ready() {
    local port max_wait elapsed active_state sub_state restarts
    port="$(config-get gateway-port 2>/dev/null || echo 18789)"
    max_wait="${1:-60}"
    elapsed=0

    while [ "$elapsed" -lt "$max_wait" ]; do
        active_state=$(run_systemctl_user show openclaw-gateway.service -p ActiveState --value 2>/dev/null || echo "failed")
        sub_state=$(run_systemctl_user show openclaw-gateway.service -p SubState --value 2>/dev/null || echo "")

        if [ "$active_state" = "failed" ] || [ "$active_state" = "inactive" ]; then
            log_error "OpenClaw Gateway service entered state '${active_state}' (${sub_state}) after ${elapsed}s"
            return 1
        fi

        if [ "$active_state" = "active" ] && [ "$sub_state" = "running" ]; then
            if ss -ltn 2>/dev/null | grep -qE "[:.]${port}[[:space:]]"; then
                log_info "OpenClaw Gateway listening on port ${port} after ${elapsed}s"
                return 0
            fi
        fi

        sleep 2
        elapsed=$((elapsed + 2))
    done

    active_state=$(run_systemctl_user show openclaw-gateway.service -p ActiveState --value 2>/dev/null || echo "failed")
    sub_state=$(run_systemctl_user show openclaw-gateway.service -p SubState --value 2>/dev/null || echo "")
    restarts=$(run_systemctl_user show openclaw-gateway.service -p NRestarts --value 2>/dev/null || echo "0")

    if [ "$active_state" = "active" ] && [ "$sub_state" = "running" ] && [ "${restarts:-0}" = "0" ]; then
        log_warn "OpenClaw Gateway service active after ${max_wait}s (port ${port} not yet listening)"
        return 0
    fi

    log_error "OpenClaw Gateway service failed to stabilize within ${max_wait}s (state: ${active_state}/${sub_state}, restarts: ${restarts})"
    return 1
}

start_openclaw() {
    log_info "Starting OpenClaw Gateway service"
    ensure_safe_temp_ancestors
    run_systemctl_user daemon-reload
    run_systemctl_user enable openclaw-gateway.service
    run_systemctl_user reset-failed openclaw-gateway.service 2>/dev/null || true
    run_systemctl_user start openclaw-gateway.service
    
    if wait_for_gateway_ready 60; then
        log_info "OpenClaw Gateway service started successfully"
        return 0
    else
        log_error "OpenClaw Gateway service failed to start"
        run_systemctl_user status openclaw-gateway.service || true
        return 1
    fi
}

stop_openclaw() {
    log_info "Stopping OpenClaw Gateway service"
    run_systemctl_user stop openclaw-gateway.service || true
}

# Migrate agent databases/config; must run while the gateway is stopped.
run_openclaw_doctor_fix() {
    log_info "Running openclaw doctor --fix"
    ensure_safe_temp_ancestors
    run_openclaw_cli doctor --fix --non-interactive 2>&1 || {
        log_warn "openclaw doctor --fix reported errors"
        return 1
    }
}

# Returns 0 if the gateway failed because agent DBs need migration.
gateway_needs_doctor_fix() {
    local active_state sub_state
    active_state=$(run_systemctl_user show openclaw-gateway.service -p ActiveState --value 2>/dev/null || echo "")
    sub_state=$(run_systemctl_user show openclaw-gateway.service -p SubState --value 2>/dev/null || echo "")
    if [ "$active_state" != "failed" ] && ! { [ "$active_state" = "activating" ] && [ "$sub_state" = "auto-restart" ]; }; then
        return 1
    fi
    sudo -u ubuntu bash -c 'XDG_RUNTIME_DIR=/run/user/$(id -u) journalctl --user -u openclaw-gateway -n 200 --no-pager 2>/dev/null' \
        | grep -qE 'openclaw doctor --fix|schema version'
}

# Returns 0 if the gateway failed because a temp root ancestor or service definition path has unsafe group/world write bits.
gateway_needs_temp_ancestor_fix() {
    local active_state sub_state
    active_state=$(run_systemctl_user show openclaw-gateway.service -p ActiveState --value 2>/dev/null || echo "")
    sub_state=$(run_systemctl_user show openclaw-gateway.service -p SubState --value 2>/dev/null || echo "")
    if [ "$active_state" != "failed" ] && ! { [ "$active_state" = "activating" ] && [ "$sub_state" = "auto-restart" ]; }; then
        return 1
    fi
    sudo -u ubuntu bash -c 'XDG_RUNTIME_DIR=/run/user/$(id -u) journalctl --user -u openclaw-gateway -n 200 --no-pager 2>/dev/null' \
        | grep -qE 'No safe OpenClaw temp root is available|Temp workspace ancestor .* is group/world writable|unsafe-permissions|SERVICE_DEFINITION_UNKNOWN'
}

restart_openclaw() {
    local run_doctor="${OPENCLAW_FORCE_DOCTOR_FIX:-false}"
    if [ "$run_doctor" != "true" ] && gateway_needs_doctor_fix; then
        run_doctor="true"
    fi

    log_info "Restarting OpenClaw Gateway service"
    ensure_safe_temp_ancestors
    run_systemctl_user daemon-reload
    run_systemctl_user stop openclaw-gateway.service || true

    if [ "$run_doctor" = "true" ]; then
        run_openclaw_doctor_fix || true
    fi

    # 'openclaw doctor --fix' may restart openclaw-gateway.service itself.
    # Avoid killing and restarting it a second time mid-startup if it is already up.
    local post_doctor_state
    post_doctor_state=$(run_systemctl_user show openclaw-gateway.service -p ActiveState --value 2>/dev/null || echo "")
    if [ "$post_doctor_state" = "active" ] || [ "$post_doctor_state" = "activating" ]; then
        log_info "OpenClaw Gateway service already ${post_doctor_state} after doctor --fix"
    else
        run_systemctl_user reset-failed openclaw-gateway.service 2>/dev/null || true
        run_systemctl_user start openclaw-gateway.service
    fi
    
    if wait_for_gateway_ready 60; then
        log_info "OpenClaw Gateway service restarted successfully"
        return 0
    fi

    if [ "$run_doctor" != "true" ] && gateway_needs_doctor_fix; then
        log_warn "OpenClaw Gateway failed to start and needs migration - running openclaw doctor --fix"
        run_systemctl_user stop openclaw-gateway.service || true
        run_openclaw_doctor_fix || true

        post_doctor_state=$(run_systemctl_user show openclaw-gateway.service -p ActiveState --value 2>/dev/null || echo "")
        if [ "$post_doctor_state" = "active" ] || [ "$post_doctor_state" = "activating" ]; then
            log_info "OpenClaw Gateway service already ${post_doctor_state} after doctor --fix"
        else
            run_systemctl_user reset-failed openclaw-gateway.service 2>/dev/null || true
            run_systemctl_user start openclaw-gateway.service
        fi

        if wait_for_gateway_ready 60; then
            log_info "OpenClaw Gateway service restarted successfully after doctor --fix"
            return 0
        fi
    fi

    log_error "OpenClaw Gateway service failed to restart"
    run_systemctl_user status openclaw-gateway.service || true
    return 1
}

restart_openclaw_with_doctor_fix() {
    OPENCLAW_FORCE_DOCTOR_FIX="true" restart_openclaw
}

start_openclaw_node() {
    log_info "Starting OpenClaw Node service"
    ensure_safe_temp_ancestors
    run_systemctl_user daemon-reload
    run_systemctl_user enable openclaw-node.service
    run_systemctl_user reset-failed openclaw-node.service 2>/dev/null || true
    run_systemctl_user start openclaw-node.service
    
    sleep 5
    
    if run_systemctl_user is-active --quiet openclaw-node.service; then
        log_info "OpenClaw Node service started successfully"
        return 0
    else
        log_error "OpenClaw Node service failed to start"
        run_systemctl_user status openclaw-node.service || true
        return 1
    fi
}

stop_openclaw_node() {
    log_info "Stopping OpenClaw Node service"
    run_systemctl_user stop openclaw-node.service || true
}

restart_openclaw_node() {
    log_info "Restarting OpenClaw Node service"
    ensure_safe_temp_ancestors
    run_systemctl_user daemon-reload
    run_systemctl_user reset-failed openclaw-node.service 2>/dev/null || true
    run_systemctl_user restart openclaw-node.service
    
    sleep 5
    
    if run_systemctl_user is-active --quiet openclaw-node.service; then
        log_info "OpenClaw Node service restarted successfully"
        return 0
    else
        log_error "OpenClaw Node service failed to restart"
        run_systemctl_user status openclaw-node.service || true
        return 1
    fi
}

# Check if OpenClaw Gateway service is currently running
is_gateway_running() {
    run_systemctl_user is-active --quiet openclaw-gateway.service 2>/dev/null
}

# Check if OpenClaw Node service is currently running
is_node_running() {
    run_systemctl_user is-active --quiet openclaw-node.service 2>/dev/null
}

get_status() {
    if is_gateway_running; then
        local port
        port="$(config-get gateway-port)"
        echo "OpenClaw Gateway running on port $port"
        return 0
    else
        echo "OpenClaw Gateway not running"
        return 1
    fi
}

# Validate configuration
validate_config() {
    if [ "$(should_manage_config)" = "false" ]; then
        log_info "Manual mode enabled - skipping configuration validation"
        return 0
    fi
    
    local errors=0
    
    local ai_provider
    ai_provider="$(config-get ai-provider)"
    
    if [ -z "$ai_provider" ]; then
        log_error "ai-provider must be configured"
        log_error "Supported providers: anthropic, openai, openai-codex, google, opencode, github-copilot, openrouter, xai, groq, cerebras, mistral, zai, vercel-ai-gateway, ollama, bedrock"
        errors=$((errors + 1))
    else
        case "$ai_provider" in
            anthropic|openai|google|opencode|github-copilot|openrouter|xai|groq|cerebras|mistral|zai|vercel-ai-gateway)
                if [ -z "$(config-get ai-api-key)" ]; then
                    log_error "$ai_provider provider selected but no API key configured"
                    errors=$((errors + 1))
                fi
                ;;
            openai-codex)
                log_info "OpenAI Codex provider selected - uses OAuth authentication (no API key needed)"
                ;;
            ollama)
                log_info "Ollama provider selected - ensure Ollama is installed and running separately"
                if [ "$(config-get ai-context-window)" -gt 0 ] 2>/dev/null; then
                    log_warn "ai-context-window has no effect when ai-provider=ollama; use ai-provider=openai with ai-base-url pointing to Ollama's /v1 endpoint to control context window size"
                fi
                ;;
            bedrock)
                log_info "AWS Bedrock provider selected - ensure AWS credentials are configured"
                ;;
            *)
                log_error "Invalid ai-provider: $ai_provider"
                log_error "Supported providers: anthropic, openai, openai-codex, google, opencode, github-copilot, openrouter, xai, groq, cerebras, mistral, zai, vercel-ai-gateway, ollama, bedrock"
                errors=$((errors + 1))
                ;;
        esac
    fi
    
    local ai_model
    ai_model="$(config-get ai-model)"
    
    if [ -z "$ai_model" ]; then
        log_error "ai-model must be configured (e.g., claude-opus-4-5, gpt-4, gemini-2.5-flash-lite)"
        errors=$((errors + 1))
    fi
    
    local ai_base_url
    ai_base_url="$(config-get ai-base-url)"
    if [ -n "$ai_base_url" ]; then
        if ! echo "$ai_base_url" | grep -qE '^https?://'; then
            log_error "ai-base-url must start with http:// or https://"
            errors=$((errors + 1))
        fi
    fi
    
    # Validate additional AI model slots (ai0-ai9)
    for i in 0 1 2 3 4 5 6 7 8 9; do
        local slot_provider slot_model slot_api_key slot_base_url
        slot_provider="$(config-get "ai${i}-provider")"
        slot_model="$(config-get "ai${i}-model")"
        slot_api_key="$(config-get "ai${i}-api-key")"
        slot_base_url="$(config-get "ai${i}-base-url")"
        
        # If any ai slot config is provided, validate completeness
        if [ -n "$slot_provider" ] || [ -n "$slot_model" ] || [ -n "$slot_api_key" ]; then
            if [ -z "$slot_provider" ]; then
                log_error "AI slot $i: provider configured but missing ai${i}-provider"
                errors=$((errors + 1))
            fi
            
            if [ -z "$slot_model" ]; then
                log_error "AI slot $i: model configured but missing ai${i}-model"
                errors=$((errors + 1))
            fi
            
            # Validate API key requirement for providers
            if [ -n "$slot_provider" ]; then
                case "$slot_provider" in
                    anthropic|openai|google|opencode|github-copilot|openrouter|xai|groq|cerebras|mistral|zai|vercel-ai-gateway)
                        if [ -z "$slot_api_key" ]; then
                            log_error "AI slot $i: $slot_provider provider requires ai${i}-api-key"
                            errors=$((errors + 1))
                        fi
                        ;;
                    openai-codex)
                        log_info "AI slot $i: OpenAI Codex provider (OAuth, no API key needed)"
                        ;;
                    ollama)
                        log_info "AI slot $i: Ollama provider selected"
                        ;;
                    bedrock)
                        log_info "AI slot $i: AWS Bedrock provider selected"
                        ;;
                    *)
                        log_error "AI slot $i: Invalid provider $slot_provider"
                        log_error "Supported: anthropic, openai, openai-codex, google, opencode, github-copilot, openrouter, xai, groq, cerebras, mistral, zai, vercel-ai-gateway, ollama, bedrock"
                        errors=$((errors + 1))
                        ;;
                esac
            fi
        fi
        
        if [ -n "$slot_base_url" ]; then
            if ! echo "$slot_base_url" | grep -qE '^https?://'; then
                log_error "AI slot $i: ai${i}-base-url must start with http:// or https://"
                errors=$((errors + 1))
            fi
        fi
    done
    
    local slack_bot_token slack_app_token
    local line_channel_access_token line_channel_secret
    slack_bot_token="$(config-get slack-bot-token)"
    slack_app_token="$(config-get slack-app-token)"
    line_channel_access_token="$(config-get line-channel-access-token)"
    line_channel_secret="$(config-get line-channel-secret)"
    
    if [ -n "$slack_bot_token" ] && [ -z "$slack_app_token" ]; then
        log_error "Slack bot-token configured but app-token is missing"
        errors=$((errors + 1))
    fi
    
    if [ -z "$slack_bot_token" ] && [ -n "$slack_app_token" ]; then
        log_error "Slack app-token configured but bot-token is missing"
        errors=$((errors + 1))
    fi
    
    if [ -n "$line_channel_access_token" ] && [ -z "$line_channel_secret" ]; then
        log_error "LINE channel-access-token configured but channel-secret is missing"
        errors=$((errors + 1))
    fi
    
    if [ -z "$line_channel_access_token" ] && [ -n "$line_channel_secret" ]; then
        log_error "LINE channel-secret configured but channel-access-token is missing"
        errors=$((errors + 1))
    fi
    
    # Validate dm-scope
    local dm_scope
    dm_scope="$(config-get dm-scope)"
    
    if [ -n "$dm_scope" ]; then
        case "$dm_scope" in
            main|per-peer|per-channel-peer|per-account-channel-peer)
                log_debug "Valid dm-scope: $dm_scope"
                ;;
            *)
                log_error "Invalid dm-scope: $dm_scope"
                log_error "Supported values: main, per-peer, per-channel-peer, per-account-channel-peer"
                errors=$((errors + 1))
                ;;
        esac
    fi
    
    return $errors
}

# Open required ports
open_ports() {
    local gateway_port
    gateway_port="$(config-get gateway-port)"
    
    log_info "Opening port $gateway_port"
    open-port "$gateway_port/tcp"
}

# Close ports
close_ports() {
    local gateway_port
    gateway_port="$(config-get gateway-port)"
    
    log_info "Closing port $gateway_port"
    close-port "$gateway_port/tcp"
}

# Maintain a stable /home/ubuntu/.nvm/current symlink and update any hardcoded
# versioned Node.js paths in OpenClaw systemd user service files.
update_node_current_and_services() {
    local target_version="$1"
    local nvm_dir="/home/ubuntu/.nvm"

    if [ -z "$target_version" ] || [ ! -d "${nvm_dir}/versions/node/${target_version}" ]; then
        return 0
    fi

    # Remove dangling legacy symlink inside versions/node if present
    if [ -L "${nvm_dir}/versions/node/current" ] && [ ! -e "${nvm_dir}/versions/node/current" ]; then
        rm -f "${nvm_dir}/versions/node/current"
    fi

    ln -sfn "${nvm_dir}/versions/node/${target_version}" "${nvm_dir}/current"
    chown -h ubuntu:ubuntu "${nvm_dir}/current" 2>/dev/null || true

    local updated_service="false"
    local svc_file
    for svc_file in /home/ubuntu/.config/systemd/user/openclaw-gateway.service /home/ubuntu/.config/systemd/user/openclaw-node.service; do
        if [ -f "$svc_file" ] && grep -qE "${nvm_dir}/versions/node/v[0-9]+\.[0-9]+\.[0-9]+" "$svc_file"; then
            sed -i -E "s|${nvm_dir}/versions/node/v[0-9]+\.[0-9]+\.[0-9]+|${nvm_dir}/versions/node/${target_version}|g" "$svc_file"
            chown ubuntu:ubuntu "$svc_file"
            updated_service="true"
            log_info "Updated Node.js paths in $svc_file to $target_version"
        fi
    done

    if [ "$updated_service" = "true" ]; then
        run_systemctl_user daemon-reload 2>/dev/null || true
    fi
}

# Update openclaw symlink to point to the latest installed version
update_openclaw_symlink() {
    local install_method
    install_method="$(config-get install-method)"
    
    log_info "Updating openclaw symlink"
    
    case "$install_method" in
        npm|pnpm|source)
            if [ -d "/home/ubuntu/.nvm" ]; then
                # Get the default nvm version (the one currently configured)
                local nvm_node_version
                nvm_node_version="$(sudo -u ubuntu bash -l -c 'export NVM_DIR="/home/ubuntu/.nvm"; [ -s "$NVM_DIR/nvm.sh" ] && . "$NVM_DIR/nvm.sh"; nvm version default' 2>/dev/null | tr -d '\n')"
                
                if [ -z "$nvm_node_version" ] || [ "$nvm_node_version" = "none" ]; then
                    # Fallback: find the latest version matching configured node-version
                    local configured_version
                    configured_version="$(config-get node-version)"
                    # Use glob pattern and sort to find latest matching version
                    nvm_node_version=""
                    if [ -d "/home/ubuntu/.nvm/versions/node" ]; then
                        for ver in /home/ubuntu/.nvm/versions/node/v"${configured_version}".*; do
                            if [ -d "$ver" ]; then
                                ver_name="$(basename "$ver")"
                                if [ -z "$nvm_node_version" ]; then
                                    nvm_node_version="$ver_name"
                                else
                                    # Keep the highest version using sort -V
                                    nvm_node_version="$(printf "%s\n%s\n" "$nvm_node_version" "$ver_name" | sort -V | tail -1)"
                                fi
                            fi
                        done
                    fi
                fi
                
                if [ -n "$nvm_node_version" ] && [ -f "/home/ubuntu/.nvm/versions/node/${nvm_node_version}/bin/openclaw" ]; then
                    update_node_current_and_services "$nvm_node_version"
                    if [ -x "/home/ubuntu/.nvm/versions/node/${nvm_node_version}/bin/node" ]; then
                        ln -sf "/home/ubuntu/.nvm/versions/node/${nvm_node_version}/bin/node" /usr/local/bin/node
                    fi
                    ln -sf "/home/ubuntu/.nvm/versions/node/${nvm_node_version}/bin/openclaw" /usr/local/bin/openclaw
                    log_info "Updated symlink for openclaw at /usr/local/bin/openclaw -> /home/ubuntu/.nvm/versions/node/${nvm_node_version}/bin/openclaw"
                else
                    log_warn "openclaw binary not found at /home/ubuntu/.nvm/versions/node/${nvm_node_version}/bin/openclaw"
                fi
            else
                log_warn "nvm directory not found, cannot update symlink"
            fi
            ;;
        bun)
            if [ -f "/home/ubuntu/.bun/bin/openclaw" ]; then
                ln -sf "/home/ubuntu/.bun/bin/openclaw" /usr/local/bin/openclaw
                log_info "Updated symlink for openclaw at /usr/local/bin/openclaw -> /home/ubuntu/.bun/bin/openclaw"
            else
                log_warn "openclaw binary not found at /home/ubuntu/.bun/bin/openclaw"
            fi
            ;;
        *)
            log_warn "Unknown install method: $install_method"
            ;;
    esac
}

# Run an `openclaw` CLI subcommand as the ubuntu user with nvm/bun on PATH.
# Any stdin piped into this function is forwarded unchanged to the CLI, so
# secrets can be passed via stdin instead of argv.
run_openclaw_cli() {
    sudo -u ubuntu bash -l -c '
        uid="$(id -u)"
        export XDG_RUNTIME_DIR="/run/user/${uid}"
        export DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/${uid}/bus"
        export NVM_DIR="/home/ubuntu/.nvm"
        [ -s "$NVM_DIR/nvm.sh" ] && . "$NVM_DIR/nvm.sh"
        export BUN_INSTALL="/home/ubuntu/.bun"
        [ -d "$BUN_INSTALL/bin" ] && export PATH="$BUN_INSTALL/bin:$PATH"
        exec openclaw "$@"
    ' _ "$@"
}

# Store an API key in OpenClaw's model auth store for the given provider.
# Newer OpenClaw releases (2026.x+) persist auth profiles in
# agents/main/agent/openclaw-agent.sqlite and only expose writes to that
# store through `openclaw models auth paste-api-key`; hand-writing
# auth-profiles.json is no longer supported. The key is piped over stdin so
# it never appears in argv/`ps` output.
configure_model_auth_profile() {
    local provider="$1" profile_id="$2" key="$3"

    if [ -z "$provider" ] || [ -z "$key" ]; then
        return 0
    fi

    log_info "Configuring auth profile '$profile_id' for provider: $provider"
    # Multi-agent OpenClaw deployments require --agent <id>; fall back to omitting
    # --agent for older OpenClaw releases that do not support that flag.
    if ! printf '%s' "$key" | run_openclaw_cli models auth paste-api-key \
        --agent main --provider "$provider" --profile-id "$profile_id" >/dev/null 2>&1 \
        && ! printf '%s' "$key" | run_openclaw_cli models auth paste-api-key \
        --provider "$provider" --profile-id "$profile_id" >/dev/null 2>&1; then
        log_warn "Failed to configure auth profile '$profile_id' for provider $provider via 'openclaw models auth paste-api-key'"
    fi
}

get_latest_openclaw_version() {
    local latest
    latest=$(curl -sf --max-time 10 https://registry.npmjs.org/openclaw/latest 2>/dev/null \
             | python3 -c "import sys,json; print(json.load(sys.stdin).get('version',''))" 2>/dev/null || true)
    echo "$latest"
}

get_installed_openclaw_version() {
    sudo -u ubuntu bash -l -c "
        export NVM_DIR=\"/home/ubuntu/.nvm\"
        [ -s \"\$NVM_DIR/nvm.sh\" ] && . \"\$NVM_DIR/nvm.sh\"
        export BUN_INSTALL=\"/home/ubuntu/.bun\"
        [ -d \"\$BUN_INSTALL/bin\" ] && export PATH=\"\$BUN_INSTALL/bin:\$PATH\"
        timeout 5 openclaw --version 2>/dev/null | tail -1
    " 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+(-[a-zA-Z0-9.]+)?' | head -1 || true
}

# Stop active OpenClaw user services before mutating Node.js or OpenClaw files on disk.
stop_active_openclaw_services() {
    if is_gateway_running; then
        stop_openclaw
    fi
    if is_node_running; then
        stop_openclaw_node
    fi
}

# Returns 0 if OpenClaw is already running a self-update (CLI, Control UI, or auto-update campaign).
is_openclaw_update_in_progress() {
    if pgrep -u ubuntu -f 'openclaw(\.mjs)? update(\s|$)|managedUpdateHandoff' >/dev/null 2>&1; then
        return 0
    fi

    local db_file="/home/ubuntu/.openclaw/state/openclaw.sqlite"
    if [ -f "$db_file" ] && command -v sqlite3 >/dev/null 2>&1; then
        local active_runs
        active_runs=$(sudo -u ubuntu timeout 3 sqlite3 "file:${db_file}?mode=ro" \
            "SELECT COUNT(*) FROM update_runs WHERE phase != 'finished' AND updated_at_ms > (strftime('%s','now') - 900) * 1000;" 2>/dev/null || echo "0")
        if [ "${active_runs:-0}" -gt 0 ] 2>/dev/null; then
            return 0
        fi
    fi

    return 1
}

# Returns 0 if OpenClaw is using its immutable resident release launcher (~/.openclaw/git-install).
has_openclaw_resident_launcher() {
    [ -f "/home/ubuntu/.openclaw/git-install/openclaw-launcher.mjs" ]
}

# Attempt to update OpenClaw via its native `openclaw update --yes` command.
# Sets OPENCLAW_UPDATE_RESTARTED="true" if the native updater restarted the gateway.
try_openclaw_self_update() {
    export OPENCLAW_UPDATE_RESTARTED="false"
    ensure_safe_temp_ancestors

    if is_openclaw_update_in_progress; then
        log_info "OpenClaw native update already in progress - skipping duplicate update"
        return 1
    fi

    log_info "Updating OpenClaw via native 'openclaw update --yes'"
    if run_openclaw_cli update --yes --timeout 600 >&2; then
        if is_gateway_running; then
            OPENCLAW_UPDATE_RESTARTED="true"
        fi
        return 0
    fi

    log_warn "Native 'openclaw update --yes' did not complete cleanly"
    return 1
}

# Uninstall and reinstall OpenClaw from scratch using the configured install method.
# Useful when the installation is broken after a failed upgrade.
reinstall_openclaw() {
    local install_method version
    install_method="$(config-get install-method)"
    version="$(config-get version)"
    local install_target="openclaw"
    if [ -n "$version" ] && [ "$version" != "latest" ]; then
        install_target="openclaw@${version}"
    else
        install_target="openclaw@latest"
    fi

    log_info "Reinstalling OpenClaw from scratch (method: $install_method, target: $install_target)"

    stop_active_openclaw_services

    # Remove existing symlink
    rm -f /usr/local/bin/openclaw
    log_info "Removed /usr/local/bin/openclaw symlink"

    case "$install_method" in
        npm|pnpm)
            sudo -u ubuntu bash -l -c "
                export NVM_DIR=\"/home/ubuntu/.nvm\"
                [ -s \"\$NVM_DIR/nvm.sh\" ] && . \"\$NVM_DIR/nvm.sh\"
                nvm use $(config-get node-version)
                npm uninstall -g openclaw 2>/dev/null || true
                npm install -g ${install_target}
            "
            ;;
        bun)
            sudo -u ubuntu bash -l -c "
                export BUN_INSTALL=\"/home/ubuntu/.bun\"
                export PATH=\"\$BUN_INSTALL/bin:\$PATH\"
                bun remove -g openclaw 2>/dev/null || true
                bun install -g ${install_target}
            "
            ;;
        source)
            local src_dir="/home/ubuntu/openclaw"
            if [ -d "$src_dir" ]; then
                log_info "Removing existing source directory"
                rm -rf "$src_dir"
            fi
            sudo -u ubuntu bash -l -c "
                export NVM_DIR=\"/home/ubuntu/.nvm\"
                [ -s \"\$NVM_DIR/nvm.sh\" ] && . \"\$NVM_DIR/nvm.sh\"
                nvm use $(config-get node-version)
                cd /home/ubuntu && git clone https://github.com/openclaw/openclaw.git
            "
            if [ -n "$version" ] && [ "$version" != "latest" ]; then
                sudo -u ubuntu bash -l -c "
                    export NVM_DIR=\"/home/ubuntu/.nvm\"
                    [ -s \"\$NVM_DIR/nvm.sh\" ] && . \"\$NVM_DIR/nvm.sh\"
                    nvm use $(config-get node-version)
                    cd /home/ubuntu/openclaw && git checkout ${version}
                "
            fi
            sudo -u ubuntu bash -l -c "
                export NVM_DIR=\"/home/ubuntu/.nvm\"
                [ -s \"\$NVM_DIR/nvm.sh\" ] && . \"\$NVM_DIR/nvm.sh\"
                nvm use $(config-get node-version)
                npm install -g pnpm && cd /home/ubuntu/openclaw && pnpm install && pnpm build
            "
            ;;
        *)
            log_error "Unknown install method: $install_method"
            return 1
            ;;
    esac

    update_openclaw_symlink

    local new_version
    new_version=$(get_installed_openclaw_version)
    if [ -z "$new_version" ]; then
        log_error "OpenClaw reinstall failed - command not found after reinstall"
        return 1
    fi

    log_info "OpenClaw reinstalled successfully: version $new_version"
    return 0
}

# Rate-limited to once per 24 h (via timestamp file) so frequent update-status
# calls don't hammer npm. Returns 0 if an update was installed, 1 otherwise.
check_and_update_openclaw() {
    local stamp_file="/home/ubuntu/.openclaw/.last-update-check"
    local now interval elapsed

    export OPENCLAW_UPDATE_RESTARTED="false"
    ensure_safe_temp_ancestors

    now=$(date +%s)
    interval=86400

    if [ -f "$stamp_file" ]; then
        local last_check
        last_check=$(tr -cd '0-9' < "$stamp_file" 2>/dev/null || echo "0")
        elapsed=$(( now - last_check ))
        if [ "$elapsed" -lt "$interval" ]; then
            log_debug "Last update check was ${elapsed}s ago - skipping (interval ${interval}s)"
            return 1
        fi
    fi

    if is_openclaw_update_in_progress; then
        log_info "OpenClaw update already in progress - skipping charm auto-update check"
        return 1
    fi

    # Write timestamp before the network call so a transient failure still
    # advances the clock and prevents a retry storm on the next hook run.
    mkdir -p /home/ubuntu/.openclaw
    echo "$now" > "$stamp_file"
    chown ubuntu:ubuntu "$stamp_file"

    local updated="false"
    local install_method
    install_method="$(config-get install-method)"

    # Also check for Node.js patch/minor updates within the configured major version
    if [ "$install_method" != "bun" ] && [ -d "/home/ubuntu/.nvm" ]; then
        local configured_node_major current_node latest_node
        configured_node_major="$(config-get node-version)"
        current_node="$(sudo -u ubuntu bash -l -c 'export NVM_DIR="/home/ubuntu/.nvm"; [ -s "$NVM_DIR/nvm.sh" ] && . "$NVM_DIR/nvm.sh"; node --version 2>/dev/null || echo unknown' 2>/dev/null | tail -1)"
        latest_node="$(sudo -u ubuntu bash -l -c "export NVM_DIR=\"/home/ubuntu/.nvm\"; [ -s \"\$NVM_DIR/nvm.sh\" ] && . \"\$NVM_DIR/nvm.sh\"; nvm ls-remote ${configured_node_major} 2>/dev/null | grep -oE 'v[0-9]+\.[0-9]+\.[0-9]+' | sort -V | tail -1" 2>/dev/null | tail -1)"

        if [ -n "$latest_node" ] && [ "$current_node" != "$latest_node" ]; then
            log_info "New Node.js v${configured_node_major}.x release available: ${latest_node} (installed: ${current_node}) - upgrading"
            if upgrade_nodejs >/dev/null; then
                reinstall_openclaw || log_warn "Failed to reinstall openclaw after Node.js upgrade"
                updated="true"
            else
                log_warn "Node.js auto-upgrade failed - continuing with OpenClaw check"
            fi
        fi
    fi

    log_info "Checking upstream for latest openclaw version"
    local latest_version
    latest_version=$(get_latest_openclaw_version)

    if [ -z "$latest_version" ]; then
        log_warn "Could not retrieve latest openclaw version from npm registry"
        [ "$updated" = "true" ] && return 0 || return 1
    fi

    local installed_version
    installed_version=$(get_installed_openclaw_version)

    log_info "Installed openclaw version: '${installed_version}', latest: '${latest_version}'"

    if [ "$installed_version" = "$latest_version" ]; then
        log_info "openclaw is already at the latest version (${latest_version})"
        [ "$updated" = "true" ] && return 0 || return 1
    fi

    log_info "New openclaw version available: ${latest_version} (installed: ${installed_version}) - upgrading"

    if [ "$install_method" != "source" ] && has_openclaw_resident_launcher; then
        if try_openclaw_self_update; then
            local new_version
            new_version=$(get_installed_openclaw_version)
            log_info "openclaw updated via native updater to version: ${new_version}"
            return 0
        fi
        log_warn "Falling back to package manager install for openclaw update"
        export OPENCLAW_UPDATE_RESTARTED="false"
    fi

    # Stop running OpenClaw services before replacing files on disk so dynamic
    # module/worker loads never hit ERR_MODULE_NOT_FOUND mid-install.
    stop_active_openclaw_services

    case "$install_method" in
        npm|pnpm)
            sudo -u ubuntu bash -l -c "
                export NVM_DIR=\"/home/ubuntu/.nvm\"
                [ -s \"\$NVM_DIR/nvm.sh\" ] && . \"\$NVM_DIR/nvm.sh\"
                nvm use $(config-get node-version)
                npm install -g openclaw@latest
            "
            ;;
        bun)
            sudo -u ubuntu bash -l -c "bun install -g openclaw@latest"
            ;;
        source)
            sudo -u ubuntu bash -l -c "
                export NVM_DIR=\"/home/ubuntu/.nvm\"
                [ -s \"\$NVM_DIR/nvm.sh\" ] && . \"\$NVM_DIR/nvm.sh\"
                nvm use $(config-get node-version)
                cd /home/ubuntu/openclaw && git fetch && git checkout main && git pull && pnpm install && pnpm build
            "
            ;;
        *)
            log_warn "Unknown install method '$install_method' - skipping auto-update"
            return 1
            ;;
    esac
    
    update_openclaw_symlink

    local new_version
    new_version=$(get_installed_openclaw_version)
    log_info "openclaw updated to version: ${new_version}"
    return 0
}

# Run command as ubuntu user with appropriate runtime environment (nvm or bun)
run_as_user() {
    local cmd="$1"
    sudo -u ubuntu bash -l -c "
        export NVM_DIR=\"/home/ubuntu/.nvm\"
        [ -s \"\$NVM_DIR/nvm.sh\" ] && . \"\$NVM_DIR/nvm.sh\" && nvm use default >/dev/null 2>&1
        export BUN_INSTALL=\"/home/ubuntu/.bun\"
        [ -d \"\$BUN_INSTALL/bin\" ] && export PATH=\"\$BUN_INSTALL/bin:\$PATH\"
        $cmd
    "
}

# Check if this node is paired and connected to the gateway
# Returns: 0 if paired and connected, 1 if not
is_node_paired() {
    local pid recent_errors node_id
    
    pid=$(pgrep -u ubuntu -f "openclaw-node" | head -1)
    if [ -z "$pid" ]; then
        log_debug "Node process is not running"
        return 1
    fi
    
    log_debug "Node process PID $pid is running"
    
    # Check for recent connection errors - use grep -E and count lines properly
    recent_errors=$(sudo -u ubuntu bash -l -c "journalctl --user -u openclaw-node.service --since '5 seconds ago' --no-pager 2>/dev/null" | grep -cE 'pairing required|connect failed|ECONNREFUSED' 2>/dev/null || echo "0")
    # Ensure recent_errors is a single integer
    recent_errors=$(echo "$recent_errors" | head -1 | tr -d '\n')
    
    if [ -n "$recent_errors" ] && [ "$recent_errors" -gt 0 ] 2>/dev/null; then
        log_debug "Node has recent connection errors ($recent_errors errors in last 5s)"
        return 1
    fi
    
    # Additional check: verify node is actually connected by checking for successful connection log
    if sudo -u ubuntu bash -l -c "journalctl --user -u openclaw-node.service --since '30 seconds ago' --no-pager 2>/dev/null" | grep -qE 'node host connected|gateway.*connected'; then
        log_debug "Node successfully connected to gateway"
        return 0
    fi
    
    log_debug "Node process stable and connected (no errors in last 5s)"
    return 0
}

check_gateway_connection() {
    local gateway_host gateway_port
    
    read -r _ gateway_host gateway_port _ <<< "$(get_gateway_info)"
    
    if [ -z "$gateway_host" ] || [ -z "$gateway_port" ]; then
        log_debug "Gateway info not available"
        return 1
    fi
    
    if timeout 3 bash -c "echo > /dev/tcp/$gateway_host/$gateway_port" 2>/dev/null; then
        log_debug "Gateway reachable at $gateway_host:$gateway_port"
        return 0
    else
        log_warn "Cannot reach Gateway at $gateway_host:$gateway_port"
        return 1
    fi
}
