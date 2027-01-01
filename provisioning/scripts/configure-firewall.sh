#!/usr/bin/env bash
set -uo pipefail

usage() {
  cat <<'USAGE'
Usage: ${0##*/} [--addresses <file>] [--no-ssh] [--yes]

Run as root from the repository. The script reads the cluster address list,
updates /etc/hosts with spark-master / spark-worker-* aliases, and opens the
firewall so every listed node has full access to this machine.

Options:
  --addresses <file>   Alternate address list (default: provisioning/addresses.txt)
  --no-ssh             Do not add the SSH service to the firewall zone
  --yes                Suppress confirmation prompts (or set FIREWALL_ASSUME_YES=1)
  -h, --help           Show this help text
USAGE
}

log() {
  printf '[firewall] %s\n' "$*"
}

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
DEFAULT_ADDR_FILE="$SCRIPT_DIR/../addresses.txt"

ADDR_FILE="$DEFAULT_ADDR_FILE"
ALLOW_SSH=1
ASSUME_YES=${FIREWALL_ASSUME_YES:-0}

# Default externally reachable ports (web UIs + RM scheduler for submissions).
DEFAULT_PUBLIC_PORTS=(8088 19888 18080 8032)
PUBLIC_PORTS=()
if [[ -n "${FIREWALL_PUBLIC_PORTS:-}" ]]; then
  IFS=',' read -r -a PUBLIC_PORTS <<< "${FIREWALL_PUBLIC_PORTS// /,}"
elif [[ -n "${FIREWALL_UI_PORTS:-}" ]]; then
  IFS=',' read -r -a PUBLIC_PORTS <<< "${FIREWALL_UI_PORTS// /,}"
fi
if (( ${#PUBLIC_PORTS[@]} == 0 )); then
  PUBLIC_PORTS=("${DEFAULT_PUBLIC_PORTS[@]}")
fi

while [[ $# -gt 0 ]]; do
  case "$1" in
    --addresses|--addresses-file)
      ADDR_FILE="$2"
      shift 2
      ;;
    --no-ssh)
      ALLOW_SSH=0
      shift
      ;;
    --yes)
      ASSUME_YES=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      ADDR_FILE="$1"
      shift
      ;;
  esac
done

if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
  echo "Run as root" >&2
  exit 1
fi

if [[ ! -f "$ADDR_FILE" ]]; then
  echo "Address file not found: $ADDR_FILE" >&2
  exit 1
fi

sanitize_line() {
  local line="$1"
  line="${line%%#*}"
  line="${line//$'\t'/ }"
  line="${line//$'\r'/}"
  line="${line#${line%%[![:space:]]*}}"
  line="${line%${line##*[![:space:]]}}"
  printf '%s' "$line"
}

valid_ipv4() {
  local ip="$1" IFS='.'
  [[ $ip =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  read -r o1 o2 o3 o4 <<< "$ip"
  for octet in "$o1" "$o2" "$o3" "$o4"; do
    if (( octet < 0 || octet > 255 )); then
      return 1
    fi
  done
  return 0
}

declare -a ADDRESSES=()
declare -a HOSTNAMES=()

idx=0
while IFS= read -r raw || [[ -n "$raw" ]]; do
  cleaned=$(sanitize_line "$raw")
  [[ -z "$cleaned" ]] && continue
  if ! valid_ipv4 "$cleaned"; then
    echo "Invalid IPv4 address in $ADDR_FILE: $cleaned" >&2
    exit 1
  fi
  ADDRESSES+=("$cleaned")
  if (( idx == 0 )); then
    HOSTNAMES+=("spark-master")
  else
    HOSTNAMES+=("spark-worker-$idx")
  fi
  ((idx++))
done < "$ADDR_FILE"

if (( ${#ADDRESSES[@]} == 0 )); then
  echo "No addresses discovered in $ADDR_FILE" >&2
  exit 1
fi

log "Loaded ${#ADDRESSES[@]} node address(es)"

update_hosts() {
  local hosts_file="/etc/hosts"
  local backup="/etc/hosts.spark-cluster.bak"
  local marker_begin="# spark-cluster managed begin"
  local marker_end="# spark-cluster managed end"

  cp "$hosts_file" "$backup"
  log "Backed up /etc/hosts to $backup"

  local tmp
  tmp=$(mktemp)
  awk -v begin="$marker_begin" -v end="$marker_end" 'BEGIN{skip=0}
    $0==begin{skip=1; next}
    $0==end{skip=0; next}
    skip==0{print $0}
  ' "$hosts_file" > "$tmp"

  {
    cat "$tmp"
    echo "$marker_begin"
    for i in "${!ADDRESSES[@]}"; do
      printf '%s\t%s\n' "${ADDRESSES[i]}" "${HOSTNAMES[i]}"
    done
    echo "$marker_end"
  } > "$hosts_file"

  rm -f "$tmp"
  log "Updated /etc/hosts with spark-master / spark-worker aliases"
}

configure_firewalld() {
  local default_zone cluster_zone public_zone zone_list
  remove_source_from_other_zones() {
    local cidr="$1" target_zone="$2" zones="$3"
    local confirmed zone
    for zone in $zones; do
      [[ -z "$zone" || "$zone" == "$target_zone" ]] && continue
      if firewall-cmd --zone="$zone" --query-source="$cidr" >/dev/null 2>&1 || \
         firewall-cmd --permanent --zone="$zone" --query-source="$cidr" >/dev/null 2>&1; then
        confirmed=0
        if (( ASSUME_YES )); then
          confirmed=1
        else
          read -r -p "[firewall] Source $cidr currently bound to zone '$zone'. Move it to '$target_zone'? [y/N]: " reply
          if [[ $reply =~ ^[Yy]$ ]]; then
            confirmed=1
          fi
        fi
        if (( confirmed )); then
          firewall-cmd --zone="$zone" --remove-source="$cidr" >/dev/null 2>&1 || true
          firewall-cmd --permanent --zone="$zone" --remove-source="$cidr" >/dev/null 2>&1 || true
          log "Removed $cidr from zone '$zone'"
        else
          log "Skipping reassignment of $cidr (remains in zone '$zone')"
          return 1
        fi
      fi
    done
    return 0
  }
  if ! command -v firewall-cmd >/dev/null 2>&1; then
    return 1
  fi

  if ! firewall-cmd --state >/dev/null 2>&1; then
    systemctl start firewalld >/dev/null 2>&1 || true
  fi
  if ! firewall-cmd --state >/dev/null 2>&1; then
    return 1
  fi

  default_zone=$(firewall-cmd --get-default-zone 2>/dev/null || echo public)
  [[ -z "$default_zone" ]] && default_zone="public"

  cluster_zone=${FIREWALL_CLUSTER_ZONE:-${FIREWALL_ZONE:-trusted}}
  zone_list=$(firewall-cmd --get-zones 2>/dev/null || echo "")
  if [[ -n "$cluster_zone" && -n "$zone_list" ]]; then
    if ! grep -qw "${cluster_zone}" <<< "$zone_list"; then
      log "Requested cluster zone '$cluster_zone' unavailable; using default zone '$default_zone'"
      cluster_zone="$default_zone"
    fi
  else
    cluster_zone="$default_zone"
  fi

  public_zone=${FIREWALL_PUBLIC_ZONE:-${FIREWALL_UI_ZONE:-$default_zone}}
  if [[ -n "$zone_list" ]]; then
    if ! grep -qw "${public_zone}" <<< "$zone_list"; then
      log "Requested public zone '$public_zone' unavailable; using default zone '$default_zone'"
      public_zone="$default_zone"
    fi
  else
    public_zone="$default_zone"
  fi

  for ip in "${ADDRESSES[@]}"; do
    local cidr="$ip/32"
    if ! remove_source_from_other_zones "$cidr" "$cluster_zone" "$zone_list"; then
      log "Skipped binding $cidr to zone '$cluster_zone'"
      continue
    fi
    firewall-cmd --permanent --zone="$cluster_zone" --add-source="$cidr" >/dev/null
    firewall-cmd --zone="$cluster_zone" --add-source="$cidr" >/dev/null
  done

  if (( ALLOW_SSH )); then
    firewall-cmd --permanent --zone="$cluster_zone" --add-service=ssh >/dev/null
    firewall-cmd --zone="$cluster_zone" --add-service=ssh >/dev/null
  fi

  for port in "${PUBLIC_PORTS[@]}"; do
    [[ -z "$port" ]] && continue
    if [[ ! $port =~ ^[0-9]+$ ]]; then
      log "Skipping invalid public port '$port'"
      continue
    fi
    if ! firewall-cmd --zone="$public_zone" --query-port="${port}/tcp" >/dev/null 2>&1; then
      firewall-cmd --zone="$public_zone" --add-port="${port}/tcp" >/dev/null
    fi
    if ! firewall-cmd --permanent --zone="$public_zone" --query-port="${port}/tcp" >/dev/null 2>&1; then
      firewall-cmd --permanent --zone="$public_zone" --add-port="${port}/tcp" >/dev/null
    fi
  done

  firewall-cmd --reload >/dev/null
  log "firewalld zone '$cluster_zone' now trusts cluster addresses"
  if (( ${#PUBLIC_PORTS[@]} )); then
    log "firewalld zone '$public_zone' exposes external ports: ${PUBLIC_PORTS[*]}"
  fi
  return 0
}

configure_iptables() {
  if ! command -v iptables >/dev/null 2>&1; then
    return 1
  fi

  local backup="/var/backups/spark-firewall-$(date +%Y%m%d%H%M%S).rules"
  mkdir -p /var/backups
  iptables-save > "$backup"
  log "Saved current iptables rules to $backup"

  for ip in "${ADDRESSES[@]}"; do
    iptables -C INPUT -s "$ip" -j ACCEPT 2>/dev/null || iptables -I INPUT 1 -s "$ip" -j ACCEPT
    iptables -C OUTPUT -d "$ip" -j ACCEPT 2>/dev/null || iptables -I OUTPUT 1 -d "$ip" -j ACCEPT
    if (( ALLOW_SSH )); then
      iptables -C INPUT -p tcp -s "$ip" --dport 22 -j ACCEPT 2>/dev/null || iptables -I INPUT 1 -p tcp -s "$ip" --dport 22 -j ACCEPT
      iptables -C OUTPUT -p tcp -d "$ip" --sport 22 -j ACCEPT 2>/dev/null || iptables -I OUTPUT 1 -p tcp -d "$ip" --sport 22 -j ACCEPT
    fi
  done

  if command -v iptables-save >/dev/null 2>&1; then
    iptables-save > /etc/iptables/rules.v4
  fi
  log "iptables updated for cluster addresses"
  return 0
}

main() {
  for i in "${!ADDRESSES[@]}"; do
    log "node[$((i+1))]: ${HOSTNAMES[i]} -> ${ADDRESSES[i]}"
  done

  update_hosts

  if configure_firewalld; then
    log "Firewall configuration complete"
    return 0
  fi

  if configure_iptables; then
    log "Firewall configuration complete via iptables"
    return 0
  fi

  echo "No supported firewall tooling found (firewalld or iptables)" >&2
  exit 1
}

main
