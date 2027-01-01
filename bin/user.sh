#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<EOF
Usage: $0 [--spark] [--airflow] [--all] [--remove]

Create local service users required by the Spark cluster setup.

  --spark     Target the spark user (create/update by default)
  --airflow   Target the airflow user (create/update by default)
  --all       Equivalent to --spark --airflow
  --remove    Remove the targeted users instead of creating them
  -h, --help  Show this message

You can pass multiple flags; --all is equivalent to --spark --airflow.
EOF
}

CREATE_SPARK=0
CREATE_AIRFLOW=0
REMOVE_MODE=0

if [[ $# -eq 0 ]]; then
  usage
  exit 1
fi

while [[ $# -gt 0 ]]; do
  case "$1" in
    --spark)
      CREATE_SPARK=1
      ;;
    --airflow)
      CREATE_AIRFLOW=1
      ;;
    --all)
      CREATE_SPARK=1
      CREATE_AIRFLOW=1
      ;;
    --remove)
      REMOVE_MODE=1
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
  shift
done

if [[ $CREATE_SPARK -eq 0 && $CREATE_AIRFLOW -eq 0 ]]; then
  echo "No user targets supplied." >&2
  usage
  exit 1
fi

create_user() {
  local username="$1" shell="$2" primary_group="${3:-}" groups="${4:-}" password="${5:-}" uid="${6:-}"
  local useradd_args=(-m -s "$shell")
  [[ -n "$primary_group" ]] && useradd_args+=(-g "$primary_group")
  [[ -n "$uid" ]] && useradd_args+=(-u "$uid")
  if [[ -n "$groups" ]]; then
    useradd_args+=(-G "$groups")
  fi
  if ! id "$username" >/dev/null 2>&1; then
    sudo useradd "${useradd_args[@]}" "$username"
    if [[ -n "$password" ]]; then
      echo "${username}:${password}" | sudo chpasswd
    fi
    echo "Created user ${username}"
  else
    echo "User ${username} already exists; updating shell/groups/password as needed."
    sudo usermod -s "$shell" "$username"
    [[ -n "$primary_group" ]] && sudo usermod -g "$primary_group" "$username"
    if [[ -n "$uid" ]]; then
      sudo usermod -u "$uid" "$username"
    fi
    if [[ -n "$password" ]]; then
      echo "${username}:${password}" | sudo chpasswd
    fi
  fi
  if [[ -n "$groups" ]]; then
    sudo usermod -aG "$groups" "$username"
  fi
  local owner_group
  if [[ -n "$primary_group" ]]; then
    owner_group="$primary_group"
  else
    owner_group="$username"
  fi
  if [[ -d "/home/${username}" ]]; then
    sudo chown -R "${username}:${owner_group}" "/home/${username}"
  fi
}

remove_user() {
  local username="$1"
  if ! id "$username" >/dev/null 2>&1; then
    echo "User ${username} not found; nothing to remove."
    return
  fi
  echo "Removing user ${username}"
  sudo pkill -u "$username" 2>/dev/null || true
  sudo userdel -r "$username"
}

if [[ $REMOVE_MODE -eq 1 ]]; then
  [[ $CREATE_SPARK -eq 1 ]] && remove_user spark
  [[ $CREATE_AIRFLOW -eq 1 ]] && remove_user airflow
else
  [[ $CREATE_SPARK -eq 1 ]] && create_user spark /bin/bash "" "wheel,root" "change-me-password"
  [[ $CREATE_AIRFLOW -eq 1 ]] && create_user airflow /bin/bash root "wheel" "airflow" 50000
fi
