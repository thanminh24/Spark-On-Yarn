#!/usr/bin/env bash
set -uo pipefail

# -----------------------------
# Config / CLI defaults
# -----------------------------
ROLE="${1:-}" # master | worker

BASE="/opt"
SETUP="$(cd "$(dirname "$0")/.." && pwd)"
ARTIFACTS="${SETUP}/artifacts"

# Pre-extracted directories (desired, but we can download if missing)
HADOOP_SRC="${ARTIFACTS}/hadoop"
SPARK_SRC="${ARTIFACTS}/spark"
HADOOP_HOME="/opt/hadoop"
SPARK_HOME="/opt/spark"

JAR_SOURCE_DIR_HADOOP="$SETUP/deps/hadoop-deps/target/dependency"
JAR_SOURCE_DIR_SPARK="$SETUP/deps/spark-deps/target/dependency"
SPARK_JAR_DEST="/opt/spark/jars"
HADOOP_JAR_DEST="/opt/hadoop/share/hadoop/common/lib"
HADOOP_CONFIG_DEST="/opt/hadoop/etc/hadoop"
SPARK_CONFIG_DEST="/opt/spark/conf"
SYSTEMD_DEST="/etc/systemd/system"

# Versions (UPDATED Hadoop)
SPARK_VER="3.5.6"
HADOOP_VER="3.3.4"
SPARK_HADOOP_TAG="hadoop3"  # prebuilt variant to fetch

# -----------------------------
# Basic validation
# -----------------------------
if [[ "${ROLE}" != "master" && "${ROLE}" != "worker" ]]; then
  echo "Usage: $0 <master|worker>"; exit 2
fi
if [[ "$(id -u)" -ne 0 ]]; then
  echo "Run as root (sudo $0 master|worker)"; exit 1
fi

CREATE_AIRFLOW_USER="${CREATE_AIRFLOW_USER:-1}"

echo "[User] Provisioning service accounts via user.sh…"
USER_FLAGS=(--spark)
if [[ "${CREATE_AIRFLOW_USER}" == "1" ]]; then
  USER_FLAGS+=(--airflow)
else
  echo "Skipping airflow user creation (CREATE_AIRFLOW_USER=${CREATE_AIRFLOW_USER})"
fi
if ! "${SETUP}/bin/user.sh" "${USER_FLAGS[@]}"; then
  echo "Error: Failed to ensure required users via user.sh"
  exit 1
fi

# -----------------------------
# Helpers for downloads
# -----------------------------
mkdir -p "${ARTIFACTS}"

# Exact tarball names + URLs
HADOOP_TARBALL="hadoop-${HADOOP_VER}.tar.gz"
SPARK_TARBALL="spark-${SPARK_VER}-bin-${SPARK_HADOOP_TAG}.tgz"

HADOOP_URL_ARCHIVE="https://archive.apache.org/dist/hadoop/common/hadoop-${HADOOP_VER}/${HADOOP_TARBALL}"
SPARK_URL_MAIN="https://downloads.apache.org/spark/spark-${SPARK_VER}/${SPARK_TARBALL}"
SPARK_URL_ARCHIVE="https://archive.apache.org/dist/spark/spark-${SPARK_VER}/${SPARK_TARBALL}"

