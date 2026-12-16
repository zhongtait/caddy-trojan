#!/bin/bash
# EasyTrojan module: install.sh
# shellcheck shell=bash

do_install() (
    require_root
    ensure_install_dependencies
    local unit_file="${CADDY_UNIT_FILE:-/etc/systemd/system/caddy.service}"
    if [ -f "$CADDYFILE" ] && ! grep -qF '# Managed by EasyTrojan' "$CADDYFILE" 2>/dev/null; then
        if [ ! -f "$DOMAIN_FILE" ] || [ ! -f "$PASSWD_FILE" ]; then
            error "Existing Caddy configuration detected at $CADDYFILE. Back it up or remove it before installing EasyTrojan."
        fi
        warn "Adopting an existing EasyTrojan state without a management marker"
    fi
    if [ -f "$unit_file" ] && ! grep -qF 'Managed by EasyTrojan' "$unit_file" 2>/dev/null \
        && [ ! -f "$DOMAIN_FILE" ]; then
        error "Existing Caddy systemd unit detected. Refusing to overwrite it."
    fi
    prompt_password
    local check_port=""
    if check_cmd ss; then
        check_port=$(ss -Hlnp 'sport = :80 or sport = :443' 2>/dev/null | grep -v caddy || true)
    elif check_cmd lsof; then
        check_port=$(lsof -iTCP:80 -iTCP:443 -sTCP:LISTEN 2>/dev/null | awk 'NR > 1 && $1 != "caddy"' || true)
    fi
    if [ -n "${check_port}" ]; then
        error "Port 80 or 443 is already in use by another process:\n$check_port"
    fi

    prompt_domain
    prompt_outbound_ip_priority
    if [ -n "${ws_path:-}" ]; then
        ws_path=$(normalize_ws_path "$ws_path")
    fi

    info "Detecting server IP..."
    local address_ip site_domain
    address_ip=$(detect_public_ip) || error "Failed to detect public IPv4. Check network connectivity."
    info "Server IP: $address_ip"
    site_domain="$caddy_domain"

    if [ "${skip_domain_check:-0}" = "1" ]; then
        warn "Skipping domain resolution check for ${site_domain}"
    else
        # Resolve once and reuse for both the empty check and the match check;
        # resolve_domain_ipv4_list may run dig/getent/host/python/ping in turn.
        local resolved_ips="" matched=0 ip
        resolved_ips=$(resolve_domain_ipv4_list "$site_domain")
        [ -n "$resolved_ips" ] || error "Failed to resolve domain '$site_domain'"
        while IFS= read -r ip; do
            [ "$ip" = "$address_ip" ] && { matched=1; break; }
        done <<< "$resolved_ips"
        if [ "$matched" != "1" ]; then
            error "Domain '$site_domain' does not resolve to this server ($address_ip). Seen: $(printf '%s' "$resolved_ips" | tr '\n' ' ')\n(If using Cloudflare CDN / proxy, pass --skip-domain-check)"
        fi
        info "Domain verified: $site_domain -> $address_ip"
    fi

    tls_mode=$(normalize_tls_mode "${tls_mode:-$(read_tls_mode)}")
    if [ "$tls_mode" = origin ]; then
        if [ -n "${origin_cert_src:-}" ] || [ -n "${origin_key_src:-}" ]; then
            [ -n "${origin_cert_src:-}" ] || error "origin mode requires --origin-cert PATH"
            [ -n "${origin_key_src:-}" ] || error "origin mode requires --origin-key PATH"
        else
            origin_cert_src="$ORIGIN_CERT_DEFAULT"
            origin_key_src="$ORIGIN_KEY_DEFAULT"
        fi
        validate_origin_material "$origin_cert_src" "$origin_key_src"
    fi

    info "Ensure cloud security group / firewall allows inbound TCP 80 and 443 from the public Internet (ACME needs 80)."
    local candidate
    candidate=$(mktemp "${CADDY_BIN}.new.XXXXXX")
    trap 'rm -f -- "$candidate"' EXIT
    CADDY_BIN="$candidate" download_caddy
    "$candidate" version >/dev/null || error "Downloaded Caddy binary failed its version check"

    if ! id caddy &>/dev/null; then
        groupadd --system caddy
        useradd --system -g caddy -s "$(command -v nologin || echo /usr/sbin/nologin)" -d /var/lib/caddy -M caddy 2>/dev/null \
            || useradd --system -g caddy -s "$(command -v nologin || echo /usr/sbin/nologin)" caddy
    fi
    enable_bbr
    write_camouflage_site

    # Apply optional sysctl tuning before Caddy creates its listening sockets.
    # In particular, somaxconn is consumed by listen(2) and changing it after
    # the service starts would leave the current listener at the old cap.
    if [ "${tune_system:-0}" = "1" ]; then
        apply_sysctl_limits \
            || error "Optional system tuning failed; Caddy was not started. Inspect the reported sysctl values."
    else
        info "Skipping global sysctl tuning (use --tune-system to enable)"
    fi

    if check_cmd ip && ip link show lo 2>/dev/null | grep -q DOWN; then
        ip link set lo up || true
    fi

    with_config_lock _activate_caddy_install "$site_domain" "$candidate" "$unit_file"
    ok "Caddy binary installed: $("$CADDY_BIN" version | awk '{print $1}')"
    setup_renew_timer

    info "Verifying installation..."
    sleep 2
    local check_http
    check_http=$(curl -sL --max-time 10 "https://${site_domain}" -k 2>/dev/null | head -c 400 || true)
    if echo "$check_http" | grep -qiE "it-tools|ByteDeck|IT Tools"; then
        ok "HTTPS verification passed"
    else
        warn "HTTPS check inconclusive. Ensure TCP 80/443 are open."
        warn "Verify by visiting: https://${site_domain}"
    fi

    install_self
    ok "Management command installed: easytrojan / easytrojan.sh"
    local share_link active_ws_path
    active_ws_path=$(read_ws_path)
    share_link=$(build_share_link "$site_domain" "$trojan_passwd" "ws" "" 443 "" "$active_ws_path")

    echo ""
    echo -e "${GREEN}╔══════════════════════════════════════════════════════════════╗${NC}"
    echo -e "${GREEN}║         EasyTrojan Installed Successfully!                  ║${NC}"
    echo -e "${GREEN}╠══════════════════════════════════════════════════════════════╣${NC}"
    echo -e "${GREEN}║${NC}  Address  : ${CYAN}${site_domain}${NC}"
    echo -e "${GREEN}║${NC}  Outbound : ${CYAN}${outbound_ip_priority}${NC}"
    echo -e "${GREEN}║${NC}  Port     : ${CYAN}443${NC}"
    echo -e "${GREEN}║${NC}  Password : ${CYAN}${trojan_passwd}${NC}"
    echo -e "${GREEN}║${NC}  ALPN     : ${CYAN}http/1.1 only${NC}  ${YELLOW}(WebSocket)${NC}"
    echo -e "${GREEN}║${NC}  Transport: ${CYAN}websocket${NC}  (path: ${active_ws_path})"
    echo -e "${GREEN}║${NC}  TLS mode : ${CYAN}$(read_tls_mode)${NC}  (easytrojan cert status)"
    echo -e "${GREEN}╠══════════════════════════════════════════════════════════════╣${NC}"
    echo -e "${GREEN}║${NC}  Manage   : systemctl {start|stop|restart|status} caddy"
    echo -e "${GREEN}║${NC}  Logs     : journalctl -u caddy --no-pager -n 50"
    echo -e "${GREEN}║${NC}  Config   : ${CADDYFILE}"
    echo -e "${GREEN}║${NC}  Update   : easytrojan update"
    echo -e "${GREEN}║${NC}  Status   : easytrojan status"
    echo -e "${GREEN}║${NC}  Renew    : easytrojan renew   # or renew --force"
    echo -e "${GREEN}╠══════════════════════════════════════════════════════════════╣${NC}"
    echo -e "${GREEN}║${NC}  ${YELLOW}Share Link:${NC}"
    echo -e "${GREEN}║${NC}  ${CYAN}${share_link}${NC}"
    echo -e "${GREEN}║${NC}  ${YELLOW}Client:${NC} ALPN=http/1.1; SNI/Host=domain; path=${active_ws_path}"
    echo -e "${GREEN}╚══════════════════════════════════════════════════════════════╝${NC}"
    echo ""
)

