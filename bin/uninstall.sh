#!/usr/bin/env bash
# Uninstall Hadoop/Spark cluster bits WITHOUT removing OS packages (dnf/yum).
# Safe by default (dry-run). Use --yes / -y / -yes to execute.

set -euo pipefail

MARKER="CLUSTER_SETUP"
BACKUP_ROOT="/var/backups/cluster-setup"

DRY_RUN=1
FORCE=0
VERBOSE=0

log()  { printf "[uninstall] %s\n" "$*"; }
warn() { printf "\033[33m[uninstall] %s\033[0m\n" "$*" >&2; }
err()  { printf "\033[31m[uninstall] %s\033[0m\n" "$*" >&2; }

run() {
  if [[ $DRY_RUN -eq 1 ]]; then
    echo "DRY-RUN: $*"
  else
    [[ $VERBOSE -eq 1 ]] && echo "+ $*"
    eval "$@"
  fi
}

usage() {
  cat <<EOF
Usage: $0 [--yes|-y|-yes] [--force] [--verbose]

  --yes | -y | -yes  execute changes (otherwise dry-run)
  --force            proceed even if backups are missing / remove non-RPM dirs aggressively
  --verbose          print commands while executing

This script:
  - stops/disables Hadoop/YARN/MapReduce/Spark services (auto-discovered)
  - removes managed systemd unit files
  - kills leftover Hadoop/Spark Java processes
  - restores modified system files from backups (if available)
  - removes config/data/log dirs created by tarball installs (RPM-owned paths are preserved)
  - DOES NOT remove OS packages installed via dnf/yum
EOF
}

# ---- Arg parsing ----
while [[ $# -gt 0 ]]; do
  case "$1" in
    --yes|-y|-yes)
      DRY_RUN=0
      log "Dry-run disabled: changes will be executed"
      shift
      ;;
    --force)
      FORCE=1
      log "Force mode enabled: will remove non-RPM dirs"
      shift
      ;;
    --verbose)
      VERBOSE=1
      log "Verbose mode enabled: will print executed commands"
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      err "Unknown arg: $1"
      usage
      exit 1
      ;;
  esac
done

require_root() {
  if [[ $EUID -ne 0 ]]; then
    err "Please run as root (sudo)."
    exit 1
  fi
}

have_cmd() { command -v "$1" &>/dev/null; }

# ---- Discover services & paths ----
SYSTEMD_UNITS=()
discover_units() {
  if have_cmd systemctl; then
    mapfile -t found < <(systemctl list-unit-files --no-legend 2>/dev/null \
      | awk '{print $1}' \
      | egrep -i '(^|/)(hadoop|yarn|mapred|mapreduce|spark).*\.(service|timer)$' || true)
    # Add commonly used unit names
    found+=( hadoop-historyserver.service hadoop-mapreduce-historyserver.service \
             hadoop-namenode.service hadoop-datanode.service \
             yarn-resourcemanager.service yarn-nodemanager.service \
             spark-historyserver.service )
    # Uniq
    mapfile -t SYSTEMD_UNITS < <(printf "%s\n" "${found[@]}" | awk 'NF' | sort -u)
  fi
}

PROFILE_SNIPPETS=(/etc/profile.d/hadoop.sh /etc/profile.d/spark.sh)

SYSTEM_FILES_MAYBE_MODIFIED=(/etc/hosts /etc/security/limits.conf /etc/sysctl.conf)

DIRS_TO_REMOVE=(
  # Common tarball installs and cluster-created dirs
  /opt/hadoop /opt/spark  \
  /var/log/hadoop /var/log/spark /var/lib/hadoop /var/lib/spark /var/run/hadoop /var/run/spark \
  /etc/hadoop /etc/spark
)

RPM_OWNED() {
  if have_cmd rpm; then
    rpm -qf "$1" &>/dev/null
  else
    return 1
  fi
}

discover_paths() {
  # Discover via binaries in PATH
  for b in hadoop yarn mapred spark-submit spark-shell spark-sql pyspark; do
    if have_cmd "$b"; then
      t="$(readlink -f "$(command -v "$b")" || true)"
      base="$(dirname "$t")"
      # Traverse up to find likely roots
      for up in "$base" "$(dirname "$base")" "$(dirname "$(dirname "$base")")"; do
        case "$up" in
          */hadoop*|*/spark*)
            if [[ -d "$up" ]]; then DIRS_TO_REMOVE+=("$up"); fi
          ;;
        esac
      done
    fi
  done

  # Common filesystem locations
  for p in /opt /usr/local /usr/lib /usr/lib64; do
    for name in hadoop* spark*; do
      if [[ -d "$p/$name" ]]; then DIRS_TO_REMOVE+=("$p/$name"); fi
    done
  done

  # Config trees
  for etcd in /etc/hadoop /etc/spark; do
    [[ -d "$etcd" ]] && DIRS_TO_REMOVE+=("$etcd")
  done

  # Logs/run/lib leftovers
  for root in /var/log /var/lib /var/run; do
    for name in hadoop* yarn* mapred* spark*; do
      if [[ -d "$root/$name" ]]; then DIRS_TO_REMOVE+=("$root/$name"); fi
    done
  done

  # Uniq list
  mapfile -t DIRS_TO_REMOVE < <(printf "%s\n" "${DIRS_TO_REMOVE[@]}" | awk 'NF' | sort -u)
}

