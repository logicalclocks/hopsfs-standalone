#!/bin/bash
# runner-setup.sh
#
# Sets up the GitHub Actions runners that start the HopsFS CI jobs in the
# Jenkins on this host (hopsfs-go-client-pull, hopsfs-go-mount-pull) and
# report their results to the pull requests: one runner per repository,
# registered with the label hopsfs, each with a .env pointing at the local
# Jenkins, installed as systemd services. Run it after
# ci/runner-preflight.sh passes, as the user Jenkins runs as: the runners
# run as that user too, so they add no access a pull request's Jenkinsfile
# does not already have.
#
# Needs root only to install the services and, when they are missing, the
# runner's system libraries; without sudo it registers the runners and
# prints the commands for someone with root.
#
# It asks for three secrets and echoes none of them; the Jenkins token is
# written only into the runners' .env files (mode 600):
#   - the API token of the Jenkins user github-runner, which must be allowed
#     to build and cancel only the two CI jobs (Job/Read, Job/Build,
#     Job/Cancel on each, Overall/Read globally)
#   - a registration token for each repository, valid for one hour (the
#     repository's Settings > Actions > Runners > New self-hosted runner, or
#     the actions/runners/registration-token API)
# Rerunning it skips a runner that is already registered.
#
# Environment overrides:
#   RUNNER_ROOT   directory holding one runner per repository (default: ~/gh_runners)
#   JENKINS_URL   Jenkins as seen from this host              (default: http://127.0.0.1:8080)
#   JENKINS_USER  Jenkins user of the API token               (default: github-runner)

set -euo pipefail

RUNNER_VERSION=2.338.2
RUNNER_SHA256_X64=baebf204307bac6193480852732f0aba2ae97b6c5597c244f4d5558390147c40
RUNNER_SHA256_ARM64=670adb2f268fe21dcbb58b3db0e0aa9d5b3bddfe2c651481336e561ff86de945
REPOS=(hopsfs-go-client hopsfs-go-mount)

RUNNER_ROOT="${RUNNER_ROOT:-$HOME/gh_runners}"
JENKINS_URL="${JENKINS_URL:-http://127.0.0.1:8080}"
JENKINS_USER="${JENKINS_USER:-github-runner}"
USER_NAME="$(id -un)"

die() {
  echo "$0: $*" >&2
  exit 1
}

# The token reaches curl through a config on a pipe, never a command line.
jenkins_status() {
  curl -sS -o /dev/null -w '%{http_code}' --max-time 10 \
    --config <(printf 'user = "%s:%s"\n' "$JENKINS_USER" "$jenkins_token") "$JENKINS_URL/$1" || true
}

[ "$(id -u)" != 0 ] || die "run as the user Jenkins runs as, not root; GitHub's config.sh refuses root"
case "$(uname -m)" in
  x86_64)  arch=x64;   sha256=$RUNNER_SHA256_X64 ;;
  aarch64) arch=arm64; sha256=$RUNNER_SHA256_ARM64 ;;
  *) die "no GitHub runner build for $(uname -m)" ;;
esac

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
mkdir -p "$RUNNER_ROOT"
if [ ! -f "$RUNNER_ROOT/$tarball" ]; then
  echo "Downloading GitHub runner $RUNNER_VERSION ($arch)"
  curl -fsSL -o "$RUNNER_ROOT/$tarball" \
    "https://github.com/actions/runner/releases/download/v$RUNNER_VERSION/$tarball"
fi
echo "$sha256  $RUNNER_ROOT/$tarball" | sha256sum -c --quiet - || die "checksum mismatch for $tarball"

root_steps=()
for repo in "${REPOS[@]}"; do
  dir="$RUNNER_ROOT/$repo"
  if [ -f "$dir/.runner" ]; then
    echo "$repo: runner already registered, skipping"
    continue
  fi
  mkdir -p "$dir"
  tar xzf "$RUNNER_ROOT/$tarball" -C "$dir"

  # The runner bundles its .NET runtime but needs ICU from the system.
  if ! ldconfig -p | grep -q 'libicuuc\.so'; then
    echo "Installing the runner's system libraries"
    # installdependencies.sh may not know this distribution; these are the
    # .NET runtime libraries it would install on a RHEL-like one.
    sudo "$dir/bin/installdependencies.sh" ||
      sudo dnf install -y libicu lttng-ust openssl-libs krb5-libs zlib ||
      die "the runner's system libraries are missing; as root run: $dir/bin/installdependencies.sh"
  fi

  read -rs -p "Registration token for logicalclocks/$repo: " registration_token
  echo
  (cd "$dir" && ./config.sh --unattended --replace --url "https://github.com/logicalclocks/$repo" \
    --token "$registration_token" --name "thesofa-$repo" --labels hopsfs --work _work)

  # The runner passes these to every job, where ci/jenkins-run.sh reads them.
  (umask 077 && printf 'JENKINS_URL=%s\nJENKINS_USER=%s\nJENKINS_TOKEN=%s\n' \
    "$JENKINS_URL" "$JENKINS_USER" "$jenkins_token" > "$dir/.env")

  # A systemd service, so the runner survives reboots; svc.sh writes the
  # unit as root and runs the runner as this user.
  if ! (cd "$dir" && sudo ./svc.sh install "$USER_NAME" && sudo ./svc.sh start); then
    root_steps+=("cd $dir && ./svc.sh install $USER_NAME && ./svc.sh start")
  fi
done

echo
if [ ${#root_steps[@]} -gt 0 ]; then
  echo "Registered, but the services are not installed: as root, run"
  printf '  %s\n' "${root_steps[@]}"
  exit 1
fi
failed=false
for repo in "${REPOS[@]}"; do
  if (cd "$RUNNER_ROOT/$repo" && sudo ./svc.sh status) | grep -q 'active (running)'; then
    echo "$repo: runner service running"
  else
    echo "$repo: runner service NOT running; see: cd $RUNNER_ROOT/$repo && sudo ./svc.sh status"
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
