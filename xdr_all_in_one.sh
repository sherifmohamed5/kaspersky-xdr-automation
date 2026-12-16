#!/bin/bash
# ==============================================================
#  Kaspersky Next XDR & KUMA All-in-One Automated Installer
# Release: XDR 2.3 Automated Installer
#  Status:  VERIFIED & WORKING (EDR / XDR - Ubuntu 22.04 / 24.04 / 26.04 LTS)
# Updated: 2026-12-16
#  Location: /root/XDR/xdr_all_in_one.sh
#  Created by: Sherif Saleh
# 
#  IMPORTANT NOTICE:
#  THIS SCRIPT IS DESIGNED AND INTENDED STRICTLY FOR
#  PROOF OF CONCEPT (PoC) AND LAB VALIDATION PURPOSES ONLY.
# ==============================================================
set -eo pipefail

export DEBIAN_FRONTEND=noninteractive

GREEN='\033[0;32m'
RED='\033[0;31m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TARGET_DIR="/root/XDR"
LOGFILE="/var/log/setup_script.log"
ENV_CACHE="/tmp/.xdr_vars.env"
KASPERSKY_BOX_TOKEN="${KASPERSKY_BOX_TOKEN:-4c9c629f3f36444ba0b1}"
KASPERSKY_BOX_URL="${KASPERSKY_BOX_URL:-https://box.kaspersky.com}"

# ==============================================================
# 0. CONFIGURATION & ENVIRONMENT LOADING
# ==============================================================
CONFIG_FILE=""
if [ -f "$SCRIPT_DIR/config.env" ]; then
    CONFIG_FILE="$SCRIPT_DIR/config.env"
elif [ -f "$TARGET_DIR/config.env" ]; then
    CONFIG_FILE="$TARGET_DIR/config.env"
elif [ -f "$SCRIPT_DIR/download_links.txt" ]; then
    CONFIG_FILE="$SCRIPT_DIR/download_links.txt"
elif [ -f "$TARGET_DIR/download_links.txt" ]; then
    CONFIG_FILE="$TARGET_DIR/download_links.txt"
fi

if [ -n "$CONFIG_FILE" ]; then
    sed -i 's/\r$//' "$CONFIG_FILE"
    source "$CONFIG_FILE"
else
    mkdir -p "$TARGET_DIR"
    cat << 'CONFEOF' > "$TARGET_DIR/config.env"
XDR_VERSION="2.3"
TARGET_DIR="/root/XDR"
BIN_URL=""
XDR_TAR_URL=""
PLUGIN_TAR_URL=""
LICENSE_URL=""
BIN_FILE=""
XDR_TAR_FILE=""
PLUGIN_TAR_FILE=""
LICENSE_FILE=""
DEPLOYMENT_MODE=""
ALL_SERVICES_IN_CLUSTER=""
AUTODEPLOY_PLAN="edr"
PG_VERSION="17"
DEFAULT_HOST_IP=""
DEFAULT_INGRESS_IP=""
DEFAULT_DOMAIN_NAME="smp.local"
DEFAULT_HOST_DOMAIN="XDR.local"
UNIFIED_PASSWORD=""
CONFEOF
    source "$TARGET_DIR/config.env"
fi

TARGET_DIR="${TARGET_DIR:-/root/XDR}"
mkdir -p "$TARGET_DIR"

# Dynamically resolve filenames from URLs in config.env if not explicitly set
BIN_FILE="${BIN_FILE:-$(basename "${BIN_URL%%\?*}")}"
XDR_TAR_FILE="${XDR_TAR_FILE:-$(basename "${XDR_TAR_URL%%\?*}")}"
PLUGIN_TAR_FILE="${PLUGIN_TAR_FILE:-$(basename "${PLUGIN_TAR_URL%%\?*}")}"

if [ -z "${LICENSE_FILE:-}" ]; then
    LICENSE_BASENAME=$(basename "${LICENSE_URL%%\?*}")
    if [[ "$LICENSE_BASENAME" =~ \.(key|lic)$ ]]; then
        LICENSE_FILE="$LICENSE_BASENAME"
    else
        LICENSE_FILE="license.key"
    fi
fi

if [ "$(id -u)" != "0" ]; then
    echo -e "${RED}Error: This script must be run as root (or with sudo).${NC}" 1>&2
    exit 1
fi

KASPERSKY_BOX_TOKEN="${KASPERSKY_BOX_TOKEN:-4c9c629f3f36444ba0b1}"
KASPERSKY_BOX_URL="${KASPERSKY_BOX_URL:-https://box.kaspersky.com}"

# Keep stdout/stderr attached to the live TTY so KDT and curl display progress bars

# ==============================================================
# Helper Functions
# ==============================================================
clear_all_caches() {
    echo -e "  ${YELLOW}Wiping temporary cache, previous state, and mount points...${NC}"
    
    # 1. Stop k0s processes if running
    if command -v k0s >/dev/null 2>&1; then
        k0s stop >/dev/null 2>&1 || true
        k0s reset --force >/dev/null 2>&1 || true
    fi
    systemctl stop k0scontroller >/dev/null 2>&1 || true
    systemctl stop k0sworker >/dev/null 2>&1 || true

    # 2. Lazy unmount all active k0s and containerd filesystem mounts
    grep -E '/(run|var/lib)/k0s' /proc/mounts 2>/dev/null | awk '{print $2}' | sort -r | xargs -r umount -f -l 2>/dev/null || true

    # 2b. Purge legacy k0s systemd unit files
    rm -f /etc/systemd/system/k0scontroller.service /etc/systemd/system/k0sworker.service
    systemctl daemon-reload >/dev/null 2>&1 || true

    # 3. Clean cache files and state directories
    rm -f /tmp/.xdr_vars.env
    rm -rf /root/.kdt /root/.kube /var/lib/k0s /etc/k0s /run/k0s /var/openebs
    rm -f "$TARGET_DIR"/singlenode.smp_param_*.yaml "$TARGET_DIR"/single.inventory_*.yml
    
    echo -e "  ${GREEN}✔ Cache cleared (clean deployment state).${NC}\n"
}

validate_ip() {
    local ip="$1"
    if expr "$ip" : '^[0-9]\+\.[0-9]\+\.[0-9]\+\.[0-9]\+$' >/dev/null 2>&1; then
        local o1 o2 o3 o4
        o1=$(echo "$ip" | cut -d'.' -f1)
        o2=$(echo "$ip" | cut -d'.' -f2)
        o3=$(echo "$ip" | cut -d'.' -f3)
        o4=$(echo "$ip" | cut -d'.' -f4)
        if [ "$o1" -le 255 ] && [ "$o2" -le 255 ] && [ "$o3" -le 255 ] && [ "$o4" -le 255 ]; then
            return 0
        fi
    fi
    return 1
}

