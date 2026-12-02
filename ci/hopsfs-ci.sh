#!/bin/bash
# hopsfs-ci.sh
#
# Brings up a throwaway HopsFS on a Docker host for the hopsfs-go-client and
# hopsfs-go-mount CI: RonDB from rondb-docker, the HopsFS schema, and this
# checkout's standalone (one NameNode, one DataNode, the go-client test data).
# Runs a test command next to it, then tears everything down. The RonDB and
# schema steps follow hops-enterprise's test.jenkinsfile, which runs them on
# the same Jenkins agent.
#
#   up         clean, rondb, build, schema and start
#   clean      removes whatever an earlier run with the same suffix left
#              behind, without saving logs
#   rondb      starts RonDB on its own compose network
#   build      builds the standalone in a Maven container
#   schema     creates the database with the DAL impl's schema scripts
#   start      starts the standalone and waits until it reports running
#   test [--fuse] <image> <command>
#              runs <command> with sh in <image>, in a copy of the current
#              directory, inside the standalone's network namespace: the
#              NameNode is at 127.0.0.1:8020. --fuse adds /dev/fuse and
#              CAP_SYS_ADMIN for the mount tests.
#   down       saves the logs, then removes every container, network and file
#              of this suffix
#
# Needs on the host: Docker with compose, git, python3, a mysql client, SSH
# access to the private hops-metadata-dal-impl-ndb-enterprise repo (an agent
# or a key), and a Maven settings file with the HopsEE server for Nexus.
#
# Environment overrides:
#   HOPSFS_CI_SUFFIX            names of everything a run creates   (default: ci_<user>)
#   HOPSFS_CI_MYSQL_PORT        host port of mysqld                  (default: 19306)
#   HOPSFS_CI_WORK              clones, config, RonDB data           (default: $TMPDIR/hopsfs-ci-<suffix>)
#   HOPSFS_CI_LOGS              where down saves the logs            (default: ./ci-logs)
#   HOPSFS_CI_M2                Maven repository kept across runs    (default: ~/.cache/hopsfs-ci/m2-<suffix>)
#   HOPSFS_CI_MAVEN_SETTINGS    Maven settings with HopsEE           (default: ~/.m2/settings.xml)
#   HOPSFS_CI_SCHEMA_REF        DAL impl branch for the schema       (default: master)
#   HOPSFS_CI_RONDB_DOCKER_REF  rondb-docker commit or branch        (default: cb0171c, main on 2026-12-02)

set -euo pipefail

SCRIPT_DIR=$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )
STANDALONE_DIR=$( cd "$SCRIPT_DIR/.." && pwd )
JAR="$STANDALONE_DIR/target/hopsfs-standalone-1.0-SNAPSHOT.jar"

SUFFIX="${HOPSFS_CI_SUFFIX:-ci_$(id -un | tr -cd 'a-z0-9')}"
MYSQL_PORT="${HOPSFS_CI_MYSQL_PORT:-19306}"
WORK="${HOPSFS_CI_WORK:-${TMPDIR:-/tmp}/hopsfs-ci-$SUFFIX}"
LOGS="${HOPSFS_CI_LOGS:-$PWD/ci-logs}"
M2="${HOPSFS_CI_M2:-$HOME/.cache/hopsfs-ci/m2-$SUFFIX}"
MAVEN_SETTINGS="${HOPSFS_CI_MAVEN_SETTINGS:-$HOME/.m2/settings.xml}"
SCHEMA_REF="${HOPSFS_CI_SCHEMA_REF:-master}"
# Pinned, so a change in rondb-docker reaches this CI only through a commit
# here.
RONDB_DOCKER_REF="${HOPSFS_CI_RONDB_DOCKER_REF:-cb0171c6d1a2353032d3e714c85636ac9bfc3a88}"

DATABASE=hops
NN_PORT=8020
HOPSFS_CONTAINER="hopsfs_$SUFFIX"
TEST_CONTAINER="test_$SUFFIX"
CONF_DIR="$WORK/conf"
CLIENT_CONF_DIR="$WORK/client-conf"
CREDENTIALS="$WORK/mysql-credentials"

