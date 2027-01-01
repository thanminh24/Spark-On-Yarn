#!/usr/bin/env bash
set -euo pipefail

readonly SPARK_VERSION=3.5.6
readonly SPARK_DIST="spark-${SPARK_VERSION}-bin-hadoop3"
readonly SPARK_TARBALL="${SPARK_DIST}.tgz"

FORCE=0
KEEP_HOSTS=0

usage() {
  cat <<USAGE
Usage: ${0##*/} [--force] [--keep-hosts]

Removes the Spark thin client installation beneath SPARK_CLIENT_HOME.
USAGE
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --force)
      FORCE=1
      shift
      ;;
    --keep-hosts)
      KEEP_HOSTS=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "[uninstall] unknown option: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
  echo "[uninstall] must be run as root" >&2
  exit 1
fi

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/../.." && pwd)
ENV_FILE="$SCRIPT_DIR/client.env"
SPARK_ARCHIVE="$REPO_ROOT/artifacts/$SPARK_TARBALL"

if [[ ! -f "$ENV_FILE" ]]; then
  echo "[uninstall] env file not found at $ENV_FILE" >&2
  exit 1
fi

tmp_env=$(mktemp)
trap 'rm -f "$tmp_env"' EXIT
python3 - "$ENV_FILE" "$tmp_env" <<'PY'
import sys
src, dst = sys.argv[1], sys.argv[2]
with open(src, 'r', encoding='utf-8', errors='ignore') as fin:
    data = fin.read()
normalized = data.replace('\r\n', '\n').replace('\r', '\n')
with open(dst, 'w', encoding='utf-8') as fout:
    fout.write(normalized)
PY
set -a
# shellcheck disable=SC1090
. "$tmp_env"
set +a

SPARK_CLIENT_HOME=${SPARK_CLIENT_HOME:?client.env must define SPARK_CLIENT_HOME}

if [[ $FORCE -eq 0 ]]; then
  read -rp "This will remove $SPARK_CLIENT_HOME. Continue? [y/N] " reply
  case "$reply" in
    y|Y|yes|YES) ;;
    *) echo "[uninstall] aborted"; exit 0 ;;
  esac
fi

rm -rf "$SPARK_CLIENT_HOME"

PROFILE="/etc/profile.d/spark-client.sh"
if [[ -f $PROFILE ]]; then
  rm -f "$PROFILE"
  echo "[uninstall] removed $PROFILE"
fi

if [[ $KEEP_HOSTS -eq 0 ]]; then
  HOSTS_FILE="/etc/hosts"
  BACKUP="/etc/hosts.spark-client.bak"
  MARKER_BEGIN="# spark-client managed begin"
  MARKER_END="# spark-client managed end"
  if [[ -f $BACKUP ]]; then
    cp "$BACKUP" "$HOSTS_FILE"
    echo "[uninstall] restored hosts file from $BACKUP"
  else
    tmp=$(mktemp)
    awk -v begin="$MARKER_BEGIN" -v end="$MARKER_END" 'BEGIN{skip=0}
      $0==begin{skip=1; next}
      $0==end{skip=0; next}
      skip==0{print $0}
    ' "$HOSTS_FILE" > "$tmp"
    mv "$tmp" "$HOSTS_FILE"
    echo "[uninstall] removed spark-client block from hosts"
  fi
fi

MANIFEST="$SPARK_CLIENT_HOME/install.manifest"
if [[ -f $MANIFEST ]]; then
  echo "[uninstall] packages installed during setup:"
  cat "$MANIFEST"
fi

if [[ -f $SPARK_ARCHIVE ]]; then
  rm -f "$SPARK_ARCHIVE"
  echo "[uninstall] removed cached archive $SPARK_ARCHIVE"
fi

echo "[uninstall] completed"
