#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'USAGE'
Usage: ${0##*/} [--hosts host1,host2] [--addresses-file path]
                 [--ports 22,7077,... | --port-range start:end | --full-range]

Check TCP connectivity from this node to peers across the supplied port list.
If neither --hosts nor --addresses-file is provided, provisioning/addresses.txt
is used by default.
USAGE
}

log() {
  printf '[port-audit] %s\n' "$*"
}

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
DEFAULT_ADDRESSES_FILE="$(cd "$SCRIPT_DIR/.." && pwd)/addresses.txt"

HOSTS=()
PORTS=()
PORT_RANGE=""
FULL_RANGE=0
ADDRESSES_FILE=""

DEFAULT_PORTS=(22 4040 7077 7078 7337 8080 8081 8088 10020 18080 19888)

sanitize_line() {
  local line="$1"
  line="${line%%#*}"
  line="${line//$'\t'/ }"
  line="${line//$'\r'/}"
  line="${line#${line%%[![:space:]]*}}"
  line="${line%${line##*[![:space:]]}}"
  printf '%s' "$line"
}

load_hosts_from_file() {
  local file="$1" raw cleaned
  if [[ ! -f "$file" ]]; then
    echo "addresses file not found: $file" >&2
    exit 1
  fi
  while IFS= read -r raw || [[ -n "$raw" ]]; do
    cleaned=$(sanitize_line "$raw")
    [[ -z "$cleaned" ]] && continue
    HOSTS+=("$cleaned")
  done < "$file"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --hosts)
      IFS=',' read -r -a HOSTS <<< "$2"
      shift 2
      ;;
    --addresses-file)
      ADDRESSES_FILE="$2"
      shift 2
      ;;
    --ports)
      IFS=',' read -r -a PORTS <<< "$2"
      shift 2
      ;;
    --port-range)
      PORT_RANGE="$2"
      shift 2
      ;;
    --full-range)
      FULL_RANGE=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

if [[ ${#HOSTS[@]} -eq 0 ]]; then
  if [[ -n "$ADDRESSES_FILE" ]]; then
    load_hosts_from_file "$ADDRESSES_FILE"
  else
    load_hosts_from_file "$DEFAULT_ADDRESSES_FILE"
  fi
fi

if [[ ${#HOSTS[@]} -eq 0 ]]; then
  echo "No hosts provided (use --hosts or ensure addresses file is populated)" >&2
  exit 1
fi

if [[ $FULL_RANGE -eq 1 && -n "$PORT_RANGE" ]]; then
  echo "Use either --full-range or --port-range, not both" >&2
  exit 1
fi

NC_BIN=""
for candidate in nc ncat netcat; do
  if command -v "$candidate" >/dev/null 2>&1; then
    NC_BIN="$candidate"
    break
  fi
done

if [[ -z "$NC_BIN" ]]; then
  echo "This script requires netcat (nc/ncat/netcat)" >&2
  exit 1
fi

build_port_list() {
  if [[ $FULL_RANGE -eq 1 ]]; then
    log "building full port list (0-65535); this may take a long time to scan"
    PORTS=()
    for ((p=0; p<=65535; p++)); do
      PORTS+=("$p")
    done
    return
  fi
  if [[ -n "$PORT_RANGE" ]]; then
    local start_raw="${PORT_RANGE%%:*}"
    local end_raw="${PORT_RANGE##*:}"
    if ! [[ "$start_raw" =~ ^[0-9]+$ && "$end_raw" =~ ^[0-9]+$ ]]; then
      echo "Invalid --port-range format; expected numeric start:end" >&2
      exit 1
    fi
    local start=$((10#$start_raw))
    local end=$((10#$end_raw))
    if (( start > end )); then
      echo "Invalid --port-range: start must be <= end" >&2
      exit 1
    fi
    PORTS=()
    for ((p=start; p<=end; p++)); do
      PORTS+=("$p")
    done
    return
  fi
  if [[ ${#PORTS[@]} -eq 0 ]]; then
    PORTS=("${DEFAULT_PORTS[@]}")
  fi
}

build_port_list

fail_count=0
for host in "${HOSTS[@]}"; do
  log "testing host $host"
  for port in "${PORTS[@]}"; do
    if "$NC_BIN" -z -w2 "$host" "$port" >/dev/null 2>&1; then
      log "  [ok] tcp/$port"
    else
      log "  [fail] tcp/$port"
      ((fail_count++))
    fi
  done
  if [[ $FULL_RANGE -eq 1 || -n "$PORT_RANGE" ]]; then
    log "  (range contains ${#PORTS[@]} ports)"
  fi
done

if [[ $fail_count -gt 0 ]]; then
  log "completed with $fail_count failures"
  exit 2
fi

log "all tests passed"