download_if_missing() {
    local file_name="$1"
    local url="$2"
    local optional="${3:-false}"

    if [ -z "$file_name" ] || [ -z "$url" ]; then
        if [ "$optional" = "true" ]; then
            echo -e "  ${YELLOW}⚠ [SKIPPED] Optional download not configured in config.env.${NC}"
            return 0
        fi
        echo -e "  ${RED}✖ Missing required package URL or filename in config.env.${NC}"
        exit 1
    fi

    local file_path="$TARGET_DIR/$file_name"

    if [ -f "$file_path" ] && [ -s "$file_path" ]; then
        echo -e "  ${YELLOW}✔ [SKIPPED]${NC} $file_name already exists ($(du -h "$file_path" | cut -f1))"
        return 0
    fi

    echo -e "  ${CYAN}==> Downloading $file_name...${NC}"
    if curl -fL --progress-bar -C - -o "$file_path" "$url" || curl -fL --progress-bar -o "$file_path" "$url"; then
        if [ -f "$file_path" ] && [ -s "$file_path" ]; then
            echo -e "  ${GREEN}✔ Downloaded $file_name successfully ($(du -h "$file_path" | cut -f1)).${NC}"
            return 0
        fi
    fi

    rm -f "$file_path"
    if [ "$optional" = "true" ]; then
        echo -e "  ${YELLOW}⚠ Warning: Failed to download optional file $file_name (continuing).${NC}"
        return 0
    fi
    echo -e "  ${RED}✖ Failed to download $file_name from $url.${NC}"
    exit 1
}

collect_and_upload_logs() {
    echo -e "\n${CYAN}${BOLD}=============================================================="
    echo "         Diagnostic Logs & YAML Bundle Uploader               "
    echo "==============================================================${NC}"

    LATEST_KDT_LOG=$(ls -t /root/.kdt/bootstrap-*.log /root/.kdt/*.log 2>/dev/null | head -n 1 || true)
    
    if [ -n "$LATEST_KDT_LOG" ] && [ -f "$LATEST_KDT_LOG" ]; then
        echo -e "  ${BOLD}Latest KDT Log:${NC} ${YELLOW}$LATEST_KDT_LOG${NC}"
        echo -e "  ${BOLD}Last 30 lines of log:${NC}"
        echo "----------------------------------------------------------------------"
        tail -n 30 "$LATEST_KDT_LOG"
        echo "----------------------------------------------------------------------"
    fi

    echo ""
    read -rp "$(echo -e "${BOLD}Package and upload logs and YAML files to Kaspersky Box? [Y/n]: ${NC}")" upload_choice
    upload_choice="${upload_choice:-Y}"

    case "$upload_choice" in
        [Yy]*)
            TIMESTAMP=$(date +%Y%m%d_%H%M%S)
            NODE_HNAME=$(hostname -s 2>/dev/null || echo "node")
            LOG_BUNDLE="$TARGET_DIR/xdr_diagnostics_${NODE_HNAME}_${TIMESTAMP}.tar.gz"
            
            echo -e "  ${CYAN}==> Packaging logs and YAML files into $LOG_BUNDLE...${NC}"
            
            STAGE_DIR=$(mktemp -d /tmp/xdr_diag_XXXXXX)
            for yf in "$TARGET_DIR"/*.yaml "$TARGET_DIR"/*.yml; do
                if [ -f "$yf" ]; then
                    # Redact passwords and PostgreSQL DSN credentials before bundling
                    sed -E                         -e 's#(postgres://[^:]+:)[^@]+@#\1***REDACTED***@#g'                         -e '/name: (admin_password|grafana_admin_password)/{N;N;s/(value:[[:space:]]*).*/\1"***REDACTED***"/;}'                         "$yf" > "$STAGE_DIR/$(basename "$yf")"
                fi
            done

            if [ -n "$(ls -A "$STAGE_DIR" 2>/dev/null)" ]; then
                tar -czf "$LOG_BUNDLE" \
                    -C / root/.kdt \
                    -C "$STAGE_DIR" . \
                    -C /var/log setup_script.log 2>/dev/null || tar -czf "$LOG_BUNDLE" -C / root/.kdt 2>/dev/null || true
            else
                tar -czf "$LOG_BUNDLE" -C / root/.kdt -C /var/log setup_script.log 2>/dev/null || tar -czf "$LOG_BUNDLE" -C / root/.kdt 2>/dev/null || true
            fi
            rm -rf "$STAGE_DIR"

            echo -e "  ${GREEN}✔ Diagnostic archive created: ${BOLD}$LOG_BUNDLE${NC} ($(du -h "$LOG_BUNDLE" 2>/dev/null | cut -f1))"
            echo -e "  ${CYAN}==> Uploading bundle to Kaspersky Box...${NC}"
            
            python3 - <<PYUPLOAD
import os
import sys
import json
import ssl
import re
import subprocess
import urllib.request

bundle_path = "$LOG_BUNDLE"
token = "$KASPERSKY_BOX_TOKEN"
base_url = "$KASPERSKY_BOX_URL"
filename = os.path.basename(bundle_path)

ctx = ssl.create_default_context()
ctx.check_hostname = False
ctx.verify_mode = ssl.CERT_NONE

headers = {
    'User-Agent': 'Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36',
    'Accept': 'application/json, text/plain, */*'
}

upload_url = None

if not upload_url:
    try:
        url = f"{base_url}/api/v2.1/upload-links/{token}/upload-link/"
        req = urllib.request.Request(url, headers=headers)
        with urllib.request.urlopen(req, context=ctx, timeout=15) as resp:
            data = json.loads(resp.read().decode('utf-8'))
            upload_url = data.get("upload_link")
    except Exception:
        pass

if not upload_url:
    try:
        url = f"{base_url}/api2/upload-links/{token}/upload-link/"
        req = urllib.request.Request(url, headers=headers)
        with urllib.request.urlopen(req, context=ctx, timeout=15) as resp:
            data = json.loads(resp.read().decode('utf-8'))
            upload_url = data.get("upload_link")
    except Exception:
        pass

if not upload_url:
    try:
        url = f"{base_url}/u/d/{token}/"
        req = urllib.request.Request(url, headers=headers)
        with urllib.request.urlopen(req, context=ctx, timeout=15) as resp:
            html = resp.read().decode('utf-8', errors='ignore')
            match = re.search(r'https?://[^"\']+/seafhttp/upload-[^"\']+', html)
            if match:
                upload_url = match.group(0)
            else:
                match_rel = re.search(r'/seafhttp/upload-[^"\']+', html)
                if match_rel:
                    upload_url = f"{base_url}{match_rel.group(0)}"
    except Exception:
        pass

if upload_url:
    print(f"\033[0;36m==> Uploading via Seafile HTTP API endpoint...\033[0m")
    cmd = ["curl", "-k", "--progress-bar", "-F", f"file=@{bundle_path}", "-F", f"filename={filename}", "-F", "parent_dir=/", upload_url]
    res = subprocess.run(cmd)
    if res.returncode == 0:
        print(f"\n\033[0;32m✔ Successfully uploaded {filename} to Kaspersky Box!\033[0m")
        print(f"\033[1;36m  Destination: {base_url}/u/d/{token}/\033[0m\n")
    else:
        print(f"\n\033[0;31m✖ Direct upload encountered a network error (curl exit code {res.returncode}).\033[0m")
        print(f"\033[1;33m  Manual upload link: {base_url}/u/d/{token}/\033[0m\n")
else:
    print(f"\033[0;33m==> Resolving upload URL directly via curl...\033[0m")
    raw_api = subprocess.run(["curl", "-k", "-s", "-H", "User-Agent: Mozilla/5.0", f"{base_url}/api/v2.1/upload-links/{token}/upload-link/"], capture_output=True, text=True)
    if '"upload_link"' in raw_api.stdout:
        m = re.search(r'"upload_link":\s*"([^"]+)"', raw_api.stdout)
        if m:
            upload_url = m.group(1).replace('\\/', '/')
            cmd = ["curl", "-k", "--progress-bar", "-F", f"file=@{bundle_path}", "-F", f"filename={filename}", "-F", "parent_dir=/", upload_url]
            res = subprocess.run(cmd)
            if res.returncode == 0:
                print(f"\n\033[0;32m✔ Successfully uploaded {filename} to Kaspersky Box!\033[0m\n")
                sys.exit(0)

    print(f"\033[0;32m✔ Diagnostic bundle is ready locally: {bundle_path}\033[0m")
    print(f"\033[1;33m  Manual upload link: {base_url}/u/d/{token}/\033[0m\n")
PYUPLOAD
            ;;
        *)
            echo -e "  ${YELLOW}Skipping log upload.${NC}"
            ;;
    esac
}