# fetch into artifacts/, skip download if tarball already exists, then extract into dest_dir
fetch_into_artifacts_and_extract() {
  # $1=name_prefix (e.g. hadoop-3.3.4 or spark-3.5.6-bin-hadoop3)
  # $2=tarball_filename (e.g. hadoop-3.3.4.tar.gz)
  # $3=dest_dir (e.g. $ARTIFACTS/hadoop)
  # $4..=urls
  local name="$1"; shift
  local tarball="$1"; shift
  local dest_dir="$1"; shift
  local urls=("$@")

  local tarpath="${ARTIFACTS}/${tarball}"

  echo " - Ensuring ${name} (tar=${tarball}) ready at ${dest_dir}…"

  # If already extracted, skip
  if [[ -d "${dest_dir}" ]]; then
    echo "   Found extracted dir ${dest_dir}; skipping download/extract."
    return 0
  fi

  # If tarball missing, download into artifacts/
  if [[ -f "${tarpath}" ]]; then
    echo "   Found existing tarball ${tarpath}; skipping download."
  else
    local ok=0
    for url in "${urls[@]}"; do
      echo "   Downloading ${tarball} from ${url}"
      if curl -fL --connect-timeout 10 --retry 3 -o "${tarpath}" "${url}"; then
        ok=1; break
      fi
    done
    if [[ $ok -ne 1 ]]; then
      echo "Error: Failed to download ${tarball} from all sources."
      return 1
    fi
  fi

  # Extract tarball (creates a versioned dir in artifacts/)
  echo "   Extracting ${tarpath} into ${ARTIFACTS}…"
  tar -xzf "${tarpath}" -C "${ARTIFACTS}"

  # Find extracted dir; prefer exact ${name} first
  local src_dir
  if [[ -d "${ARTIFACTS}/${name}" ]]; then
    src_dir="${ARTIFACTS}/${name}"
  else
    src_dir="$(find "${ARTIFACTS}" -mindepth 1 -maxdepth 1 -type d -name "${name}*" | head -n1)"
  fi
  if [[ -z "${src_dir}" ]]; then
    echo "Error: Could not find extracted directory for ${name} after untar."
    return 1
  fi

  # Normalize to dest_dir (artifacts/hadoop or artifacts/spark)
  rm -rf "${dest_dir}"
  mv "${src_dir}" "${dest_dir}"
  echo "   ${name} extracted to ${dest_dir}"
}

echo "[1/8] Installing OS prerequisites…"
if ! dnf -y install --allowerasing --setopt=install_weak_deps=False \
  --exclude=openssl-fips-provider \
  java-11-openjdk-devel java-11-openjdk-headless python3 \
  tar firewalld chrony policycoreutils-python-utils maven curl unzip; then
  echo "dnf failed; try: dnf clean packages && rerun"; exit 1
fi
sudo systemctl enable --now firewalld chronyd || true

echo "[2/8] Applying cluster network prerequisites…"
APPLY_FIREWALL=${APPLY_FIREWALL:-1}
APPLY_SSH_SETUP=${APPLY_SSH_SETUP:-1}
FIREWALL_HELPER="$SETUP/provisioning/scripts/configure-firewall.sh"
ADDRESS_LIST="$SETUP/provisioning/addresses.txt"

if [[ "$APPLY_FIREWALL" -eq 1 ]]; then
  if [[ -x "$FIREWALL_HELPER" && -f "$ADDRESS_LIST" ]]; then
    if ! "$FIREWALL_HELPER" "$ADDRESS_LIST"; then
      echo "[network][warn] firewall helper reported an error" >&2
    fi
  else
    echo "[network][warn] skipping firewall helper (missing script or addresses.txt)" >&2
  fi
else
  echo "[network] Skipping firewall helper (APPLY_FIREWALL=$APPLY_FIREWALL)"
fi