# The caller holds the config lock until both readiness checks have passed.
_activate_caddy_install() (
    local site_domain="$1" candidate="$2" unit_file="$3"
    local backup previous_domain path index dir user_record was_active=0 restore=0 service_changed=0
    local -a files=("$CADDY_BIN" "$unit_file" "$CADDYFILE" "${CADDYFILE}.bak"
        "$DOMAIN_FILE" "$PASSWD_FILE" "$OUTBOUND_IP_PRIORITY_FILE" "$MANAGED_MARKER"
        "$TLS_MODE_FILE" "$TLS_CERT_FILE_REC" "$TLS_KEY_FILE_REC"
        "$ORIGIN_CERT_DEFAULT" "$ORIGIN_KEY_DEFAULT"
        "${CADDY_DATA_MARKER:-$CADDY_DATA_DIR/.easytrojan-managed}")
    local -a moved_cert_dirs=()
    if [ -n "${WS_PATH_FILE:-}" ]; then
        files+=("$WS_PATH_FILE")
    fi
    # A failed candidate can persist its new user before readiness fails. Keep
    # existing users' traffic records intact, but remove this newly created key.
    user_record="${CADDY_DATA_DIR}/trojan/$(password_key "$trojan_passwd")"
    if [ ! -e "$user_record" ] && [ ! -L "$user_record" ]; then
        files+=("$user_record")
    fi
    previous_domain=$(read_installed_domain 2>/dev/null || true)
    if systemctl is-active --quiet caddy 2>/dev/null; then
        was_active=1
    fi
    backup=$(mktemp -d "${CADDY_BIN}.backup.XXXXXX")

    # shellcheck disable=SC2329  # invoked by the EXIT trap
    finish_caddy_install() {
        local failed=0
        if [ "$restore" = 1 ]; then
            warn "Installation failed. Restoring previous Caddy files..."
            if [ "$service_changed" = 1 ]; then
                systemctl stop caddy.service || failed=1
            fi
            for index in "${!files[@]}"; do
                path=${files[$index]}
                if [ -e "$backup/$index" ] || [ -L "$backup/$index" ]; then
                    mv -fT -- "$backup/$index" "$path" || failed=1
                else
                    rm -f -- "$path" || failed=1
                fi
            done
            for dir in "${moved_cert_dirs[@]}"; do
                if [ -d "$CADDY_DATA_DIR/$dir" ]; then
                    mv -T -- "$CADDY_DATA_DIR/$dir" "$backup/failed-$dir" || failed=1
                fi
                if [ -d "$backup/$dir" ]; then
                    mv -T -- "$backup/$dir" "$CADDY_DATA_DIR/$dir" || failed=1
                fi
            done
            systemctl daemon-reload || failed=1
            if [ "$service_changed" = 1 ] && [ "$was_active" = 1 ]; then
                systemctl restart caddy.service && wait_for_admin_api || failed=1
            fi
        fi
        if [ "$failed" = 1 ]; then
            warn "Caddy recovery incomplete. Inspect $backup and journalctl -u caddy"
        else
            rm -rf -- "$backup"
        fi
    }
    trap finish_caddy_install EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    for index in "${!files[@]}"; do
        path=${files[$index]}
        if [ -e "$path" ] || [ -L "$path" ]; then
            cp -a -- "$path" "$backup/$index"
        fi
    done
    restore=1
    if [ "$tls_mode" = origin ]; then
        copy_origin_material "$origin_cert_src" "$origin_key_src"
        persist_tls_config origin "$ORIGIN_CERT_DEFAULT" "$ORIGIN_KEY_DEFAULT"
    else
        persist_tls_config auto
    fi
    _persist_password "$trojan_passwd"
    info "Validating Caddyfile with the downloaded binary..."
    CADDY_BIN="$candidate" _generate_caddyfile "$site_domain"
    write_caddy_unit

    # Only a change of domain requires stopping the old writer before moving
    # its certificate storage. A same-domain reinstall needs a single restart.
    if [ "$previous_domain" != "$site_domain" ] && \
        { [ -d "$CADDY_DATA_DIR/certificates" ] || [ -d "$CADDY_DATA_DIR/acme" ]; }; then
        if [ "$was_active" = 1 ]; then
            service_changed=1
            systemctl stop caddy.service
        fi
        for dir in certificates acme; do
            if [ -d "$CADDY_DATA_DIR/$dir" ]; then
                mv -T -- "$CADDY_DATA_DIR/$dir" "$backup/$dir"
            fi
            moved_cert_dirs+=("$dir")
        done
    fi
    ensure_cert_storage
    mv -fT -- "$candidate" "$CADDY_BIN"
    systemctl daemon-reload
    service_changed=1
    systemctl restart caddy.service
    wait_for_admin_api || error "Caddy API not responding. Check: journalctl -u caddy --no-pager -n 20"
    assert_admin_local_only
    if [ "$tls_mode" = origin ]; then
        info "Origin cert expires: $(openssl x509 -enddate -noout -in "$ORIGIN_CERT_DEFAULT" | cut -d= -f2 || echo unknown)"
    else
        info "Obtaining SSL certificate (this may take up to 2 minutes)..."
        local count=0
        until find_domain_certificate "$site_domain" >/dev/null; do
            [ "$count" -lt 40 ] || error "Certificate application failed for ${site_domain} after 120s. Check DNS, ports 80/443 and journalctl -u caddy."
            count=$((count + 1))
            sleep 3
        done
        ok "SSL certificate ready for ${site_domain}"
    fi
    systemctl enable caddy.service &>/dev/null
    restore=0
)
