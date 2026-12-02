#!/bin/bash
# runner-setup.sh
#
# Sets up the GitHub Actions runners that start the HopsFS CI jobs in the
# Jenkins on this host (hopsfs-go-client-pull, hopsfs-go-mount-pull) and
# report their results to the pull requests: an unprivileged user, one runner
# per repository registered with the label hopsfs, each runner's .env
# pointing at the local Jenkins, and both runners installed as systemd
# services. Run it after ci/runner-preflight.sh passes, as a user with sudo.
#
# It asks for three secrets and echoes none of them; the Jenkins token is
# written only into the runners' .env files (mode 600):
#   - the API token of the Jenkins user github-runner, which must be allowed
#     to build and cancel only the two CI jobs (Job/Read, Job/Build,
#     Job/Cancel on each, Overall/Read globally): any pull request's
#     workflow can read the token
#   - a registration token for each repository, valid for one hour (the
#     repository's Settings > Actions > Runners > New self-hosted runner, or
#     the actions/runners/registration-token API)
# Rerunning it skips a runner that is already registered.
#
# Environment overrides:
#   RUNNER_USER   user the runners run as        (default: gh-runner)
#   JENKINS_URL   Jenkins as seen from this host (default: http://127.0.0.1:8080)
#   JENKINS_USER  Jenkins user of the API token  (default: github-runner)

set -euo pipefail

RUNNER_VERSION=2.338.2
RUNNER_SHA256_X64=baebf204307bac6193480852732f0aba2ae97b6c5597c244f4d5558390147c40
RUNNER_SHA256_ARM64=670adb2f268fe21dcbb58b3db0e0aa9d5b3bddfe2c651481336e561ff86de945
REPOS=(hopsfs-go-client hopsfs-go-mount)

RUNNER_USER="${RUNNER_USER:-gh-runner}"
JENKINS_URL="${JENKINS_URL:-http://127.0.0.1:8080}"
JENKINS_USER="${JENKINS_USER:-github-runner}"

die() {
  echo "$0: $*" >&2
  exit 1
}

as_runner() {
  sudo -u "$RUNNER_USER" -H "$@"
}

# The token reaches curl through a config on a pipe, never a command line.
jenkins_status() {
  curl -sS -o /dev/null -w '%{http_code}' --max-time 10 \
    --config <(printf 'user = "%s:%s"\n' "$JENKINS_USER" "$jenkins_token") "$JENKINS_URL/$1" || true
}

case "$(uname -m)" in
  x86_64)  arch=x64;   sha256=$RUNNER_SHA256_X64 ;;
  aarch64) arch=arm64; sha256=$RUNNER_SHA256_ARM64 ;;
  *) die "no GitHub runner build for $(uname -m)" ;;
esac
sudo true || die "needs a user that may run sudo"

if ! id "$RUNNER_USER" >/dev/null 2>&1; then
  echo "Creating user $RUNNER_USER"
  sudo useradd -m -s /bin/bash "$RUNNER_USER"
fi
# The runners only call GitHub and Jenkins; with Docker access, any pull
# request's workflow would be root on this host.
if id -nG "$RUNNER_USER" | tr ' ' '\n' | grep -qx docker; then
  die "$RUNNER_USER is in the docker group; remove it (sudo gpasswd -d $RUNNER_USER docker)"
fi
home="$(getent passwd "$RUNNER_USER" | cut -d: -f6)"

read -rs -p "API token of the Jenkins user $JENKINS_USER: " jenkins_token
echo
# Proves the token and the user. That the user may build and cancel only
# the two CI jobs is set and checked in Jenkins (ci/RUNNER.md): Jenkins
# offers no remote probe for build permission short of starting a build.
for job in hopsfs-go-client-pull hopsfs-go-mount-pull; do
  status="$(jenkins_status "job/$job/api/json")"
  [ "$status" = 200 ] || die "$JENKINS_USER cannot read job $job at $JENKINS_URL (HTTP $status)"
done
echo "Jenkins token: reads both CI jobs"

tarball="actions-runner-linux-$arch-$RUNNER_VERSION.tar.gz"
as_runner mkdir -p "$home/runners"
if ! as_runner test -f "$home/runners/$tarball"; then
  echo "Downloading GitHub runner $RUNNER_VERSION ($arch)"
  as_runner curl -fsSL -o "$home/runners/$tarball" \
    "https://github.com/actions/runner/releases/download/v$RUNNER_VERSION/$tarball"
fi
echo "$sha256  $home/runners/$tarball" | as_runner sha256sum -c --quiet - || die "checksum mismatch for $tarball"

dependencies_installed=false
for repo in "${REPOS[@]}"; do
  dir="$home/runners/$repo"
  if as_runner test -f "$dir/.runner"; then
    echo "$repo: runner already registered, skipping"
    continue
  fi
  as_runner mkdir -p "$dir"
  as_runner tar xzf "$home/runners/$tarball" -C "$dir"

  if [ "$dependencies_installed" = false ]; then
    echo "Installing the runner's system libraries"
    # installdependencies.sh may not know this distribution; these are the
    # .NET runtime libraries it would install on a RHEL-like one.
    sudo "$dir/bin/installdependencies.sh" ||
      sudo dnf install -y libicu lttng-ust openssl-libs krb5-libs zlib
    dependencies_installed=true
  fi

  read -rs -p "Registration token for logicalclocks/$repo: " registration_token
  echo
  # shellcheck disable=SC2016
  as_runner bash -c 'cd "$1" && ./config.sh --unattended --replace --url "https://github.com/logicalclocks/$2" \
    --token "$3" --name "thesofa-$2" --labels hopsfs --work _work' _ "$dir" "$repo" "$registration_token"

  # The runner passes these to every job, where ci/jenkins-run.sh reads them.
  # shellcheck disable=SC2016
  printf 'JENKINS_URL=%s\nJENKINS_USER=%s\nJENKINS_TOKEN=%s\n' "$JENKINS_URL" "$JENKINS_USER" "$jenkins_token" |
    as_runner sh -c 'umask 077 && cat > "$1"' _ "$dir/.env"

  # svc.sh must run from the runner directory, which only the runner user
  # and root can enter.
  sudo bash -c 'cd "$1" && ./svc.sh install "$2" && ./svc.sh start' _ "$dir" "$RUNNER_USER"
done

echo
failed=false
for repo in "${REPOS[@]}"; do
  if sudo bash -c 'cd "$1" && ./svc.sh status' _ "$home/runners/$repo" | grep -q 'active (running)'; then
    echo "$repo: runner service running"
  else
    echo "$repo: runner service NOT running; see: sudo bash -c 'cd $home/runners/$repo && ./svc.sh status'"
    failed=true
  fi
done
if [ "$failed" = true ]; then
  # On an SELinux host, systemd may be denied executing the runner from a
  # home directory (status=203/EXEC).
  command -v getenforce >/dev/null 2>&1 && echo "SELinux: $(getenforce); check: sudo ausearch -m avc -ts recent"
  exit 1
fi
echo "Both runners are registered and running; they show as Idle under each repository's Settings > Actions > Runners."