if [[ "$APPLY_SSH_SETUP" -eq 1 ]]; then
  SSH_SETUP_SCRIPT="$SETUP/provisioning/scripts/setup-ssh-node.sh"
  SSH_CLUSTER_USER="${SSH_CLUSTER_USER:-spark}"
  SSH_PUBKEY_PATH="${SSH_PUBKEY_PATH:-$SETUP/provisioning/keys/spark-cluster.pub}"
  SSH_PRIVATE_KEY_PATH="${SSH_PRIVATE_KEY_PATH:-$SETUP/provisioning/keys/spark-cluster}"
  SSH_KNOWN_HOSTS_PATH="${SSH_KNOWN_HOSTS_PATH:-$SETUP/provisioning/keys/spark-known_hosts}"
  if [[ -x "$SSH_SETUP_SCRIPT" && -f "$SSH_PUBKEY_PATH" ]]; then
    SSH_ARGS=(--pubkey "$SSH_PUBKEY_PATH" --user "$SSH_CLUSTER_USER")
    if [[ -f "$SSH_PRIVATE_KEY_PATH" ]]; then
      SSH_ARGS+=(--private-key "$SSH_PRIVATE_KEY_PATH")
    fi
    if [[ -f "$SSH_KNOWN_HOSTS_PATH" ]]; then
      SSH_ARGS+=(--known-hosts "$SSH_KNOWN_HOSTS_PATH")
    fi
    if [[ "${DISABLE_PASSWORD_AUTH:-0}" -eq 1 ]]; then
      SSH_ARGS+=(--disable-password)
    fi
    if ! "$SSH_SETUP_SCRIPT" "${SSH_ARGS[@]}"; then
      echo "[ssh][warn] setup script reported an error" >&2
    fi
  else
    echo "[ssh][warn] skipping ssh setup (missing script or public key)" >&2
  fi
else
  echo "[ssh] Skipping ssh helper (APPLY_SSH_SETUP=$APPLY_SSH_SETUP)"
fi

echo "[3/8] Acquiring artifacts (download if missing; always into artifacts/)…"
# Hadoop 3.3.4 -> hadoop-3.3.4.tar.gz from archive
fetch_into_artifacts_and_extract "hadoop-${HADOOP_VER}" "${HADOOP_TARBALL}" "${HADOOP_SRC}" "${HADOOP_URL_ARCHIVE}"
# Spark 3.5.6 (Hadoop 3) -> spark-3.5.6-bin-hadoop3.tgz (try downloads, then archive)
fetch_into_artifacts_and_extract "spark-${SPARK_VER}-bin-${SPARK_HADOOP_TAG}" "${SPARK_TARBALL}" "${SPARK_SRC}" "${SPARK_URL_MAIN}" "${SPARK_URL_ARCHIVE}"

echo "[4/8] Installing Hadoop ${HADOOP_VER}…"
if [[ ! -d "${HADOOP_SRC}" ]]; then
  echo "Error: Hadoop directory ${HADOOP_SRC} not found after acquisition."; exit 1
fi
if [[ ! -d "${HADOOP_SRC}/bin" || ! -d "${HADOOP_SRC}/etc" || ! -d "${HADOOP_SRC}/share" ]]; then
  echo "Error: ${HADOOP_SRC} is not a valid Hadoop install (missing bin/, etc/, or share/)."; exit 1
fi
echo " - Installing Hadoop into ${BASE}…"
rm -rf "${HADOOP_HOME}" || true
cp -r "${HADOOP_SRC}" "${HADOOP_HOME}"
chown -R spark:spark "${HADOOP_HOME}"
chmod -R 755 "${HADOOP_HOME}"
restorecon -Rv "${HADOOP_HOME}"

echo "[5/8] Installing Spark ${SPARK_VER}…"
if [[ ! -d "${SPARK_SRC}" ]]; then
  echo "Error: Spark directory ${SPARK_SRC} not found after acquisition."; exit 1
fi
if [[ ! -d "${SPARK_SRC}/bin" || ! -d "${SPARK_SRC}/conf" || ! -d "${SPARK_SRC}/jars" ]]; then
  echo "Error: ${SPARK_SRC} is not a valid Spark install (missing bin/, conf/, or jars/)."; exit 1
fi
echo " - Installing Spark into ${BASE}…"
rm -rf "${SPARK_HOME}" || true
cp -r "${SPARK_SRC}" "${SPARK_HOME}"
chown -R spark:spark "${SPARK_HOME}"
chmod -R 755 "${SPARK_HOME}"
chmod +x "${SPARK_HOME}/sbin/start-history-server.sh" "${SPARK_HOME}/sbin/stop-history-server.sh"
restorecon -Rv "${SPARK_HOME}"

