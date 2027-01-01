#!/usr/bin/env bash
set -uo pipefail
# Ensure JAVA_HOME for Maven
export JAVA_HOME="${JAVA_HOME:-/usr/lib/jvm/java-11-openjdk}"
export PATH="$JAVA_HOME/bin:$PATH"
cd "$(dirname "$0")"
if ! mvn -q -DskipTests package -pl hadoop-deps,spark-deps; then
  echo "Error: Maven package failed"
  exit 1
fi
if ! mvn -q -DskipTests dependency:copy-dependencies -pl hadoop-deps,spark-deps; then
  echo "Error: Maven dependency copy failed"
  exit 1
fi
echo "Resolved jars updated in target directories for hadoop-deps and spark-deps"
# Print a short slice of the trees for quick sanity checks (version-agnostic)
mvn -q -DskipTests dependency:tree -pl hadoop-deps | sed -n '/org.apache.hadoop:hadoop-aws/,$p' | head -n 200
mvn -q -DskipTests dependency:tree -pl spark-deps | sed -n '/org.apache.iceberg:iceberg-spark-runtime-3.5_2.12/,$p' | head -n 200