# Mirrors scripts/run: JDK 17 closes packages Hadoop reflects into; without
# these MiniDFSCluster fails at startup.
JPMS_OPENS=(
  -XX:+IgnoreUnrecognizedVMOptions
  --add-opens=java.base/java.io=ALL-UNNAMED
  --add-opens=java.base/java.lang=ALL-UNNAMED
  --add-opens=java.base/java.lang.reflect=ALL-UNNAMED
  --add-opens=java.base/java.math=ALL-UNNAMED
  --add-opens=java.base/java.net=ALL-UNNAMED
  --add-opens=java.base/java.text=ALL-UNNAMED
  --add-opens=java.base/java.util=ALL-UNNAMED
  --add-opens=java.base/java.util.concurrent=ALL-UNNAMED
  --add-opens=java.base/java.util.zip=ALL-UNNAMED
  --add-opens=java.base/sun.security.util=ALL-UNNAMED
  --add-opens=java.base/sun.security.x509=ALL-UNNAMED
)

usage() {
  sed -n '2,/^$/s/^# \{0,1\}//p' "$0" >&2
  exit 2
}

die() {
  echo "$0: $*" >&2
  exit 1
}

pom_property() {
  python3 - "$STANDALONE_DIR/pom.xml" "$1" <<'PY'
import sys
import xml.etree.ElementTree as ET
ns = {"m": "http://maven.apache.org/POM/4.0.0"}
value = ET.parse(sys.argv[1]).getroot().findtext(f"m:properties/m:{sys.argv[2]}", namespaces=ns)
if not value:
    sys.exit(f"no {sys.argv[2]} in {sys.argv[1]}")
print(value)
PY
}

# The standalone unpacks libndbclient for this version, and the DAL impl's
# clusterj-rondb must match it, so the RonDB server runs the same one.
rondb_version() {
  pom_property rondb.version
}

suffix_containers() {
  docker ps -a --format '{{.Names}}' | grep "_${SUFFIX}\$" || true
}

rondb_network() {
  local network
  network="$(docker network ls --format '{{.Name}}' | grep "_${SUFFIX}_default\$" || true)"
  [ -n "$network" ] || die "no RonDB network for suffix $SUFFIX; run '$0 rondb' first"
  echo "$network"
}

load_credentials() {
  [ -f "$CREDENTIALS" ] || die "$CREDENTIALS missing; run '$0 rondb' first"
  # shellcheck source=/dev/null
  . "$CREDENTIALS"
}

sql() {
  mysql --host=127.0.0.1 --port="$MYSQL_PORT" --protocol=TCP --connect-timeout=5 \
    -u"$MYSQL_USER" -e "$1"
}

cmd_rondb() {
  local version password
  version="$(rondb_version)"
  mkdir -p "$WORK"
  rm -rf "$WORK/rondb-docker"
  # init and fetch rather than clone: clone takes branches only, not commits.
  git init --quiet "$WORK/rondb-docker"
  git -C "$WORK/rondb-docker" fetch --quiet --depth 1 \
    https://github.com/logicalclocks/rondb-docker "$RONDB_DOCKER_REF"
  git -C "$WORK/rondb-docker" checkout --quiet FETCH_HEAD

  # mysqld is published on every interface of the host, so each run gets its
  # own password instead of one written in this public script.
  password="$(python3 -c 'import secrets; print(secrets.token_hex(12))')"
  (umask 077 && printf 'MYSQL_USER=hopsci\nMYSQL_PASSWORD=%s\n' "$password" > "$CREDENTIALS")
  # build_run_docker.sh copies every file in this directory into the mysqld
  # init scripts.
  cat >> "$WORK/rondb-docker/resources/sql_init_scripts/user.sql" <<EOF
CREATE USER 'hopsci'@'%' IDENTIFIED BY '$password';
GRANT ALL PRIVILEGES ON *.* TO 'hopsci'@'%';
EOF

  echo "Starting RonDB $version, suffix $SUFFIX, mysqld on host port $MYSQL_PORT"
  (cd "$WORK/rondb-docker" && EXPOSE_MYSQLD_PORTS_STARTING_AT="$MYSQL_PORT" ./build_run_docker.sh \
    --rondb-version "$version" --size small --volumes-in-local-dir \
    --num-mgm-nodes 1 --node-groups 1 --replication-factor 1 --num-mysql-nodes 1 \
    --num-rest-api-nodes 0 --num-benchmarking-nodes 0 --suffix "$SUFFIX" -d)
}