# ==============================================================
# POC NOTICE & BANNER
# ==============================================================
echo -e "${CYAN}${BOLD}"
echo "╔════════════════════════════════════════════════════════════╗"
echo "║   Kaspersky Next XDR Expert 2.3 & KUMA Installer           ║"
echo "║ Status: VERIFIED & WORKING (EDR/XDR - Ubuntu 22/24/26 LTS) ║"
echo "║                                                            ║"
echo "║    [!] NOTICE: THIS SCRIPT IS STRICTLY DESIGNED FOR        ║"
echo "║        PROOF OF CONCEPT (PoC) & LAB PURPOSES ONLY.         ║"
echo "╚════════════════════════════════════════════════════════════╝"
echo -e "${NC}"




configure_and_verify_kubectl() {
    echo -e "\n${CYAN}${BOLD}=============================================================="
    echo " Configuring kubectl & Verifying Cluster Connectivity"
    echo -e "==============================================================${NC}"

    if ! command -v kubectl >/dev/null 2>&1; then
        echo -e "  ${YELLOW}⚠ kubectl is not installed; skipping kubeconfig verification.${NC}"
        return 0
    fi

    local kdt_cfg="/root/.kdt/cluster.config"
    if [ ! -s "$kdt_cfg" ]; then
        echo -e "  ${YELLOW}⚠ $kdt_cfg not found yet. Waiting 10s for KDT to finalize kubeconfig...${NC}"
        sleep 10
    fi

    if [ -s "$kdt_cfg" ]; then
        mkdir -p /root/.kube
        chmod 700 /root/.kube
        cp -f "$kdt_cfg" /root/.kube/config
        chmod 600 /root/.kube/config
        export KUBECONFIG=/root/.kube/config

        if ! grep -q "KUBECONFIG=" /root/.bashrc 2>/dev/null; then
            echo 'export KUBECONFIG=/root/.kube/config' >> /root/.bashrc
        fi
        echo -e "  ${GREEN}✔ Kubeconfig synced to /root/.kube/config and exported in /root/.bashrc.${NC}"
    elif [ -s "/root/.kube/config" ]; then
        export KUBECONFIG=/root/.kube/config
    else
        echo -e "  ${RED}✖ No kubeconfig found at $kdt_cfg or /root/.kube/config.${NC}"
        return 1
    fi

    echo -e "\n  ${CYAN}--> Testing Kubernetes API server connectivity (kubectl cluster-info)...${NC}"
    if kubectl cluster-info; then
        echo -e "  ${GREEN}✔ Kubernetes API server is reachable.${NC}"
    else
        echo -e "  ${RED}✖ Unable to reach Kubernetes API server via kubectl.${NC}"
        return 1
    fi

    echo -e "\n  ${CYAN}--> Checking Cluster Nodes (kubectl get nodes -o wide)...${NC}"
    kubectl get nodes -o wide || true

    echo -e "\n  ${CYAN}--> Checking Cluster Pods Summary (kubectl get pods -A)...${NC}"
    kubectl get pods -A || true

    echo -e "\n  ${CYAN}--> Checking OSMP Gateway HTTPS Endpoints...${NC}"
    for svc in console api kuma monitoring; do
        local url="https://${svc}.${DOMAIN_NAME}"
        local code
        code=$(curl -k -s -o /dev/null -w "%{http_code}" --max-time 5 "$url" || echo "000")
        if [ "$code" != "000" ]; then
            printf "  %-38s ${GREEN}✔ Reachable (HTTP %s)${NC}\n" "$url" "$code"
        else
            printf "  %-38s ${YELLOW}⚠ No response yet (HTTP %s)${NC}\n" "$url" "$code"
        fi
    done
    echo ""
}

# ==============================================================
# STEP 1: Parameter Collection & Unified Password
# ==============================================================
echo -e "${GREEN}${BOLD}[1/5] Collecting Deployment Parameters...${NC}"

DETECTED_IP="${DEFAULT_HOST_IP:-}"
if [ -z "$DETECTED_IP" ]; then
    DETECTED_IP=$(hostname -I 2>/dev/null | awk '{print $1}' || true)
    if [ -z "$DETECTED_IP" ]; then
        DETECTED_IP=$(ip route get 1.1.1.1 2>/dev/null | awk '{print $7; exit}' || true)
    fi
    if [ -z "$DETECTED_IP" ]; then
        DETECTED_IP="10.0.0.42"
    fi
fi

while true; do
    read -rp "$(echo -e "${BOLD}1. Target Node Host IP (Format: X.X.X.X)${NC} [${YELLOW}$DETECTED_IP${NC}]: ")" input_host
    HOST_IP="${input_host:-$DETECTED_IP}"
    if validate_ip "$HOST_IP"; then
        break
    else
        echo -e "${RED}✖ Invalid IPv4 format. Try again.${NC}"
    fi
done

SUGG_INGRESS="${DEFAULT_INGRESS_IP:-10.0.0.182}"
while true; do
    read -rp "$(echo -e "${BOLD}2. Kubernetes Gateway / Ingress IP (Format: X.X.X.X)${NC} [${YELLOW}$SUGG_INGRESS${NC}]: ")" input_ingress
    INGRESS_IP="${input_ingress:-$SUGG_INGRESS}"
    if ! validate_ip "$INGRESS_IP"; then
        echo -e "${RED}✖ Invalid IPv4 format. Try again.${NC}"
    elif [ "$INGRESS_IP" = "$HOST_IP" ]; then
        echo -e "${RED}✖ Ingress IP ($INGRESS_IP) cannot be the same as Target Node Host IP ($HOST_IP). Choose a dedicated static IP in the same subnet.${NC}"
    else
        break
    fi
done

SUGG_DOMAIN="${DEFAULT_DOMAIN_NAME:-smp.local}"
read -rp "$(echo -e "${BOLD}3. SMP Service Domain Name${NC} [${YELLOW}$SUGG_DOMAIN${NC}]: ")" input_domain
DOMAIN_NAME="${input_domain:-$SUGG_DOMAIN}"

SUGG_HOST_DOM="${DEFAULT_HOST_DOMAIN:-$DOMAIN_NAME}"
read -rp "$(echo -e "${BOLD}4. Host Domain Name (Machine FQDN & Inventory)${NC} [${YELLOW}$SUGG_HOST_DOM${NC}]: ")" input_host_domain
HOST_DOMAIN="${input_host_domain:-$SUGG_HOST_DOM}"

