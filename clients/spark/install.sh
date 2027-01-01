#!/usr/bin/env bash
set -euo pipefail

readonly SPARK_VERSION=3.5.6
readonly SPARK_DIST="spark-${SPARK_VERSION}-bin-hadoop3"
readonly SPARK_TARBALL="${SPARK_DIST}.tgz"

usage() {
  cat <<USAGE
Usage: ${0##*/} [options]

Options:
  --test                 Use test-mode defaults (spark-master -> 192.0.2.17)
  --rm-ip <ip>           ResourceManager IP address for /etc/hosts entry
  --owner <user>         Chown /opt/spark to the specified user:group after install
  --force                Reinstall Spark even if an existing tree is detected
  -archive               Archive the resulting Spark client tree into spark_client.tgz
  -h, --help             Show this help message
USAGE
}

require_root() {
  if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
    echo "[install] must be run as root" >&2
    exit 1
  fi
}

parse_args() {
  RM_IP=""
  OWNER=""
  FORCE=0
  TEST_MODE=0
  ARCHIVE=0

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --test)
        TEST_MODE=1
        shift
        ;;
      -archive|--archive)
        ARCHIVE=1
        shift
        ;;
      --rm-ip)
        RM_IP="$2"
        shift 2
        ;;
      --owner)
        OWNER="$2"
        shift 2
        ;;
      --force)
        FORCE=1
        shift
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        echo "[install] unknown option: $1" >&2
        usage >&2
        exit 1
        ;;
    esac
  done
}

parse_os() {
  if [[ -e /etc/os-release ]]; then
    # shellcheck disable=SC1091
    . /etc/os-release
  else
    echo "[install] cannot determine OS (missing /etc/os-release)" >&2
    exit 1
  fi

  case ${ID_LIKE:-$ID} in
    *debian*)
      PKG_MGR="apt"
      PKG_UPDATE="apt-get update"
      PKG_INSTALL="apt-get install -y"
      PKGS=(openjdk-11-jre-headless python3 python3-venv python3-pip curl jq awscli tar gzip gettext-base maven)
      ;;
    *rhel*|*fedora*|*centos*)
      PKG_MGR="yum"
      if command -v dnf >/dev/null 2>&1; then
        PKG_MGR="dnf"
      fi
      PKG_UPDATE="$PKG_MGR makecache"
      PKG_INSTALL="$PKG_MGR install -y"
      PKGS=(java-11-openjdk-headless python3 python3-pip python3-virtualenv curl jq awscli tar gzip gettext maven)
      ;;
    *)
      echo "[install] unsupported distribution: ${ID:-unknown}" >&2
      exit 1
      ;;
  esac
}

install_packages() {
  echo "[install] installing prerequisites via $PKG_MGR"
  eval "$PKG_UPDATE"
  eval "$PKG_INSTALL ${PKGS[*]}"
}

ensure_paths() {
  mkdir -p "$SPARK_CLIENT_HOME"
}

ensure_spark_archive() {
  local archive_dir="$(dirname "$SPARK_ARCHIVE")"
  mkdir -p "$archive_dir"

  if [[ -f "$SPARK_ARCHIVE" ]]; then
    echo "[install] found Spark archive at $SPARK_ARCHIVE"
    return
  fi

  local tmp="${SPARK_ARCHIVE}.tmp"
  echo "[install] downloading Spark ${SPARK_VERSION} ($SPARK_TARBALL)"
  local urls=(
    "https://downloads.apache.org/spark/spark-${SPARK_VERSION}/${SPARK_TARBALL}"
    "https://archive.apache.org/dist/spark/spark-${SPARK_VERSION}/${SPARK_TARBALL}"
  )
  local ok=0
  for url in "${urls[@]}"; do
    if curl -fL --retry 3 --connect-timeout 10 -o "$tmp" "$url"; then
      ok=1
      break
    fi
  done
  if [[ $ok -eq 0 ]]; then
    echo "[install] failed to download $SPARK_TARBALL" >&2
    rm -f "$tmp"
    exit 1
  fi

  mv "$tmp" "$SPARK_ARCHIVE"
}

