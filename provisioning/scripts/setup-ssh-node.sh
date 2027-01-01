#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'USAGE'
Usage: ${0##*/} --pubkey <path> [--private-key <path>] [--user spark] \
                  [--known-hosts <path>] [--disable-password]

Install the supplied SSH public key into the specified user's authorized_keys,
optionally drop a known_hosts file, and (if requested) harden sshd to accept
key auth only.
USAGE
}

PUBKEY=""
PRIVATE_KEY=""
SSH_USER="spark"
KNOWN_HOSTS=""
DISABLE_PASSWORD=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --pubkey)
      PUBKEY="$2"
      shift 2
      ;;
    --private-key)
      PRIVATE_KEY="$2"
      shift 2
      ;;
    --user)
      SSH_USER="$2"
      shift 2
      ;;
    --known-hosts)
      KNOWN_HOSTS="$2"
      shift 2
      ;;
    --disable-password)
      DISABLE_PASSWORD=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      usage
      exit 1
      ;;
  esac
done

if [[ -z "$PUBKEY" ]]; then
  echo "--pubkey is required" >&2
  usage
  exit 1
fi

if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
  echo "Run as root" >&2
  exit 1
fi

if [[ ! -f "$PUBKEY" ]]; then
  echo "Public key file not found: $PUBKEY" >&2
  exit 1
fi

if [[ -n "$PRIVATE_KEY" && ! -f "$PRIVATE_KEY" ]]; then
  echo "Private key file not found: $PRIVATE_KEY" >&2
  exit 1
fi

if ! id "$SSH_USER" >/dev/null 2>&1; then
  echo "User not found: $SSH_USER" >&2
  exit 1
fi

USER_HOME=$(getent passwd "$SSH_USER" | cut -d: -f6)
SSH_DIR="$USER_HOME/.ssh"
AUTHORIZED_KEYS="$SSH_DIR/authorized_keys"

install -d -m 0700 -o "$SSH_USER" -g "$SSH_USER" "$SSH_DIR"
touch "$AUTHORIZED_KEYS"
chown "$SSH_USER":"$SSH_USER" "$AUTHORIZED_KEYS"
chmod 0600 "$AUTHORIZED_KEYS"

PUB_CONTENT=$(cat "$PUBKEY")
if ! grep -qxF "$PUB_CONTENT" "$AUTHORIZED_KEYS"; then
  echo "$PUB_CONTENT" >> "$AUTHORIZED_KEYS"
fi

if [[ -n "$PRIVATE_KEY" ]]; then
  DEST_KEY="$SSH_DIR/id_ed25519"
  if [[ -f "$DEST_KEY" && ! -L "$DEST_KEY" ]]; then
    cp "$DEST_KEY" "${DEST_KEY}.bak.$(date +%s)"
  fi
  install -m 0600 -o "$SSH_USER" -g "$SSH_USER" "$PRIVATE_KEY" "$DEST_KEY"
  install -m 0644 -o "$SSH_USER" -g "$SSH_USER" "$PUBKEY" "$SSH_DIR/id_ed25519.pub"
fi

if [[ -n "$KNOWN_HOSTS" ]]; then
  if [[ ! -f "$KNOWN_HOSTS" ]]; then
    echo "Known hosts file not found: $KNOWN_HOSTS" >&2
    exit 1
  fi
  install -m 0644 -o "$SSH_USER" -g "$SSH_USER" "$KNOWN_HOSTS" "$SSH_DIR/known_hosts"
fi

if (( DISABLE_PASSWORD )); then
  SSHD_CONFIG=/etc/ssh/sshd_config
  ensure_sshd_option() {
    local key="$1" value="$2"
    python3 - "$SSHD_CONFIG" "$key" "$value" <<'PY'
import re
import sys

path, key, value = sys.argv[1:4]
pattern = re.compile(r'^\s*#?\s*' + re.escape(key) + r'\b.*$', re.IGNORECASE)

with open(path, 'r', encoding='utf-8') as fh:
    lines = fh.readlines()

for idx, line in enumerate(lines):
    if pattern.match(line):
        lines[idx] = f"{key} {value}\n"
        break
else:
    lines.append(f"{key} {value}\n")

with open(path, 'w', encoding='utf-8') as fh:
    fh.writelines(lines)
PY
  }
  ensure_sshd_option PasswordAuthentication no
  ensure_sshd_option ChallengeResponseAuthentication no
  ensure_sshd_option PubkeyAuthentication yes

  if command -v systemctl >/dev/null 2>&1; then
    if systemctl list-unit-files | grep -q '^ssh\.service'; then
      systemctl restart ssh
    else
      systemctl restart sshd
    fi
  elif command -v service >/dev/null 2>&1; then
    if service sshd status >/dev/null 2>&1; then
      service sshd restart
    else
      service ssh restart
    fi
  else
    echo "Warning: unable to restart ssh service automatically" >&2
  fi
fi

echo "SSH key installed for $SSH_USER"