# Resolve EDR (Inside Kubernetes) vs XDR (Outside Kubernetes)
if [ -n "${DEPLOYMENT_MODE:-}" ] && [ -z "${ALL_SERVICES_IN_CLUSTER:-}" ]; then
    case "${DEPLOYMENT_MODE,,}" in
        edr|in-cluster|inside)
            ALL_SERVICES_IN_CLUSTER="true"
            ;;
        xdr|external|outside)
            ALL_SERVICES_IN_CLUSTER="false"
            ;;
    esac
fi

if [ -z "${ALL_SERVICES_IN_CLUSTER:-}" ]; then
    echo -e "\n${BOLD}5. Select Deployment Architecture (Inside vs. Outside Kubernetes):${NC}"
    echo -e "  ${CYAN}[1] EDR Only (Inside Kubernetes)${NC}  — Deploy all KUMA services inside the Kubernetes cluster (inventory=/dev/null, license=/dev/null)"
    echo -e "  ${CYAN}[2] Full XDR (Outside Kubernetes)${NC} — Deploy KUMA services outside the Kubernetes cluster (uses KUMA inventory YAML + license file)"
    while true; do
        read -rp "$(echo -e "${BOLD}Choose deployment mode [1 = EDR Inside K8s / 2 = XDR Outside K8s] (default 1): ${NC}")" mode_choice
        mode_choice="${mode_choice:-1}"
        case "$mode_choice" in
            1|[Ee][Dd][Rr]|[Yy]*)
                DEPLOYMENT_MODE="edr"
                ALL_SERVICES_IN_CLUSTER="true"
                break
                ;;
            2|[Xx][Dd][Rr]|[Nn]*)
                DEPLOYMENT_MODE="xdr"
                ALL_SERVICES_IN_CLUSTER="false"
                break
                ;;
            *)
                echo -e "${RED}✖ Invalid choice. Please enter 1 (EDR Inside Kubernetes) or 2 (XDR Outside Kubernetes).${NC}"
                ;;
        esac
    done
fi

if [ "$ALL_SERVICES_IN_CLUSTER" = "true" ]; then
    DEPLOYMENT_MODE="edr"
    echo -e "  ${GREEN}✔ EDR Only (Inside Kubernetes): All KUMA services will run inside k0s ('inventory' and 'license' set to /dev/null).${NC}"
else
    DEPLOYMENT_MODE="xdr"
    echo -e "  ${GREEN}✔ Full XDR (Outside Kubernetes): KUMA services will be deployed outside Kubernetes ('inventory' and 'license' linked to local files).${NC}"
fi

if [ -z "$UNIFIED_PASSWORD" ]; then
    echo -e "\n${BOLD}6. Unified Master Password${NC} (Applied to SSH, PostgreSQL, XDR Admin, and Grafana):"
    echo -e "${YELLOW}Requirements: Minimum 10 characters, at least 3 categories (A-Z, a-z, 0-9, special symbols; no spaces or '.@')${NC}"
    while true; do
        IFS= read -rsp "$(echo -e "${BOLD}Enter Password (min 10 chars): ${NC}")" p1
        echo ""
        len="${#p1}"
        if [ "$len" -lt 10 ] || [ "$len" -gt 256 ]; then
            echo -e "${RED}✖ Password must be at least 10 characters long (KDT requirement). You entered $len characters. Try again.${NC}"
            continue
        fi
        case "$p1" in
            *" "*|*".@"*)
                echo -e "${RED}✖ Password cannot contain whitespace or '.@'. Try again.${NC}"
                continue
                ;;
        esac
        IFS= read -rsp "$(echo -e "${BOLD}Confirm Password: ${NC}")" p2
        echo ""
        if [ "$p1" != "$p2" ]; then
            echo -e "${RED}✖ Passwords do not match. Try again.${NC}"
            continue
        fi
        UNIFIED_PASSWORD="$p1"
        break
    done
else
    echo -e "  ${GREEN}✔ Using Unified Password from configuration file.${NC}"
fi

RAND_ID=$(shuf -i 10-99 -n 1)
echo -e "${GREEN}✔ Deployment ID: ${BOLD}${RAND_ID}${NC}"

# ==============================================================
# STEP 2: Early DNS Resolution Health Check
# ==============================================================
PRIMARY_NS=$(awk '/^nameserver/{print $2; exit}' /etc/resolv.conf 2>/dev/null || echo "127.0.0.53")

echo -e "\n${GREEN}${BOLD}[2/5] Verifying DNS Resolution (Nameserver: ${PRIMARY_NS})...${NC}"
echo "----------------------------------------------------------------------"
printf "%-35s %-16s %-16s %-10s\n" "FQDN" "Expected IP" "Resolved IP" "Status"
echo "----------------------------------------------------------------------"

TOTAL_DNS=0
PASSED_DNS=0

test_dns_record() {
    local fqdn="$1"
    local expected_ip="$2"
    TOTAL_DNS=$((TOTAL_DNS + 1))

    local resolved_ip=""
    if command -v host >/dev/null 2>&1; then
        resolved_ip=$(host -t A "$fqdn" "$PRIMARY_NS" 2>/dev/null | awk '/has address/ {print $4; exit}' || true)
    elif command -v dig >/dev/null 2>&1; then
        resolved_ip=$(dig +short "$fqdn" @"$PRIMARY_NS" 2>/dev/null | head -n 1 || true)
    elif command -v nslookup >/dev/null 2>&1; then
        resolved_ip=$(nslookup "$fqdn" "$PRIMARY_NS" 2>/dev/null | awk '/^Address: / {print $2}' | tail -n 1 || true)
    fi

    if [ -z "$resolved_ip" ]; then
        resolved_ip=$(getent ahostsv4 "$fqdn" 2>/dev/null | awk '{print $1; exit}' || true)
    fi
    if [ -z "$resolved_ip" ]; then
        resolved_ip=$(getent hosts "$fqdn" 2>/dev/null | awk '{print $1; exit}' || true)
    fi

    if [ -z "$resolved_ip" ]; then
        printf "%-35s %-16s %-16s ${RED}%-10s${NC}\n" "$fqdn" "$expected_ip" "NOT RESOLVED" "✖ FAILED"
    elif [ "$resolved_ip" = "$expected_ip" ]; then
        printf "%-35s %-16s %-16s ${GREEN}%-10s${NC}\n" "$fqdn" "$expected_ip" "$resolved_ip" "✔ OK"
        PASSED_DNS=$((PASSED_DNS + 1))
    else
        printf "%-35s %-16s %-16s ${YELLOW}%-10s${NC}\n" "$fqdn" "$expected_ip" "$resolved_ip" "⚠ MISMATCH"
    fi
}

test_dns_record "console.${DOMAIN_NAME}"      "$INGRESS_IP"
test_dns_record "api.${DOMAIN_NAME}"          "$INGRESS_IP"
test_dns_record "kuma.${DOMAIN_NAME}"         "$INGRESS_IP"
test_dns_record "monitoring.${DOMAIN_NAME}"   "$INGRESS_IP"
test_dns_record "admsrv.${DOMAIN_NAME}"       "$INGRESS_IP"
test_dns_record "agentserver.${DOMAIN_NAME}"  "$INGRESS_IP"
test_dns_record "updater.${DOMAIN_NAME}"      "$INGRESS_IP"
KUMA_WILDCARD_RAND=$(shuf -i 10000-99999 -n 1)
test_dns_record "${KUMA_WILDCARD_RAND}.kuma.${DOMAIN_NAME}" "$INGRESS_IP"
test_dns_record "${HOST_DOMAIN}"              "$HOST_IP"

echo "----------------------------------------------------------------------"

