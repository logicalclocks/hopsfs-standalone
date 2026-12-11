#!/bin/bash
# runner-preflight.sh
#
# Checks a Linux host before it becomes a GitHub Actions self-hosted runner
# for the HopsFS CI: Docker with compose, /dev/fuse in a privileged
# container, free mysqld ports, memory and disk, and outbound access to
# GitHub, Nexus, Docker Hub, docker.hops.works and the Go and Maven
# repositories. Changes nothing on the host apart from pulling the RonDB and
# MinIO images the CI needs anyway. Run it as a user that can reach the
# Docker daemon; it needs no sudo.
#
# Prints one line per check and exits 1 when any check fails.
#
# Environment overrides:
#   HOPSFS_CI_PORTS   mysqld host ports, one per runner   (default: "19306 19406")
#   RONDB_VERSION     hopsworks/rondb tag to pull          (default: 26.02.16)
#   MINIO_IMAGE       MinIO image ci/hopsfs-ci.sh start --s3 runs
#                     (default: its MINIO_IMAGE)

# No -e: every check runs and reports, failures included.
set -uo pipefail

HOPSFS_CI_PORTS="${HOPSFS_CI_PORTS:-19306 19406}"
RONDB_VERSION="${RONDB_VERSION:-26.02.16}"
MINIO_IMAGE="${MINIO_IMAGE:-$(sed -n 's/^MINIO_IMAGE=//p' "$(dirname "$0")/hopsfs-ci.sh")}"

PASSED=0
WARNED=0
FAILED=0
pass() { PASSED=$((PASSED + 1)); printf '[PASS] %s\n' "$*"; }
warn() { WARNED=$((WARNED + 1)); printf '[WARN] %s\n' "$*"; }
fail() { FAILED=$((FAILED + 1)); printf '[FAIL] %s\n' "$*"; }
info() { printf '[INFO] %s\n' "$*"; }

# Any HTTP status proves DNS, routing and TLS work; curl prints 000 when the
# request never got an answer.
check_url() {
    local name=$1 url=$2 code
    code=$(curl -sS -o /dev/null --max-time 15 -w '%{http_code}' "$url" 2>/dev/null)
    if [ -n "$code" ] && [ "$code" != "000" ]; then
        pass "$name: $url answers HTTP $code"
    else
        fail "$name: $url unreachable"
    fi
}

check_free_gb() {
    local dir=$1 need_gb=$2 why=$3 avail_gb
    avail_gb=$(df -BG --output=avail "$dir" | tail -1 | tr -dc '0-9')
    if [ "$avail_gb" -ge "$need_gb" ]; then
        pass "disk: ${avail_gb}G free on $dir"
    else
        warn "disk: ${avail_gb}G free on $dir, want ${need_gb}G ($why)"
    fi
}

echo "== host"
arch=$(uname -m)
case "$arch" in
    x86_64)  pass "architecture: x86_64, use actions-runner-linux-x64" ;;
    aarch64) pass "architecture: aarch64, use actions-runner-linux-arm64" ;;
    *)       fail "architecture: $arch, GitHub ships no Linux runner for it" ;;
esac
# shellcheck source=/dev/null
[ -r /etc/os-release ] && info "os: $(. /etc/os-release && echo "$PRETTY_NAME")"
info "kernel: $(uname -r)"
# Enforcing SELinux can stop systemd from executing the runner's service
# script from a home directory.
command -v getenforce >/dev/null 2>&1 && info "selinux: $(getenforce)"

# mysql: ci/hopsfs-ci.sh creates the schema through the host's mysql client,
# as hops-enterprise's test.jenkinsfile does on the same agent. flock and
# setsid: it serializes the commands of a run and detaches its teardown.
missing=""
for tool in git curl tar sha256sum python3 ssh ss mysql flock setsid; do
    command -v "$tool" >/dev/null 2>&1 || missing="$missing $tool"
done
if [ -z "$missing" ]; then
    pass "tools: git curl tar sha256sum python3 ssh ss mysql flock setsid"
else
    fail "tools missing:$missing"
fi

if command -v timedatectl >/dev/null 2>&1; then
    if [ "$(timedatectl show -p NTPSynchronized --value 2>/dev/null)" = "yes" ]; then
        pass "clock: NTP synchronized"
    else
        warn "clock: not NTP synchronized; TLS to GitHub fails once the clock drifts"
    fi
fi

if id gh-runner >/dev/null 2>&1; then
    if id -nG gh-runner | tr ' ' '\n' | grep -qx docker; then
        info "user gh-runner: exists, in group docker"
    else
        warn "user gh-runner: exists but not in group docker"
    fi
else
    info "user gh-runner: not created yet"
fi

echo "== resources"
cpus=$(nproc)
mem_total_gb=$(awk '/^MemTotal:/ {printf "%d", $2 / 1048576}' /proc/meminfo)
mem_avail_gb=$(awk '/^MemAvailable:/ {printf "%d", $2 / 1048576}' /proc/meminfo)
if [ "$cpus" -ge 4 ]; then
    pass "cpu: $cpus cores"