extract_spark() {
  ensure_spark_archive

  if [[ -x "$SPARK_HOME/bin/spark-submit" && $FORCE -eq 0 ]]; then
    echo "[install] Spark already present at $SPARK_HOME (use --force to replace)"
    return
  fi

  rm -rf "$SPARK_HOME"
  local tmpdir
  tmpdir=$(mktemp -d)
  tar -xf "$SPARK_ARCHIVE" -C "$tmpdir"
  local extracted="$tmpdir/$SPARK_DIST"
  if [[ ! -d "$extracted" ]]; then
    echo "[install] archive did not contain expected directory" >&2
    rm -rf "$tmpdir"
    exit 1
  fi
  mv "$extracted" "$SPARK_HOME"
  rm -rf "$tmpdir"
  chown -R root:root "$SPARK_HOME"
  chmod -R go-w "$SPARK_HOME"
}

copy_env() {
  install -m 0640 "$CLIENT_ROOT/client.env" "$SPARK_CONF_DIR/client.env"
}

copy_hadoop_configs() {
  local src="$REPO_ROOT/conf/hadoop/common"
  if [[ -d "$src" ]]; then
    shopt -s nullglob
    for xml in core-site.xml yarn-site.xml mapred-site.xml; do
      if [[ -f "$src/$xml" ]]; then
        install -m 0644 "$src/$xml" "$SPARK_CONF_DIR/$xml"
      fi
    done
    shopt -u nullglob
  fi
}

resolve_dependency_jars() {
  local fetch="$REPO_ROOT/deps/fetch.sh"
  if [[ -x "$fetch" ]]; then
    echo "[install] updating Spark dependency jars"
    if ! bash "$fetch"; then
      echo "[install] deps/fetch.sh failed" >&2
      exit 1
    fi
  else
    echo "[install][warn] missing $fetch; dependency jars may be stale" >&2
  fi
}

copy_dependency_jars() {
  local dependency_dir="$REPO_ROOT/deps/spark-deps/target/dependency"
  local dest="$SPARK_HOME/jars"
  mkdir -p "$dest"
  if [[ ! -d "$dependency_dir" ]]; then
    echo "[install][warn] dependency directory $dependency_dir missing; skipping copy"
    return
  fi
  shopt -s nullglob
  for jar in "$dependency_dir"/*.jar "$REPO_ROOT/deps/spark-deps/target"/spark-deps-*.jar; do
    [[ -e "$jar" ]] || continue
    install -m 0644 "$jar" "$dest/${jar##*/}"
  done
  shopt -u nullglob

  # Drop legacy thin Iceberg AWS jars if present; the bundle variant contains all
  # required classes (including the AWS SDK v2) and avoids NoClassDefFoundError
  for legacy in "$dest"/iceberg-aws.jar "$dest"/iceberg-aws-*.jar; do
    [[ -e "$legacy" ]] || continue
    [[ "$legacy" == *aws-bundle* ]] && continue
    rm -f "$legacy"
  done
}

install_profile_snippet() {
  local profile="/etc/profile.d/spark-client.sh"
  cat <<EOF > "$profile"
# Generated by spark-client install.sh
if [ -f "$SPARK_CLIENT_HOME/conf/client.env" ]; then
  # shellcheck disable=SC1091
  . "$SPARK_CLIENT_HOME/conf/client.env"
fi
export SPARK_HOME="$SPARK_CLIENT_HOME"
export HADOOP_HOME="$SPARK_CLIENT_HOME"
export HADOOP_CONF_DIR="${HADOOP_CONF_DIR:-$SPARK_CLIENT_HOME/conf}"
export SPARK_CONF_DIR="${SPARK_CONF_DIR:-$SPARK_CLIENT_HOME/conf}"
case ":\$PATH:" in
  *:"$SPARK_CLIENT_HOME/bin":*) ;;
  *) PATH="$SPARK_CLIENT_HOME/bin:$SPARK_CLIENT_HOME/sbin:\$PATH" ;;
esac
export PATH
EOF
  chmod 0644 "$profile"
}

update_hosts() {
  local host="$1"
  local ip="$2"
  if [[ -z "$host" || -z "$ip" ]]; then
    echo "[install] skipping /etc/hosts update (host or IP empty)"
    return
  fi

  local hosts_file="/etc/hosts"
  local backup="/etc/hosts.spark-client.bak"
  local marker_begin="# spark-client managed begin"
  local marker_end="# spark-client managed end"

  if [[ ! -f "$backup" ]]; then
    cp "$hosts_file" "$backup"
  fi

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
    printf '%s\t%s\n' "$ip" "$host"
    echo "$marker_end"
  } > "$hosts_file"

  rm -f "$tmp"
}