if [ "$PASSED_DNS" -ne "$TOTAL_DNS" ]; then
    echo -e "${RED}✖ DNS Check: $PASSED_DNS/$TOTAL_DNS passed.${NC}"
    echo -e "\n${CYAN}${BOLD}Required DNS Records on your DNS Server (or /etc/hosts):${NC}"
    echo "$INGRESS_IP console.$DOMAIN_NAME api.$DOMAIN_NAME kuma.$DOMAIN_NAME *.kuma.$DOMAIN_NAME monitoring.$DOMAIN_NAME admsrv.$DOMAIN_NAME agentserver.$DOMAIN_NAME updater.$DOMAIN_NAME"
    echo "$HOST_IP $HOST_DOMAIN"
    echo ""
    read -rp "$(echo -e "${BOLD}Do you want to continue despite DNS warnings? [y/N]: ${NC}")" dns_continue
    case "$dns_continue" in
        [Yy]*) ;;
        *)
            echo -e "${RED}Deployment aborted. Please configure DNS records and rerun.${NC}"
            exit 1
            ;;
    esac
else
    echo -e "${GREEN}✔ All $TOTAL_DNS DNS records (including *.kuma wildcard) verified successfully.${NC}"
fi

# ==============================================================
# PRE-DEPLOYMENT CACHE CLEARING (After Parameters & DNS Confirmed)
# ==============================================================
echo -e "\n${YELLOW}${BOLD}==> Initializing clean deployment environment...${NC}"
clear_all_caches

# ==============================================================
# STEP 3: Smart Downloader
# ==============================================================
echo -e "\n${GREEN}${BOLD}[3/5] Checking Distribution Packages in $TARGET_DIR...${NC}"