cmd_build() {
  [ -f "$MAVEN_SETTINGS" ] || die "no Maven settings at $MAVEN_SETTINGS (needs the HopsEE server)"
  mkdir -p "$M2"
  echo "Building hopsfs-standalone in $STANDALONE_DIR"
  # As the calling user, so target/ and the Maven repository stay its own.
  # The timeouts let a repository in the HopsFS poms that never answers
  # (repository.jboss.org) fail over in seconds, not Maven's 30 minutes.
  docker run --rm --user "$(id -u):$(id -g)" \
    -e MAVEN_CONFIG=/var/maven/.m2 \
    -v "$M2:/var/maven/.m2" \
    -v "$MAVEN_SETTINGS:/hopsfs-ci/settings.xml:ro" \
    -v "$STANDALONE_DIR:/src" -w /src \
    maven:3.9-eclipse-temurin-17 \
    mvn -B -Duser.home=/var/maven -s /hopsfs-ci/settings.xml \
      -Daether.connector.connectTimeout=5000 -Daether.connector.requestTimeout=15000 \
      clean package -DskipTests

  # The HopsFS version is a snapshot that every Jenkins deploy replaces, so
  # record which one this build got.
  local metadata
  metadata="$M2/repository/io/hops/hadoop-hdfs/$(pom_property hadoop.version)/maven-metadata-HopsEE.xml"
  if [ -f "$metadata" ]; then
    echo "HopsFS snapshot: $(sed -n 's:.*<value>\(.*\)</value>.*:\1:p' "$metadata" | head -1)"
  fi
}

# The update chain creates hdfs_cloud_buckets without an engine, so mysqld
# makes it InnoDB, which ClusterJ cannot see.
create_database() {
  sql "DROP DATABASE IF EXISTS \`$DATABASE\`" &&
    sql "CREATE DATABASE \`$DATABASE\`" &&
    (cd "$WORK/dal-impl/schema" &&
      ./create-tables.sh 127.0.0.1 "$MYSQL_PORT" "$MYSQL_USER" "$MYSQL_PASSWORD" "$DATABASE") &&
    sql "ALTER TABLE \`$DATABASE\`.hdfs_cloud_buckets ENGINE = ndbcluster"
}

cmd_schema() {
  local waited=0
  load_credentials
  command -v mysql >/dev/null || die "no mysql client on PATH"
  rm -rf "$WORK/dal-impl"
  git clone --quiet --depth 1 --branch "$SCHEMA_REF" \
    git@github.com:logicalclocks/hops-metadata-dal-impl-ndb-enterprise.git "$WORK/dal-impl"
  export MYSQL_PWD="$MYSQL_PASSWORD"
  echo "Creating database $DATABASE from the schema of hops-metadata-dal-impl-ndb-enterprise $SCHEMA_REF"
  # build_run_docker.sh returns before mysqld accepts connections, and table
  # creation fails until the data node has started, so the whole step is
  # retried for up to five minutes, as test.jenkinsfile does.
  until create_database; do
    [ "$waited" -lt 300 ] || die "could not create $DATABASE within 300s"
    echo "RonDB not ready, retrying in 10s"
    sleep 10
    waited=$((waited + 10))
  done
  echo "Created $DATABASE with $(sql "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema='$DATABASE'" | tail -1) tables"
}