else
    warn "cpu: $cpus cores, want 4 or more"
fi
# Two runners can run at once. Each run holds a RonDB "small" (data node
# 3000M, mysqld 1400M), the standalone JVM and go test -race.
if [ "$mem_avail_gb" -ge 16 ]; then
    pass "memory: ${mem_avail_gb}G available of ${mem_total_gb}G"
else
    warn "memory: ${mem_avail_gb}G available of ${mem_total_gb}G, two concurrent runs want about 16G"
fi
# --volumes-in-local-dir keeps each RonDB's undo log (1G) and tablespace (2G)
# under the runner's work directory in /home.
check_free_gb /home 20 "two RonDB instances' data plus the Maven repository"

echo "== network"
check_url "github" https://github.com
check_url "github api" https://api.github.com
check_url "github actions" https://pipelines.actions.githubusercontent.com
check_url "github actions results" https://results-receiver.actions.githubusercontent.com
check_url "github action downloads" https://codeload.github.com
check_url "github release downloads" https://objects.githubusercontent.com
check_url "nexus" https://nexus.hops.works/
check_url "maven central" https://repo.maven.apache.org/maven2/
check_url "go module proxy" https://proxy.golang.org/
check_url "go checksum db" https://sum.golang.org/

# The CI clones the private schema repo over SSH with a deploy key. Offer no
# key here: a refusal still proves port 22 reaches GitHub.
ssh_out=$(ssh -T -o BatchMode=yes -o ConnectTimeout=10 -o IdentitiesOnly=yes \
    -o IdentityFile=/dev/null -o StrictHostKeyChecking=no \
    -o UserKnownHostsFile=/dev/null git@github.com 2>&1)
case "$ssh_out" in
    *"Permission denied (publickey)"*) pass "ssh: github.com:22 reachable" ;;
    *) fail "ssh: github.com:22 not reachable: $(echo "$ssh_out" | tail -1)" ;;
esac

echo "== ports"
for port in $HOPSFS_CI_PORTS; do
    listener=$(ss -Htln "sport = :$port")
    if [ -z "$listener" ]; then
        pass "port $port: free"
    else
        fail "port $port: already in use: $listener"
    fi
done

echo "== fuse"
if [ -c /dev/fuse ]; then
    pass "/dev/fuse: present"
else
    fail "/dev/fuse: missing; sudo modprobe fuse, and add fuse to /etc/modules-load.d/fuse.conf"
fi

echo "== docker"
if docker_version=$(docker version --format '{{.Server.Version}}' 2>&1); then
    pass "docker: server $docker_version"

    if compose_version=$(docker compose version --short 2>&1); then
        pass "docker compose: $compose_version"
    else
        fail "docker compose: plugin missing; rondb-docker runs docker compose"
    fi

    check_free_gb "$(docker info --format '{{.DockerRootDir}}')" 20 "CI images and Go build caches"

    # The mount tests mount FUSE as root inside a container with only
    # /dev/fuse and CAP_SYS_ADMIN added (ci/hopsfs-ci.sh test --fuse);
    # a privileged container is the fallback if that mode is refused.
    if docker run --rm --device /dev/fuse --cap-add SYS_ADMIN alpine:3 \
        sh -c 'test -c /dev/fuse && mount -t tmpfs none /mnt' >/dev/null 2>&1; then
        pass "fuse container (/dev/fuse, CAP_SYS_ADMIN): device visible, mount allowed"
    else
        warn "fuse container (/dev/fuse, CAP_SYS_ADMIN): device missing or mount denied; the mount tests need --privileged"
    fi
    if docker run --rm --privileged --device /dev/fuse alpine:3 \
        sh -c 'test -c /dev/fuse && mount -t tmpfs none /mnt' >/dev/null 2>&1; then
        pass "privileged container: /dev/fuse visible, mount allowed"
    else
        fail "privileged container: cannot start one with /dev/fuse, or mount is denied inside it"
    fi

    if docker pull -q "hopsworks/rondb:$RONDB_VERSION" >/dev/null 2>&1; then
        pass "docker hub: pulled hopsworks/rondb:$RONDB_VERSION"
    else
        fail "docker hub: cannot pull hopsworks/rondb:$RONDB_VERSION"
    fi
    if docker pull -q "$MINIO_IMAGE" >/dev/null 2>&1; then
        pass "docker.hops.works: pulled $MINIO_IMAGE"
    else
        fail "docker.hops.works: cannot pull $MINIO_IMAGE"
    fi

    rondb_running=$(docker ps --format '{{.Image}}' | grep -c '^hopsworks/rondb:')
    info "running RonDB containers on this host (Jenkins and others): $rondb_running"
else
    fail "docker: daemon not reachable as $(id -un): $(echo "$docker_version" | tail -1)"
fi

echo "== summary"
echo "$PASSED passed, $WARNED warnings, $FAILED failed"
[ "$FAILED" -eq 0 ]