# ---- Actions ----
systemd_stop_disable() {
  for unit in "${SYSTEMD_UNITS[@]}"; do
    if systemctl list-unit-files --no-legend 2>/dev/null | awk '{print $1}' | grep -qx "$unit"; then
      log "Stopping $unit (if running)…"
      run "systemctl stop '$unit' 2>/dev/null || true"
      log "Disabling $unit…"
      run "systemctl disable '$unit' 2>/dev/null || true"
    fi
  done
}

systemd_remove_units() {
  local removed_any=0
  for unit in "${SYSTEMD_UNITS[@]}"; do
    for d in /etc/systemd/system /usr/lib/systemd/system; do
      if [[ -f "$d/$unit" ]]; then
        log "Removing unit $d/$unit"
        run "rm -f '$d/$unit'"
        removed_any=1
      fi
    done
  done
  if [[ $removed_any -eq 1 ]]; then
    log "Reloading systemd daemon…"
    run "systemctl daemon-reload"
  fi
}

kill_leftover_processes() {
  local pids
  pids=$(ps -eo pid,cmd | egrep 'java .* (hadoop|yarn|mapred|spark)([^a-zA-Z0-9]|$)' | awk '{print $1}' || true)
  if [[ -n "${pids}" ]]; then
    warn "Killing leftover Hadoop/Spark processes: ${pids}"
    if [[ $DRY_RUN -eq 1 ]]; then
      echo "DRY-RUN: kill -9 ${pids}"
    else
      kill -9 ${pids} || true
    fi
  fi
}

restore_from_backups_or_sanitize() {
  for f in "${SYSTEM_FILES_MAYBE_MODIFIED[@]}"; do
    local latest_bak=""
    if [[ -d "${BACKUP_ROOT}" ]]; then
      latest_bak=$(ls -1t "${BACKUP_ROOT}"/*"$(basename "${f}")".bak 2>/dev/null | head -n1 || true)
    fi
    if [[ -n "${latest_bak}" ]]; then
      log "Restoring ${f} from backup ${latest_bak}"
      run "cp -f '${latest_bak}' '${f}'"
    else
      if [[ $FORCE -eq 1 && -f "${f}" ]]; then
        log "No backup for ${f}; removing any # ${MARKER} lines"
        run "sed -i '/# *${MARKER}/d' '${f}'"
      elif [[ -f "${f}" ]]; then
        warn "No backup for ${f}. Use --force to strip ${MARKER} lines."
      fi
    fi
  done
}

remove_profile_snippets() {
  for f in "${PROFILE_SNIPPETS[@]}"; do
    if [[ -f "${f}" ]]; then
      log "Removing ${f}"
      run "rm -f '${f}'"
    fi
  done
}

should_remove_dir() {
  local d="$1"
  # Keep package-owned directories unless --force
  if RPM_OWNED "$d"; then
    if [[ $FORCE -eq 1 ]]; then
      warn "Directory $d is owned by package $(rpm -qf "$d" 2>/dev/null), but --force given — will remove."
      return 0
    else
      log "Skipping $d (owned by package $(rpm -qf "$d" 2>/dev/null))"
      return 1
    fi
  fi
  return 0
}

remove_directories() {
  local removed_any=0
  for d in "${DIRS_TO_REMOVE[@]}"; do
    [[ -e "$d" ]] || continue
    if should_remove_dir "$d"; then
      log "Removing $d"
      run "rm -rf --one-file-system '$d'"
      removed_any=1
    fi
  done
  if [[ $removed_any -eq 0 ]]; then
    warn "No matching directories to remove (or all were RPM-owned)."
  fi
}

remove_orphan_symlinks() {
  for link in hadoop hdfs yarn mapred spark-shell spark-submit spark-sql pyspark; do
    if [[ -L "/usr/local/bin/${link}" ]]; then
      log "Removing symlink /usr/local/bin/${link}"
      run "rm -f '/usr/local/bin/${link}'"
    fi
  done
}

main() {
  require_root
  echo "============================================================"
  echo " Hadoop/Spark cluster uninstall (packages via dnf are kept) "
  echo " Mode: $([[ $DRY_RUN -eq 1 ]] && echo DRY-RUN || echo LIVE)"
  echo "============================================================"

  discover_units
  discover_paths

  if [[ $VERBOSE -eq 1 ]]; then
    echo "Units discovered:"
    printf "  - %s\n" "${SYSTEMD_UNITS[@]}" | sed 's/^/+ /'
    echo "Directories queued for removal:"
    printf "  - %s\n" "${DIRS_TO_REMOVE[@]}" | sed 's/^/+ /'
  fi

  systemd_stop_disable
  kill_leftover_processes
  systemd_remove_units
  remove_profile_snippets
  restore_from_backups_or_sanitize
  remove_directories
  remove_orphan_symlinks

  log "Done."
  if [[ $DRY_RUN -eq 1 ]]; then
    echo
    warn "This was a DRY-RUN. To actually uninstall, re-run with: $0 --yes"
  fi
}

main "$@"