write_ndb_config() {
  cat <<EOF
com.mysql.clusterj.connectstring=mgmd_1_$SUFFIX
com.mysql.clusterj.database=$DATABASE
com.mysql.clusterj.connection.pool.size=1
com.mysql.clusterj.max.transactions=1024
io.hops.metadata.ndb.mysqlserver.data_source_class_name=com.mysql.cj.jdbc.MysqlDataSource
io.hops.metadata.ndb.mysqlserver.useSSL=false
io.hops.metadata.ndb.mysqlserver.host=mysqld_1_$SUFFIX
io.hops.metadata.ndb.mysqlserver.port=3306
io.hops.metadata.ndb.mysqlserver.username=$MYSQL_USER
io.hops.metadata.ndb.mysqlserver.password=$MYSQL_PASSWORD
io.hops.metadata.ndb.mysqlserver.connection_pool_size=1
io.hops.enable.clusterj.dto.cache=false
io.hops.enable.clusterj.session.cache=false
com.mysql.clusterj.max.cached.instances=0
com.mysql.clusterj.max.cached.sessions=0
com.mysql.clusterj.warmup.cached.sessions=0
io.hops.session.pool.size=1000
io.hops.session.reuse.count=2147483647
EOF
}

cmd_start() {
  local network logs waited=0
  load_credentials
  [ -f "$JAR" ] || die "$JAR missing; run '$0 build' first"
  network="$(rondb_network)"
  mkdir -p "$CONF_DIR" "$CLIENT_CONF_DIR"
  cp "$SCRIPT_DIR/conf/hopsfs-site.xml" "$SCRIPT_DIR/conf/log4j2.properties" "$CONF_DIR/"
  (umask 077 && write_ndb_config > "$CONF_DIR/ndb-config.properties")

  echo "Starting the standalone on network $network"
  # The conf dir comes first on the classpath: the jar bundles an
  # ndb-config.properties of its own. Data stays inside the container, so
  # nothing root-owned lands on the host.
  docker run -d --name "$HOPSFS_CONTAINER" --network "$network" \
    -e AWS_JAVA_V1_DISABLE_DEPRECATION_ANNOUNCEMENT=true \
    -v "$JAR:/hopsfs-ci/hopsfs-standalone.jar:ro" \
    -v "$STANDALONE_DIR/target/lib:/hopsfs-ci/lib:ro" \
    -v "$CONF_DIR:/hopsfs-ci/conf:ro" \
    eclipse-temurin:17-jre \
    java "${JPMS_OPENS[@]}" -Djava.library.path=/hopsfs-ci/lib \
      -cp /hopsfs-ci/conf:/hopsfs-ci/hopsfs-standalone.jar org.hops.Main \
      --conf-dir=/tmp/hopsfs/conf --dfs-base-dir=/tmp/hopsfs/dfs \
      --namenode-port="$NN_PORT" --ctl-port=0 --num-namenodes=1 --num-datanodes=1 >/dev/null

  while :; do
    logs="$(docker logs "$HOPSFS_CONTAINER" 2>&1)"
    [[ "$logs" == *"HopsFS cluster is running!"* ]] && break
    if [ "$(docker inspect -f '{{.State.Running}}' "$HOPSFS_CONTAINER")" != "true" ]; then
      echo "$0: the standalone exited; last lines of its log:" >&2
      tail -30 <<< "$logs" >&2
      exit 1
    fi
    [ "$waited" -lt 240 ] || die "the standalone is not up after ${waited}s; see 'docker logs $HOPSFS_CONTAINER'"
    sleep 2
    waited=$((waited + 2))
  done

  cat > "$CLIENT_CONF_DIR/core-site.xml" <<EOF
<?xml version="1.0"?>
<configuration>
  <property>
    <name>fs.defaultFS</name>
    <value>hdfs://127.0.0.1:$NN_PORT</value>
  </property>
</configuration>
EOF
  echo "HopsFS standalone running in $HOPSFS_CONTAINER after ${waited}s"
}