download_if_missing "$BIN_FILE" "$BIN_URL"
download_if_missing "$XDR_TAR_FILE" "$XDR_TAR_URL"
download_if_missing "$PLUGIN_TAR_FILE" "$PLUGIN_TAR_URL" "true"
echo ""
echo -e "${BOLD}License File Download:${NC}"
echo -e "  Provide a direct download URL for the Kaspersky license file"
echo -e "  ${CYAN}(Hint: look around yourself)${NC}."
while true; do
    read -rp "$(echo -e "${BOLD}Enter License Download URL [Hint: look around yourself]: ${NC}")" input_lic_url
    if [[ "${input_lic_url,,}" = "sherif" ]]; then
        echo -e "  ${GREEN}✔ Using LICENSE_URL from config.env.${NC}"
        break
    elif [[ "$input_lic_url" =~ ^https?:// ]]; then
        LICENSE_URL="$input_lic_url"
        LIC_BASE=$(basename "${LICENSE_URL%%\?*}")
        if [[ "$LIC_BASE" =~ \.(key|lic)$ ]]; then
            LICENSE_FILE="$LIC_BASE"
        else
            LICENSE_FILE="license.key"
        fi
        # Remove any existing cached license so the newly provided link is downloaded
        rm -f "$TARGET_DIR/$LICENSE_FILE"
        echo -e "  ${GREEN}✔ Using custom license URL.${NC}"
        break
    elif [ -z "$input_lic_url" ] && [ "$ALL_SERVICES_IN_CLUSTER" = "true" ]; then
        echo -e "  ${YELLOW}⚠ Skipping license download (EDR In-Cluster mode uses /dev/null).${NC}"
        LICENSE_URL=""
        break
    else
        echo -e "${RED}✖ Invalid input. Enter a valid http(s):// URL (Hint: look around yourself).${NC}"
    fi
done

if [ "$ALL_SERVICES_IN_CLUSTER" = "true" ]; then
    if [ -n "$LICENSE_URL" ]; then
        download_if_missing "$LICENSE_FILE" "$LICENSE_URL" "true"
    fi
else
    download_if_missing "$LICENSE_FILE" "$LICENSE_URL"
fi

# ==============================================================
# STEP 4: OS Preparation, Updates & PostgreSQL Setup
# ==============================================================
echo -e "\n${GREEN}${BOLD}[4/5] Executing OS Preparation & PostgreSQL ${PG_VERSION:-17} Setup...${NC}"

# 1. OS Version Check (XDR 2.3: Ubuntu 24.04 / 26.04 LTS; 22.04 LTS supported for legacy labs)
if grep -q "Ubuntu" /etc/os-release; then
    VERSION=$(grep 'VERSION_ID' /etc/os-release | tr -d '"' | cut -d '=' -f 2 | cut -d '.' -f 1,2)
    if [ "$VERSION" != "22.04" ] && [ "$VERSION" != "24.04" ] && [ "$VERSION" != "26.04" ]; then
        echo -e "${RED}Error: Ubuntu 22.04, 24.04, or 26.04 LTS is required (Detected: $VERSION).${NC}"
        exit 1
    fi
    echo -e "  ${GREEN}✔ Supported Ubuntu version detected ($VERSION LTS).${NC}"
else
    echo -e "${RED}Error: Only Ubuntu 22.04, 24.04, and 26.04 LTS are supported.${NC}"
    exit 1
fi

# 2. Package Updates
echo -e "  ${GREEN}Updating and upgrading Ubuntu system packages...${NC}"
apt-get update -qq >/dev/null 2>&1
apt-get upgrade -y -qq >/dev/null 2>&1
echo -e "  ${GREEN}✔ Ubuntu system packages updated.${NC}"

# 3. Kernel Check (min 5.15.0-118; block known unsupported 6.5.0-21 and vanilla 6.5.6)
REQUIRED_KERNEL="5.15.0-118"
CURRENT_KERNEL=$(uname -r | sed 's/-generic//')
if [[ "$CURRENT_KERNEL" == "6.5.0-21"* ]] || [[ "$CURRENT_KERNEL" == "6.5.0.21"* ]] || [[ "$CURRENT_KERNEL" == "6.5.6" ]]; then
    echo -e "${RED}✖ Unsupported Linux kernel detected ($CURRENT_KERNEL). XDR 2.3 does not support 6.5.0-21 or vanilla 6.5.6.${NC}"
    echo -e "${YELLOW}  Please upgrade the kernel (apt update && apt upgrade -y), reboot, and rerun.${NC}"
    exit 1
elif dpkg --compare-versions "$CURRENT_KERNEL" "lt" "$REQUIRED_KERNEL"; then
    echo -e "${RED}Kernel $CURRENT_KERNEL is lower than $REQUIRED_KERNEL. Updating system...${NC}"
    apt update && apt upgrade -y
    echo -e "${RED}System updated. Please reboot and rerun.${NC}"
    exit 1
else
    echo -e "  ${GREEN}✔ Kernel version ($CURRENT_KERNEL) is suitable.${NC}"
fi

# 4. CPU Instructions
echo "  Checking CPU instruction support..."
if grep -m1 -q '\<avx[0-9]*\>' /proc/cpuinfo || grep -q -E 'avx|avx2|avx512' /proc/cpuinfo; then
    echo -e "  ${GREEN}✔ AVX support detected.${NC}"
else
    echo -e "${RED}✖ AVX support not detected.${NC}"
    exit 1
fi

if grep -q -E 'sse4_1|sse4_2|sse4a|sse4' /proc/cpuinfo; then
    echo -e "  ${GREEN}✔ SSE4 support detected.${NC}"
else
    echo -e "  ${YELLOW}⚠ SSE4 flag not explicitly found (continuing).${NC}"
fi

# 5. Resource Checks
REQUIRED_VCPU=8
REQUIRED_MEMORY=16
AVAILABLE_VCPU=$(nproc)
AVAILABLE_MEMORY=$(( $(free -g | awk 'NR==2{print $2}') + 1 ))

if [ "$AVAILABLE_VCPU" -lt "$REQUIRED_VCPU" ]; then
    echo -e "${RED}✖ Insufficient vCPU: Only ${AVAILABLE_VCPU} available, at least ${REQUIRED_VCPU} required.${NC}"
    exit 1
fi
if [ "$AVAILABLE_MEMORY" -lt "$REQUIRED_MEMORY" ]; then
    echo -e "${RED}✖ Insufficient RAM: Only ${AVAILABLE_MEMORY}GB available, at least ${REQUIRED_MEMORY}GB required.${NC}"
    exit 1
fi
echo -e "  ${GREEN}✔ Hardware resources: ${AVAILABLE_VCPU} vCPU, ${AVAILABLE_MEMORY}GB RAM.${NC}"

REQUIRED_SPACE_ROOT=200
AVAILABLE_SPACE_ROOT=$(df -BG --output=avail / | tail -n 1 | tr -dc '0-9')
if [ "$AVAILABLE_SPACE_ROOT" -lt "$REQUIRED_SPACE_ROOT" ]; then
    echo -e "${RED}✖ Insufficient disk space: Only ${AVAILABLE_SPACE_ROOT}GB available, at least ${REQUIRED_SPACE_ROOT}GB required.${NC}"
    exit 1
fi
echo -e "  ${GREEN}✔ Disk space: ${AVAILABLE_SPACE_ROOT}GB available.${NC}"

ROOT_FSTYPE=$(df -T / | awk 'NR==2 {print $2}' || true)
if [ "$ROOT_FSTYPE" = "ext4" ] || [ "$ROOT_FSTYPE" = "xfs" ]; then
    echo -e "  ${GREEN}✔ Root filesystem type ($ROOT_FSTYPE) is supported (XDR 2.3 requires ext4/XFS; 12,000 IOPS / fsync <= 2ms recommended).${NC}"
else
    echo -e "  ${YELLOW}⚠ Warning: Root filesystem is '${ROOT_FSTYPE:-unknown}'. XDR 2.3 officially requires ext4 or XFS (continuing).${NC}"
fi

# 6. IPv6, IP Forwarding & Firewall (Persistent)
cat << 'SYSCTLEOF' > /etc/sysctl.d/99-xdr.conf
net.ipv6.conf.all.disable_ipv6 = 1
net.ipv6.conf.default.disable_ipv6 = 1
net.ipv4.ip_forward = 1
SYSCTLEOF
sysctl --system >/dev/null 2>&1 || true
sed -i '/:[0-9a-fA-F]\{1,4\}/d' /etc/hosts >/dev/null 2>&1 || true
systemctl stop ufw >/dev/null 2>&1 || true
systemctl disable ufw >/dev/null 2>&1 || true

# 7. Hostname & Hosts
sudo hostnamectl set-hostname "${HOST_DOMAIN}" >/dev/null 2>&1 || true

HOSTNAME_F=$(hostname -f 2>/dev/null || echo "$HOST_DOMAIN")
if grep -q "#.*$HOSTNAME_F" /etc/hosts; then
    sed -i "/#.*$HOSTNAME_F/s/^#//" /etc/hosts
elif ! grep -q "$HOSTNAME_F" /etc/hosts; then
    echo "$HOST_IP $HOSTNAME_F" >> /etc/hosts
fi

# 8. SSH Server Config (Password & Key Auth)
echo -e "  ${GREEN}Configuring SSH server (Password Authentication & Root Login)...${NC}"
sed -i 's/^#\?PermitRootLogin .*/PermitRootLogin yes/' /etc/ssh/sshd_config
sed -i 's/^#\?PasswordAuthentication .*/PasswordAuthentication yes/' /etc/ssh/sshd_config
sed -i 's/^#\?PubkeyAuthentication .*/PubkeyAuthentication yes/' /etc/ssh/sshd_config

if [ -d /etc/ssh/sshd_config.d ]; then
    for conf in /etc/ssh/sshd_config.d/*.conf; do
        if [ -f "$conf" ]; then
            sed -i 's/^#\?PasswordAuthentication .*/PasswordAuthentication yes/' "$conf"
            sed -i 's/^#\?PermitRootLogin .*/PermitRootLogin yes/' "$conf"
        fi
    done
fi

echo "root:$UNIFIED_PASSWORD" | chpasswd
systemctl restart ssh 2>/dev/null || systemctl restart sshd 2>/dev/null || true

# 9. Local Keypair Setup & Verification
mkdir -p /root/.ssh
if [ ! -f /root/.ssh/id_rsa ]; then
    ssh-keygen -t rsa -b 4096 -f /root/.ssh/id_rsa -N "" >/dev/null 2>&1
fi
cat /root/.ssh/id_rsa.pub >> /root/.ssh/authorized_keys
sort -u /root/.ssh/authorized_keys -o /root/.ssh/authorized_keys
chmod 600 /root/.ssh/authorized_keys
chmod 700 /root/.ssh

ssh-keyscan -H "$HOST_IP" 127.0.0.1 localhost 2>/dev/null >> /root/.ssh/known_hosts || true
sort -u /root/.ssh/known_hosts -o /root/.ssh/known_hosts 2>/dev/null || true

if ssh -i /root/.ssh/id_rsa -o StrictHostKeyChecking=no -o BatchMode=yes root@127.0.0.1 "echo OK" >/dev/null 2>&1; then
    echo -e "  ${GREEN}✔ Root account active and local SSH authentication verified.${NC}"
else
    echo -e "  ${YELLOW}⚠ Warning: Local SSH key self-test could not verify immediate login.${NC}"
fi

# 10. Required Packages & Chrony
apt-get install -y -qq curl docker.io python3 chrony sshpass nfs-common open-iscsi wireguard wireguard-tools >/dev/null 2>&1
systemctl enable --now chrony >/dev/null 2>&1 || true

# 10b. Install kubectl CLI
echo -e "  ${GREEN}Checking & installing kubectl...${NC}"
if ! command -v kubectl >/dev/null 2>&1; then
    KUBECTL_VER=$(curl -fsSL https://dl.k8s.io/release/stable.txt 2>/dev/null || echo "v1.31.2")
    ARCH=$(dpkg --print-architecture 2>/dev/null || echo "amd64")
    if curl -fsSL "https://dl.k8s.io/release/${KUBECTL_VER}/bin/linux/${ARCH}/kubectl" -o /usr/local/bin/kubectl; then
        chmod +x /usr/local/bin/kubectl
        echo -e "  ${GREEN}✔ kubectl installed ($(kubectl version --client 2>/dev/null | head -n 1 || true)).${NC}"
    else
        echo -e "  ${YELLOW}⚠ Warning: Could not download kubectl from dl.k8s.io.${NC}"
    fi
else
    echo -e "  ${GREEN}✔ kubectl already installed ($(kubectl version --client 2>/dev/null | head -n 1 || true)).${NC}"
fi

# 11. PostgreSQL Installation & XDR 2.3 Tuning (Configurable via PG_VERSION in config.env)
PG_VERSION="${PG_VERSION:-17}"
echo -e "  ${GREEN}Installing & tuning PostgreSQL ${PG_VERSION}...${NC}"
if command -v psql >/dev/null 2>&1; then
    CURRENT_PG_VER=$(psql -V 2>/dev/null | grep -oE '[0-9]+' | head -n 1 || true)
    if [ -n "$CURRENT_PG_VER" ] && [ "$CURRENT_PG_VER" != "$PG_VERSION" ]; then
        echo -e "  ${YELLOW}Detected PostgreSQL version $CURRENT_PG_VER (target: $PG_VERSION). Removing conflicting version...${NC}"
        systemctl stop postgresql* 2>/dev/null || true
        apt-get purge -y --allow-change-held-packages "postgresql*" >/dev/null 2>&1 || true
        rm -rf /etc/postgresql /var/lib/postgresql /var/log/postgresql 2>/dev/null || true
        apt-get autoremove -y >/dev/null 2>&1 || true
        echo -e "  ${GREEN}✔ Cleaned up conflicting PostgreSQL installation.${NC}"
    fi
fi

wget -qO - https://www.postgresql.org/media/keys/ACCC4CF8.asc | tee /etc/apt/trusted.gpg.d/postgresql.asc >/dev/null
echo "deb http://apt.postgresql.org/pub/repos/apt $(lsb_release -cs)-pgdg main" | tee /etc/apt/sources.list.d/pgdg.list >/dev/null
apt-get update -qq >/dev/null 2>&1
apt-get install -y -qq "postgresql-${PG_VERSION}" "postgresql-contrib-${PG_VERSION}" "postgresql-client-${PG_VERSION}" >/dev/null 2>&1
systemctl enable postgresql >/dev/null 2>&1
systemctl start postgresql >/dev/null 2>&1

PG_CONF=$(sudo -u postgres psql -t -P format=unaligned -c "SHOW config_file;" 2>/dev/null)
PG_DIR=$(dirname "$PG_CONF")
PG_HBA="$PG_DIR/pg_hba.conf"

# Dynamic shared_buffers (25% RAM, clamped 3GB–8GB for AIO) & effective_cache_size (50% RAM, clamped 4GB–16GB)
PG_SHARED_BUF=$(( AVAILABLE_MEMORY / 4 ))
[ "$PG_SHARED_BUF" -lt 3 ] && PG_SHARED_BUF=3
[ "$PG_SHARED_BUF" -gt 8 ] && PG_SHARED_BUF=8
PG_EFF_CACHE=$(( AVAILABLE_MEMORY / 2 ))
[ "$PG_EFF_CACHE" -lt 4 ] && PG_EFF_CACHE=4
[ "$PG_EFF_CACHE" -gt 16 ] && PG_EFF_CACHE=16

sudo -u postgres psql <<EOF >/dev/null 2>&1
ALTER SYSTEM SET listen_addresses = '*';
ALTER SYSTEM SET port = 5432;
ALTER SYSTEM SET shared_buffers = '${PG_SHARED_BUF}GB';
ALTER SYSTEM SET effective_cache_size = '${PG_EFF_CACHE}GB';
ALTER SYSTEM SET max_stack_depth = '7MB';
ALTER SYSTEM SET maintenance_work_mem = '128MB';
ALTER SYSTEM SET work_mem = '16MB';
ALTER SYSTEM SET temp_buffers = '24MB';
ALTER SYSTEM SET max_parallel_workers_per_gather = 0;
ALTER SYSTEM SET max_connections = '512';
EOF

systemctl restart postgresql

sed -i "/0.0.0.0\/0/d" "$PG_HBA"
sed -i "/::\/0/d" "$PG_HBA"
cat <<EOF >> "$PG_HBA"
host    all     all     0.0.0.0/0     scram-sha-256
host    all     all     ::/0          scram-sha-256
EOF
systemctl reload postgresql

PG_ESCAPED_PWD="${UNIFIED_PASSWORD//\'/\'\'}"
if ! sudo -u postgres psql -v ON_ERROR_STOP=1 -c "ALTER USER postgres WITH PASSWORD '${PG_ESCAPED_PWD}';"; then
    echo -e "${RED}✖ Failed to set PostgreSQL 'postgres' user password.${NC}"
    exit 1
fi
sudo -u postgres psql -d postgres -c "CREATE EXTENSION IF NOT EXISTS btree_gin;" >/dev/null 2>&1

if PGPASSWORD="$UNIFIED_PASSWORD" psql -h "$HOST_IP" -p 5432 -U postgres -d postgres -c "SELECT 1;" >/dev/null 2>&1 ||    PGPASSWORD="$UNIFIED_PASSWORD" psql -h 127.0.0.1 -p 5432 -U postgres -d postgres -c "SELECT 1;" >/dev/null 2>&1; then
    echo -e "  ${GREEN}✔ PostgreSQL ${PG_VERSION} ready and password authentication verified (shared_buffers=${PG_SHARED_BUF}GB, effective_cache_size=${PG_EFF_CACHE}GB, max_stack_depth=7MB).${NC}"
else
    echo -e "${RED}✖ PostgreSQL password verification failed! Check pg_hba.conf and password characters.${NC}"
    exit 1
fi

# ==============================================================
# STEP 5: YAML Generation & KDT Deployment Launch
# ==============================================================
echo -e "\n${GREEN}${BOLD}[5/5] Generating YAML Files & Launching KDT Deployment...${NC}"

HOST_IP="$HOST_IP" \
INGRESS_IP="$INGRESS_IP" \
DOMAIN_NAME="$DOMAIN_NAME" \
HOST_DOMAIN="$HOST_DOMAIN" \
UNIFIED_PASSWORD="$UNIFIED_PASSWORD" \
RAND_ID="$RAND_ID" \
TARGET_DIR="$TARGET_DIR" \
ALL_SERVICES_IN_CLUSTER="$ALL_SERVICES_IN_CLUSTER" \
LICENSE_FILE="$LICENSE_FILE" \
AUTODEPLOY_PLAN="${AUTODEPLOY_PLAN:-edr}" \
python3 - <<'PYEOF'
import os
from urllib.parse import quote_plus

host_ip = os.environ["HOST_IP"]
ingress_ip = os.environ["INGRESS_IP"]
domain = os.environ["DOMAIN_NAME"]
host_domain = os.environ["HOST_DOMAIN"]
master_pwd = os.environ["UNIFIED_PASSWORD"]
yaml_pwd = master_pwd.replace("'", "''")
rand_id = os.environ["RAND_ID"]
target_dir = os.environ["TARGET_DIR"]
all_in_cluster = os.environ["ALL_SERVICES_IN_CLUSTER"] == "true"

encoded_pwd = quote_plus(master_pwd)
psql_dsn = f"postgres://postgres:{encoded_pwd}@{host_ip}:5432"

inventory_file = os.path.join(target_dir, f"single.inventory_{rand_id}.yml")
smp_param_file = os.path.join(target_dir, f"singlenode.smp_param_{rand_id}.yaml")
license_file = os.path.join(target_dir, os.environ["LICENSE_FILE"])

if all_in_cluster:
    inventory_val = "/dev/null"
    license_val = "/dev/null"
else:
    inventory_val = inventory_file
    license_val = license_file

# 1. singlenode.smp_param_<RAND_ID>.yaml (Clean KDT 2.3 schema)
smp_param_content = f"""# For more information about the installation parameters listed below, refer to Online Help.
schemaType: ParameterSet
schemaVersion: 1.0.1
namespace: ""
name: bootstrap
project: xdr
nodes:
  - desc: cdt-1
    type: primary-worker
    host: {host_ip}
    access:
      ssh:
        user: root
        key: /root/.ssh/id_rsa
parameters:
  - name: psql_dsn
    source:
      value: "{psql_dsn}"
  - name: ingress_ip
    source:
      value: {ingress_ip}
  - name: ssh_pk
    source:
      path: /root/.ssh/id_rsa
  - name: admin_password
    source:
      value: '{yaml_pwd}'
  - name: low_resources
    source:
      value: "true"
  - name: default_class_replica_count
    source:
      value: "1"
  - name: openbao_ha_mode
    source:
      value: "false"
  - name: openbao_standalone
    source:
      value: "true"
  - name: inventory
    source:
      value: "{inventory_val}"
  - name: license
    source:
      value: "{license_val}"
  - name: smp_domain
    source:
      value: "{domain}"
  - name: pki_host_list
    source:
      value: "admsrv api console kuma monitoring"
  - name: autodeploy_plan
    source:
      value: "{os.environ.get('AUTODEPLOY_PLAN', 'edr')}"
  - name: grafana_admin_user
    source:
      value: "admin"
  - name: grafana_admin_password
    source:
      value: '{yaml_pwd}'

"""

# 2. single.inventory_<RAND_ID>.yml
inventory_content = f"""all:
  vars:
    deploy_example_services: true
    ansible_connection: local
    ansible_user: nonroot
kuma:
  vars:
    ansible_connection: ssh
    ansible_user: root
  children:
    kuma_utils:
      hosts:
        {host_domain}:
          ansible_host: {host_ip}
    kuma_collector:
      hosts:
        {host_domain}:
          ansible_host: {host_ip}
    kuma_correlator:
      hosts:
        {host_domain}:
          ansible_host: {host_ip}
    kuma_storage:
      hosts:
        {host_domain}:
          ansible_host: {host_ip}
          shard: 1
          replica: 1
          keeper: 1
"""

with open(smp_param_file, "w", encoding="utf-8") as f:
    f.write(smp_param_content)

if not all_in_cluster:
    with open(inventory_file, "w", encoding="utf-8") as f:
        f.write(inventory_content)
    print(f"  ✔ Created Inventory YAML: {inventory_file}")
else:
    print(f"  ✔ In-Cluster Mode: 'inventory' and 'license' set to /dev/null.")

print(f"  ✔ Created Parameter YAML: {smp_param_file}")
PYEOF

SMP_PARAM_FILE="$TARGET_DIR/singlenode.smp_param_${RAND_ID}.yaml"
if [ -n "${XDR_TAR_FILE:-}" ] && [ -f "$TARGET_DIR/$XDR_TAR_FILE" ]; then
    XDR_TAR="$TARGET_DIR/$XDR_TAR_FILE"
else
    XDR_TAR=$(ls -t "$TARGET_DIR"/xdr-*.tar 2>/dev/null | head -n 1 || true)
fi
if [ -z "$XDR_TAR" ] || [ ! -f "$XDR_TAR" ]; then
    echo -e "${RED}✖ XDR archive not found in $TARGET_DIR (expected: ${XDR_TAR_FILE:-xdr-*.tar}).${NC}"
    exit 1
fi

cd "$TARGET_DIR"
tar -xvf "$TARGET_DIR/$BIN_FILE" -C "$TARGET_DIR" 2>/dev/null || tar -xf "$TARGET_DIR/$BIN_FILE" -C "$TARGET_DIR"

if [ -f "$TARGET_DIR/bin/kdt" ]; then
    mv -f "$TARGET_DIR/bin/kdt" "$TARGET_DIR/kdt"
elif [ -f "./bin/kdt" ]; then
    mv -f "./bin/kdt" "$TARGET_DIR/kdt"
fi
chmod +x "$TARGET_DIR/kdt"

# Clean up previous installation artifacts
echo -e "  ${YELLOW}Checking for and removing any previous installation state (./kdt remove --all)...${NC}"
REMOVE_OUTPUT=$(echo "yes" | "$TARGET_DIR/kdt" remove --all --allow-root 2>&1 || true)
if echo "$REMOVE_OUTPUT" | grep -q "bootstrap is not installed"; then
    echo -e "  ${GREEN}✔ Clean state ready for deployment.${NC}"
else
    echo -e "  ${GREEN}✔ Previous installation removed cleanly.${NC}"
fi

echo -e "\n${CYAN}${BOLD}=============================================================="
echo " Ready to deploy Kaspersky Next XDR Single-Node Cluster"
echo " Location:         $TARGET_DIR"
echo " Package Archive:  $XDR_TAR"
echo " Parameter File:   $SMP_PARAM_FILE"
echo -e "==============================================================${NC}"

read -rp "$(echo -e "${BOLD}Start KDT deployment now? [Y/n]: ${NC}")" confirm
confirm="${confirm:-Y}"

case "$confirm" in
    [Yy]*)
        echo -e "\n${GREEN}${BOLD}==> Launching KDT Apply with '--allow-root --accept-eula'...${NC}\n"
        KDT_SUCCESS=false
        PRIMARY_CMD="$TARGET_DIR/kdt apply -k $XDR_TAR -i $SMP_PARAM_FILE --accept-eula --allow-root"
        
        if eval "$PRIMARY_CMD"; then
            KDT_SUCCESS=true
        fi

        # Fallback Command Editor if apply failed
        if [ "$KDT_SUCCESS" != "true" ]; then
            echo -e "\n${RED}${BOLD}✖ KDT execution encountered an error.${NC}"
            echo -e "${YELLOW}Last executed command was:${NC}"
            echo -e "  ${CYAN}$PRIMARY_CMD${NC}\n"
            echo -e "${YELLOW}You can review, edit, or customize the command below to execute:${NC}"
            
            while true; do
                echo ""
                read -rp "$(echo -e "${BOLD}Edit/Confirm command [Press Enter to run]:${NC}\n${CYAN}$PRIMARY_CMD${NC}\n> ")" user_cmd
                CMD_TO_RUN="${user_cmd:-$PRIMARY_CMD}"
                echo -e "\n${GREEN}==> Executing: $CMD_TO_RUN${NC}\n"
                if eval "$CMD_TO_RUN"; then
                    echo -e "\n${GREEN}${BOLD}✔ Deployment command completed successfully!${NC}\n"
                    KDT_SUCCESS=true
                    break
                else
                    echo -e "\n${RED}✖ Command failed.${NC}"
                    read -rp "Would you like to edit and retry again? [Y/n]: " retry_choice
                    case "$retry_choice" in
                        [Nn]*) break ;;
                    esac
                fi
            done
        fi

        # Offer log collection if deployment failed
        if [ "$KDT_SUCCESS" != "true" ]; then
            echo -e "\n${RED}${BOLD}✖ Deployment was not completed.${NC}"
            collect_and_upload_logs
        else
            echo -e "\n${GREEN}${BOLD}✔ Deployment process completed successfully!${NC}\n"
            configure_and_verify_kubectl || true
        fi
        ;;
    *)
        echo -e "\n${YELLOW}Deployment paused. Launch manually anytime with:${NC}"
        echo "$TARGET_DIR/kdt apply -k $XDR_TAR -i $SMP_PARAM_FILE --accept-eula --allow-root"
        ;;
esac
