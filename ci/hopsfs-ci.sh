#!/bin/bash
# hopsfs-ci.sh
#
# Brings up a throwaway HopsFS on a Docker host for the hopsfs-go-client and
# hopsfs-go-mount CI: RonDB from rondb-docker, the HopsFS schema, and this
# checkout's standalone (one NameNode, one DataNode, the go-client test data),
# its blocks on the DataNode's disk or in a MinIO S3 store. Runs a test
# command next to it, then tears everything down. The RonDB and schema steps
# follow hops-enterprise's test.jenkinsfile, which runs them on the same
# Jenkins agent.
#
#   up         clean, rondb, build, schema and start
#   clean      removes whatever an earlier run with the same suffix left
#              behind, without saving logs
#   rondb      starts RonDB on its own compose network
#   build      builds the standalone in a Maven container
#   schema     creates the database with the DAL impl's schema scripts
#   start [--s3]
#              starts the standalone and waits until it reports running.
#              --s3 starts MinIO first and uses the S3 profile,
#              conf/hopsfs-site-s3.xml: the DataNode's blocks go to MinIO,
#              uploaded asynchronously. One standalone runs at a time; each
#              start formats the database.
#   stop       stops the running standalone, if one runs; down still saves
#              its log
#   test [--fuse] <image> <command>
#              runs <command> with sh in <image>, in a copy of the current
#              directory, inside the running standalone's network namespace:
#              the NameNode is at 127.0.0.1:8020. --fuse adds /dev/fuse and
#              CAP_SYS_ADMIN for the mount tests.
#   check-s3   after a test against start --s3, fails unless blocks were
#              uploaded asynchronously, none was uploaded synchronously
#              instead, and none still waits for its upload after 300s
#   down       saves the logs, then removes every container, network and file
#              of this suffix. That teardown runs in a session of its own and
#              down waits for it: when Jenkins kills down, as it does to the
#              steps of an aborted build, the teardown still completes.
#
# Commands of one suffix run one at a time, each waiting up to 600s for the
# one before, a teardown included.
#
# Needs on the host: Docker with compose, git, python3, a mysql client, flock
# and setsid (util-linux), SSH access to the private
# hops-metadata-dal-impl-ndb-enterprise repo (an agent or a key), and a Maven
# settings file with the HopsEE server for Nexus.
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
LOCK="$HOME/.cache/hopsfs-ci/$SUFFIX.lock"
MAVEN_SETTINGS="${HOPSFS_CI_MAVEN_SETTINGS:-$HOME/.m2/settings.xml}"
SCHEMA_REF="${HOPSFS_CI_SCHEMA_REF:-master}"
# Pinned, so a change in rondb-docker reaches this CI only through a commit
# here.
RONDB_DOCKER_REF="${HOPSFS_CI_RONDB_DOCKER_REF:-cb0171c6d1a2353032d3e714c85636ac9bfc3a88}"

DATABASE=hops
NN_PORT=8020
HOPSFS_CONTAINER="hopsfs_$SUFFIX"
HOPSFS_S3_CONTAINER="hopsfs_s3_$SUFFIX"
TEST_CONTAINER="test_$SUFFIX"
MINIO_CONTAINER="minio_$SUFFIX"
# The MinIO that hopsworks-helm's minio chart runs.
MINIO_IMAGE=docker.hops.works/hopsworks/minio:RELEASE.2024-03-26T22-10-45Z-cpuv1
# MinIO is reachable only from this run's network, never published on the
# host, so its credentials need not be secret.
MINIO_USER=minioadmin
MINIO_PASSWORD=minioadmin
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