cmd_test() {
  local docker_args=()
  if [ "${1:-}" = "--fuse" ]; then
    docker_args+=(--device /dev/fuse --cap-add SYS_ADMIN)
    shift
  fi
  [ "$#" -eq 2 ] || usage
  [ -f "$CLIENT_CONF_DIR/core-site.xml" ] || die "no running standalone for suffix $SUFFIX; run '$0 up' first"
  # The sources are copied inside, so the tests, running as root, write
  # nothing into the caller's checkout. The Go caches outlive the container.
  docker run --rm --name "$TEST_CONTAINER" --network "container:$HOPSFS_CONTAINER" \
    ${docker_args[@]+"${docker_args[@]}"} \
    -v "$PWD:/src:ro" \
    -v "$CLIENT_CONF_DIR:/hopsfs-ci/client-conf:ro" \
    -v "$JAR:/hopsfs-ci/hopsfs-standalone.jar:ro" \
    -v hopsfs-ci-gocache:/root/.cache/go-build \
    -v hopsfs-ci-gomodcache:/go/pkg/mod \
    -e HADOOP_CONF_DIR=/hopsfs-ci/client-conf \
    -e HADOOP_NAMENODE="127.0.0.1:$NN_PORT" \
    -e NAMENODE_ADDRESS="127.0.0.1:$NN_PORT" \
    -e HOPSFS_STANDALONE_JAR=/hopsfs-ci/hopsfs-standalone.jar \
    "$1" sh -c 'mkdir -p /work && cp -a /src/. /work && cd /work && exec sh -c "$1"' sh "$2"
}

# A FUSE request that the test process itself must answer can hang it in the
# kernel, where neither SIGKILL nor docker rm frees it; aborting the mount's
# fusectl connection does. Only the test container's own mounts are touched:
# the other connections belong to other containers on this host.
abort_fuse_connections() {
  local pid
  pid="$(docker inspect -f '{{.State.Pid}}' "$TEST_CONTAINER" 2>/dev/null)" || return 0
  [ "$pid" -gt 0 ] || return 0
  docker run -i --rm --privileged --pid=host alpine:3 sh -s "$pid" <<'EOF' || true
mountpoint -q /sys/fs/fuse/connections || mount -t fusectl fusectl /sys/fs/fuse/connections
awk '{ for (i = 1; i <= NF; i++) if ($i == "-") { if ($(i + 1) ~ /^fuse/ && $(i + 1) != "fusectl") { split($3, dev, ":"); print dev[2] } break } }' "/proc/$1/mountinfo" |
  while read -r minor; do echo "aborting FUSE connection $minor"; echo 1 > "/sys/fs/fuse/connections/$minor/abort"; done
EOF
}

save_logs() {
  local name dir
  # A Jenkins workspace outlives its builds; start empty so the archived logs
  # are this run's only.
  rm -rf "$LOGS"
  mkdir -p "$LOGS"
  for name in $(suffix_containers); do
    docker logs "$name" > "$LOGS/$name.log" 2>&1 || true
  done
  # cluster.log and the data node's error and trace logs live in the RonDB
  # volumes, which the removal below deletes.
  for dir in "$WORK"/rondb-docker/autogenerated_files/*/volumes/logDir_*; do
    if [ -d "$dir" ]; then
      cp -r "$dir" "$LOGS/"
    fi
  done
  echo "Logs saved in $LOGS"
}

remove_all() {
  local name
  abort_fuse_connections
  for name in $(suffix_containers); do
    docker rm -f "$name" >/dev/null
  done
  for name in $(docker network ls --format '{{.Name}}' | grep "_${SUFFIX}_default\$" || true); do
    docker network rm "$name" >/dev/null
  done
  rm -rf "$WORK"
}

case "${1:-}" in
  up)
    remove_all
    cmd_rondb
    cmd_build
    cmd_schema
    cmd_start
    ;;
  clean) remove_all ;;
  rondb) cmd_rondb ;;
  build) cmd_build ;;
  schema) cmd_schema ;;
  start) cmd_start ;;
  test) shift; cmd_test "$@" ;;
  down)
    save_logs
    remove_all
    ;;
  *) usage ;;
esac