echo "[6/8] Ensuring directories…"
install -d -m 0755 \
  "/opt/hadoop/logs" \
  "/opt/spark/logs" \
  "/opt/spark/logs/eventlog" \
  "/var/lib/hadoop-yarn/local" \
  "/var/lib/hadoop-yarn/containers" \
  "/var/log/hadoop-yarn" \
  "/var/log/hadoop-yarn/apps" \
  "/var/log/hadoop-yarn/nodemanager" \
  "/var/log/hadoop-yarn/resourcemanager" \
  "/var/log/hadoop-mapreduce/historyserver"

touch /var/log/hadoop-yarn/resourcemanager/yarn-rm.{out,err} \
      /var/log/hadoop-yarn/nodemanager/yarn-nm.{out,err} \
      /var/log/hadoop-yarn/apps/.keep \
      /var/log/hadoop-mapreduce/historyserver/mr-history.{out,err} \
      /opt/spark/logs/spark-history.{out,err}

# Ownership, perms, SELinux
chown -R spark:spark /opt/hadoop /opt/spark /var/lib/hadoop-yarn /var/log/hadoop-yarn /var/log/hadoop-mapreduce
chmod -R 755 /opt/hadoop /opt/spark /var/lib/hadoop-yarn /var/log/hadoop-yarn /var/log/hadoop-mapreduce
chmod 644 /var/log/hadoop-yarn/resourcemanager/* /var/log/hadoop-yarn/nodemanager/* /var/log/hadoop-mapreduce/historyserver/* /opt/spark/logs/*
restorecon -Rv /opt/hadoop /opt/spark /var/lib/hadoop-yarn /var/log/hadoop-yarn /var/log/hadoop-mapreduce

install -d -m 0755 /var/lib/hadoop-mapreduce/history/done
install -d -m 0755 /var/lib/hadoop-mapreduce/history/intermediate
chown -R spark:spark /var/lib/hadoop-mapreduce
chmod -R 755 /var/lib/hadoop-mapreduce
restorecon -Rv /var/lib/hadoop-mapreduce || true 

echo "[7/8] Installing configs…"
install -o root -g root -m 0644 "${SETUP}/profile/hadoop.sh" /etc/profile.d/hadoop.sh
install -o root -g root -m 0644 "${SETUP}/profile/spark.sh" /etc/profile.d/spark.sh

mkdir -p "${HADOOP_CONFIG_DEST}"
install -D -m 0644 "${SETUP}/conf/hadoop/common/core-site.xml" "${HADOOP_CONFIG_DEST}/core-site.xml"
install -D -m 0644 "${SETUP}/conf/hadoop/common/yarn-site.xml" "${HADOOP_CONFIG_DEST}/yarn-site.xml"
install -D -m 0644 "${SETUP}/conf/hadoop/common/mapred-site.xml" "${HADOOP_CONFIG_DEST}/mapred-site.xml"

install -d "${SPARK_CONFIG_DEST}"
if [[ "${ROLE}" == "master" ]]; then
  install -m 0644 "${SETUP}/conf/spark/master/spark-defaults.conf" "${SPARK_CONFIG_DEST}/spark-defaults.conf"
else
  install -m 0644 "${SETUP}/conf/spark/worker/spark-defaults.conf" "${SPARK_CONFIG_DEST}/spark-defaults.conf"
fi
chown -R spark:spark "${HADOOP_CONFIG_DEST}" "${SPARK_CONFIG_DEST}"
chmod -R 755 "${HADOOP_CONFIG_DEST}" "${SPARK_CONFIG_DEST}"

# spark-env.sh to integrate Hadoop classpath
cat <<EOF > "${SPARK_CONFIG_DEST}/spark-env.sh"
export HADOOP_HOME=${HADOOP_HOME}
export SPARK_DIST_CLASSPATH=\$(${HADOOP_HOME}/bin/hadoop classpath)
EOF
chown spark:spark "${SPARK_CONFIG_DEST}/spark-env.sh"
chmod 755 "${SPARK_CONFIG_DEST}/spark-env.sh"

echo "[8/8] Resolving & copying dependencies…"
export JAVA_HOME="${JAVA_HOME:-/usr/lib/jvm/java-11-openjdk}"
export PATH="$JAVA_HOME/bin:$PATH"
if ! "${SETUP}/deps/fetch.sh"; then
  echo "Error: Failed to resolve Maven dependencies with fetch.sh"
  exit 1
fi

mkdir -p "${SPARK_JAR_DEST}" "${HADOOP_JAR_DEST}"
# Remove only custom extension JARs we always replace
rm -f "${SPARK_JAR_DEST}"/{iceberg*,postgresql*,delta*,slf4j-reload4j*,reload4j*,slf4j-api*} || true
rm -f "${HADOOP_JAR_DEST}"/{slf4j-reload4j*,reload4j*,slf4j-api*} || true

# Copy from hadoop-deps to Hadoop dir (AWS + logging)
if ! cp -f "${JAR_SOURCE_DIR_HADOOP}"/{hadoop-aws-${HADOOP_VER}.jar,aws-java-sdk-bundle*,slf4j-reload4j*,reload4j*,slf4j-api-2.0.7.jar} "${HADOOP_JAR_DEST}/"; then
  echo "Error: Failed to copy Hadoop dependencies from ${JAR_SOURCE_DIR_HADOOP}"
  exit 1
fi

# Copy from spark-deps to Spark dir (custom + extensions)
if ! cp -f "${JAR_SOURCE_DIR_SPARK}"/{iceberg*,postgresql*,delta*,slf4j-reload4j*,reload4j*,slf4j-api-2.0.7.jar} "${SPARK_JAR_DEST}/"; then
  echo "Error: Failed to copy Spark dependencies from ${JAR_SOURCE_DIR_SPARK}"
  exit 1
fi

# Ensure Spark also ships the required AWS integration jars
if ! cp -f "${JAR_SOURCE_DIR_HADOOP}"/{hadoop-aws-${HADOOP_VER}.jar,aws-java-sdk-bundle*} "${SPARK_JAR_DEST}/"; then
  echo "Error: Failed to copy AWS dependencies into Spark jars directory"
  exit 1
fi
chown -R spark:spark "${SPARK_JAR_DEST}" "${HADOOP_JAR_DEST}"
chmod -R 644 "${SPARK_JAR_DEST}"/* "${HADOOP_JAR_DEST}"/*

echo "[systemd] Checking and installing services…"
check_stop_remove_service() {
  local service=$1
  if sudo systemctl is-active --quiet "$service"; then
    echo "Old $service is running. Stopping and removing…"
    sudo systemctl stop "$service" || true
    sudo systemctl disable "$service" || true
    rm -f "/etc/systemd/system/${service}.service" || true
    sudo systemctl daemon-reload
  fi
}

if [[ "${ROLE}" == "master" ]]; then
  check_stop_remove_service "hadoop-resourcemanager"
  check_stop_remove_service "hadoop-historyserver"
  check_stop_remove_service "spark-historyserver"
  cp -f "${SETUP}/systemd/hadoop-resourcemanager.service" "${SYSTEMD_DEST}/"
  cp -f "${SETUP}/systemd/hadoop-historyserver.service" "${SYSTEMD_DEST}/"
  cp -f "${SETUP}/systemd/spark-historyserver.service" "${SYSTEMD_DEST}/"
  sudo systemctl daemon-reload
  sudo systemctl enable --now hadoop-resourcemanager hadoop-historyserver spark-historyserver
else
  check_stop_remove_service "hadoop-nodemanager"
  cp -f "${SETUP}/systemd/hadoop-nodemanager.service" "${SYSTEMD_DEST}/"
  sudo systemctl daemon-reload
  sudo systemctl enable --now hadoop-nodemanager
fi

echo "[DONE] Role=${ROLE} Spark=${SPARK_VER} Hadoop=${HADOOP_VER}"
echo "Daemon logs are in journald (journalctl -u <service> -f)"