render_defaults() {
  local master_defaults="$REPO_ROOT/conf/spark/master/spark-defaults.conf"
  if [[ ! -f "$master_defaults" ]]; then
    echo "[install][warn] missing $master_defaults; skipping spark-defaults copy" >&2
    return
  fi
  install -m 0644 "$master_defaults" "$SPARK_CONF_DIR/spark-defaults.conf"
}

copy_support_scripts() {
  local support_src="$CLIENT_ROOT/scripts"
  if [[ -d "$support_src" ]]; then
    install -m 0755 "$support_src"/* "$SPARK_CLIENT_HOME/scripts/" 2>/dev/null || true
  fi
}

write_manifest() {
  {
    printf 'packages\n'
    printf '%s\n' "${PKGS[@]}"
    printf '\nartifact\n%s\n' "$SPARK_TARBALL"
  } > "$SPARK_CLIENT_HOME/install.manifest"
}

archive_installation() {
  local archive_path="$REPO_ROOT/spark_client.tgz"
  echo "[install] archiving $SPARK_CLIENT_HOME to $archive_path"
  tar -czf "$archive_path" -C "$(dirname "$SPARK_CLIENT_HOME")" "$(basename "$SPARK_CLIENT_HOME")"
}

post_install_check() {
  local spark_submit="$SPARK_HOME/bin/spark-submit"
  if [[ -x "$spark_submit" ]]; then
    echo "[install] verifying spark-submit availability"
    if ! "$spark_submit" --version >/dev/null 2>&1; then
      echo "[install][warn] spark-submit --version reported an error" >&2
    fi
  else
    echo "[install][warn] spark-submit not found after install" >&2
  fi

  local required=("$SPARK_CONF_DIR/spark-defaults.conf" "$SPARK_CONF_DIR/core-site.xml" "$SPARK_CONF_DIR/yarn-site.xml")
  local missing=0
  for cfg in "${required[@]}"; do
    if [[ ! -f "$cfg" ]]; then
      echo "[install][warn] expected config missing: $cfg" >&2
      missing=1
    fi
  done
  (( missing == 0 )) && echo "[install] configuration files present"
}

prompt_rm_ip() {
  if [[ $TEST_MODE -eq 1 ]]; then
    RM_IP=${RM_IP:-192.0.2.17}
    echo "[install] test mode: mapping spark-master to $RM_IP"
    return
  fi

  if [[ -n "$RM_IP" ]]; then
    return
  fi

  while [[ -z "${RM_IP:-}" ]]; do
    read -rp "ResourceManager IP address: " RM_IP_INPUT
    RM_IP=${RM_IP_INPUT//[[:space:]]/}
  done
}

apply_owner() {
  if [[ -n "$OWNER" ]]; then
    chown -R "$OWNER" "$SPARK_CLIENT_HOME"
  fi
}

main() {
  parse_args "$@"
  require_root
  parse_os

  if [[ $TEST_MODE -eq 1 ]]; then
    FORCE=1
  fi

  CLIENT_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
  REPO_ROOT=$(cd "$CLIENT_ROOT/../.." && pwd)
  SPARK_ARCHIVE="$REPO_ROOT/artifacts/$SPARK_TARBALL"
  tmp_env=$(mktemp)
  trap 'rm -f "$tmp_env"' EXIT
  python3 - "$CLIENT_ROOT/client.env" "$tmp_env" <<'PY'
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
  SPARK_HOME="$SPARK_CLIENT_HOME"

  install_packages
  ensure_paths
  extract_spark

  SPARK_CONF_DIR=${SPARK_CONF_DIR:-$SPARK_CLIENT_HOME/conf}
  HADOOP_CONF_DIR=${HADOOP_CONF_DIR:-$SPARK_CLIENT_HOME/conf}

  mkdir -p "$SPARK_CONF_DIR" "$SPARK_CLIENT_HOME/logs" "$SPARK_CLIENT_HOME/tmp" "$SPARK_CLIENT_HOME/scripts"
  exec > >(tee -a "$SPARK_CLIENT_HOME/logs/install.log")
  exec 2>&1

  copy_env
  copy_hadoop_configs
  render_defaults
  resolve_dependency_jars
  copy_dependency_jars
  install_profile_snippet

  local rm_host="spark-master"

  prompt_rm_ip
  if [[ -n "$RM_IP" ]]; then
    update_hosts "$rm_host" "$RM_IP"
  fi

  copy_support_scripts
  write_manifest
  post_install_check
  apply_owner

  if [[ $ARCHIVE -eq 1 ]]; then
    archive_installation
  fi

  echo "[install] completed successfully"
}

main "$@"