# Held on descriptor 9 until the command exits; a child that inherits the
# descriptor holds it until the child exits.
take_lock() {
  mkdir -p "$(dirname "$LOCK")"
  exec 9>"$LOCK"
  flock -w 600 9 || die "another run of suffix $SUFFIX still holds $LOCK after 600s"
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

# Empty when none runs.
running_standalone() {
  docker ps --filter status=running --format '{{.Names}}' |
    grep -Fx -e "$HOPSFS_CONTAINER" -e "$HOPSFS_S3_CONTAINER" || true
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

start_minio() {
  local network=$1 waited=0
  echo "Starting MinIO on network $network"
  # The alias is the host name in the S3 profile's endpoint. Aliases are per
  # network, and each suffix has a network of its own.
  docker run -d --name "$MINIO_CONTAINER" --network "$network" --network-alias minio \
    -e MINIO_ROOT_USER="$MINIO_USER" -e MINIO_ROOT_PASSWORD="$MINIO_PASSWORD" \
    "$MINIO_IMAGE" server /data >/dev/null
  until [[ "$(docker logs "$MINIO_CONTAINER" 2>&1)" == *"API: http"* ]]; do
    [ "$waited" -lt 60 ] || die "MinIO is not up after ${waited}s; see 'docker logs $MINIO_CONTAINER'"
    sleep 1
    waited=$((waited + 1))
  done
}

cmd_start() {
  local network logs container running waited=0
  local env_args=()
  load_credentials
  [ -f "$JAR" ] || die "$JAR missing; run '$0 build' first"
  network="$(rondb_network)"
  # A second standalone would format the database under the running one.
  running="$(running_standalone)"
  [ -z "$running" ] || die "$running is running; run '$0 stop' first"
  mkdir -p "$CONF_DIR" "$CLIENT_CONF_DIR"
  cp "$SCRIPT_DIR/conf/log4j2.properties" "$CONF_DIR/"
  (umask 077 && write_ndb_config > "$CONF_DIR/ndb-config.properties")
  if [ "${1:-}" = "--s3" ]; then
    start_minio "$network"
    container="$HOPSFS_S3_CONTAINER"
    cp "$SCRIPT_DIR/conf/hopsfs-site.xml" "$CONF_DIR/hopsfs-site-default.xml"
    cp "$SCRIPT_DIR/conf/hopsfs-site-s3.xml" "$CONF_DIR/hopsfs-site.xml"
    # HopsFS takes S3 credentials only from the AWS SDK's default chain.
    env_args+=(-e AWS_ACCESS_KEY_ID="$MINIO_USER" -e AWS_SECRET_ACCESS_KEY="$MINIO_PASSWORD")
  else
    container="$HOPSFS_CONTAINER"
    cp "$SCRIPT_DIR/conf/hopsfs-site.xml" "$CONF_DIR/"
  fi

  echo "Starting the standalone on network $network"
  # The conf dir comes first on the classpath: the jar bundles an
  # ndb-config.properties of its own. Data stays inside the container, so
  # nothing root-owned lands on the host.
  docker run -d --name "$container" --network "$network" \
    -e AWS_JAVA_V1_DISABLE_DEPRECATION_ANNOUNCEMENT=true \
    ${env_args[@]+"${env_args[@]}"} \
    -v "$JAR:/hopsfs-ci/hopsfs-standalone.jar:ro" \
    -v "$STANDALONE_DIR/target/lib:/hopsfs-ci/lib:ro" \
    -v "$CONF_DIR:/hopsfs-ci/conf:ro" \
    eclipse-temurin:17-jre \
    java "${JPMS_OPENS[@]}" -Djava.library.path=/hopsfs-ci/lib \
      -cp /hopsfs-ci/conf:/hopsfs-ci/hopsfs-standalone.jar org.hops.Main \
      --conf-dir=/tmp/hopsfs/conf --dfs-base-dir=/tmp/hopsfs/dfs \
      --namenode-port="$NN_PORT" --ctl-port=0 --num-namenodes=1 --num-datanodes=1 >/dev/null

  while :; do
    logs="$(docker logs "$container" 2>&1)"
    [[ "$logs" == *"HopsFS cluster is running!"* ]] && break
    if [ "$(docker inspect -f '{{.State.Running}}' "$container")" != "true" ]; then
      echo "$0: the standalone exited; last lines of its log:" >&2
      tail -30 <<< "$logs" >&2
      exit 1
    fi
    [ "$waited" -lt 240 ] || die "the standalone is not up after ${waited}s; see 'docker logs $container'"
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
  echo "HopsFS standalone running in $container after ${waited}s"
}

# The container stays, stopped, so down still saves its log. A standalone that
# already exited, during a test whose failure the caller records, leaves
# nothing to stop, and what follows the stop must still run.
cmd_stop() {
  local container
  container="$(running_standalone)"
  if [ -z "$container" ]; then
    echo "No running standalone for suffix $SUFFIX"
    return
  fi
  docker stop "$container" >/dev/null
  echo "Stopped $container"
}

cmd_test() {
  local container
  local docker_args=()
  if [ "${1:-}" = "--fuse" ]; then
    docker_args+=(--device /dev/fuse --cap-add SYS_ADMIN)
    shift
  fi
  [ "$#" -eq 2 ] || usage
  container="$(running_standalone)"
  [ -n "$container" ] || die "no running standalone for suffix $SUFFIX; run '$0 up' first"
  # The sources are copied inside, so the tests, running as root, write
  # nothing into the caller's checkout. The Go caches outlive the container.
  docker run --rm --name "$TEST_CONTAINER" --network "container:$container" \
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

# A test against S3 passes whatever path the blocks took: the client never
# sees a block uploaded synchronously instead, and an upload that keeps
# failing is retried forever while reads come from the DataNode's local copy.
cmd_check_s3() {
  local pending logs uploaded fell_back waited=0
  [ "$(running_standalone)" = "$HOPSFS_S3_CONTAINER" ] ||
    die "$HOPSFS_S3_CONTAINER is not running; run '$0 start --s3' first"
  load_credentials
  export MYSQL_PWD="$MYSQL_PASSWORD"
  # Set when a block completes, cleared when the DataNode reports its upload.
  while :; do
    pending="$(sql "SELECT COUNT(*) FROM \`$DATABASE\`.hdfs_block_infos WHERE cloud_upload_pending = 1" | tail -1)"
    [ "$pending" -eq 0 ] && break
    [ "$waited" -lt 300 ] || die "$pending blocks still wait for their upload to S3 after ${waited}s"
    sleep 5
    waited=$((waited + 5))
  done
  logs="$(docker logs "$HOPSFS_S3_CONTAINER" 2>&1)"
  uploaded="$(grep -c 'Async upload complete for block' <<< "$logs" || true)"
  fell_back="$(grep -c 'Falling back to synchronous upload for block' <<< "$logs" || true)"
  echo "S3 uploads: $uploaded done, $fell_back synchronous instead of async, none pending after ${waited}s"
  if [ "$fell_back" -gt 0 ]; then
    grep -m 5 'Falling back to synchronous upload for block' <<< "$logs" >&2
    die "$fell_back blocks were uploaded synchronously instead of asynchronously"
  fi
  [ "$uploaded" -gt 0 ] || die "no block was uploaded to S3"
}

# A FUSE request that the test process itself must answer can hang it in the
# kernel, where neither SIGKILL nor docker rm frees it; aborting the mount's
# fusectl connection does. Only the test container's own mounts are touched:
# the other connections belong to other containers on this host. The mounts
# are read through every thread of every process of the container: after
# hopsfs-go-mount build 20 was cancelled, docker top listed only the test
# process, a zombie whose own mountinfo cannot be read, while one of its
# threads, stuck in close() waiting for a FUSE flush, kept the mount alive.
abort_fuse_connections() {
  local pid
  local pids=()
  while read -r pid; do
    pids+=("$pid")
  done < <(docker top "$TEST_CONTAINER" -eo pid 2>/dev/null | awk 'NR > 1 { print $1 }')
  [ "${#pids[@]}" -gt 0 ] || return 0
  # Each thread's state and the kernel function it is in tell a FUSE wait,
  # which the abort frees, from one only a restart of Docker frees.
  docker run -i --rm --privileged --pid=host alpine:3 sh -s "${pids[@]}" <<'EOF' || true
mountpoint -q /sys/fs/fuse/connections || mount -t fusectl fusectl /sys/fs/fuse/connections
for pid in "$@"; do
  for task in "/proc/$pid/task/"*; do
    echo "test container process $pid thread ${task##*/}: state $(cut -d' ' -f3 "$task/stat" 2>/dev/null), in $(head -1 "$task/stack" 2>/dev/null)"
  done
done
minors=$(for pid in "$@"; do
  cat "/proc/$pid/task/"*/mountinfo 2>/dev/null
done | awk '{ for (i = 1; i <= NF; i++) if ($i == "-") { if ($(i + 1) ~ /^fuse/ && $(i + 1) != "fusectl") { split($3, dev, ":"); print dev[2] } break } }' | sort -u)
[ -n "$minors" ] || echo "test container: no FUSE mount to abort"
for minor in $minors; do
  echo "aborting FUSE connection $minor"
  echo 1 > "/sys/fs/fuse/connections/$minor/abort" || echo "could not abort FUSE connection $minor"
done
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

# A container that cannot be removed, its process stuck in the kernel, must not
# keep the others, RonDB's memory among them, running: everything else goes
# first, and the failure comes at the end.
remove_all() {
  local name
  local failed=""
  abort_fuse_connections
  for name in $(suffix_containers); do
    if docker rm -f "$name" >/dev/null; then
      echo "Removed $name"
    else
      failed="$failed $name"
    fi
  done
  for name in $(docker network ls --format '{{.Name}}' | grep "_${SUFFIX}_default\$" || true); do
    docker network rm "$name" >/dev/null || failed="$failed $name"
  done
  rm -rf "$WORK"
  [ -z "$failed" ] || die "could not remove:$failed"
}

# Jenkins forcibly terminated an aborted build's down partway, 15s after the
# abort, and left every container of the run up. The teardown therefore runs
# in a session of its own, out of reach of signals to down's process group,
# and with a process cookie other than the build's, which Jenkins kills the
# build's processes by. It inherits down's lock and holds it until it is done.
cmd_down() {
  JENKINS_NODE_COOKIE=dontKillMe BUILD_ID=dontKillMe setsid -w "$0" teardown &
  wait $!
}

# teardown, down's detached part, runs under the lock down holds.
[ "${1:-}" = teardown ] || take_lock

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
  start)
    [ "$#" -eq 1 ] || { [ "$#" -eq 2 ] && [ "$2" = "--s3" ]; } || usage
    cmd_start "${2:-}"
    ;;
  stop) cmd_stop ;;
  test) shift; cmd_test "$@" ;;
  check-s3) cmd_check_s3 ;;
  down) cmd_down ;;
  teardown)
    save_logs
    remove_all
    ;;
  *) usage ;;
esac
