#!/bin/bash
# runner-setup.sh
#
# Sets up the GitHub Actions runners that start the HopsFS CI jobs in the
# Jenkins on this host (hopsfs-go-client-pull, hopsfs-go-mount-pull) and
# report their results to the pull requests: one runner per repository,
# registered with the label hopsfs, each with a .env pointing at the local
# Jenkins, running as a systemd user service. Run it after
# ci/runner-preflight.sh passes, as the user Jenkins runs as, logged in over
# ssh (su leaves no systemd user instance): the runners run as that user
# too, so they add no access a pull request's Jenkinsfile does not already
# have.
#
# Needs no root. It enables lingering for the user itself, which systemd
# allows by default; root is needed only where a local policy forbids that,
# or when ICU, a system library the runner needs, is missing. The script
# prints the root command in either case.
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
systemctl --user show-environment >/dev/null 2>&1 ||
  die "no systemd user instance for $USER_NAME; log in as $USER_NAME over ssh instead of su, or export XDG_RUNTIME_DIR=/run/user/$(id -u)"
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

for repo in "${REPOS[@]}"; do
  dir="$RUNNER_ROOT/$repo"
  if [ -f "$dir/.runner" ]; then
    echo "$repo: runner already registered, skipping"
    continue
  fi
  mkdir -p "$dir"
  tar xzf "$RUNNER_ROOT/$tarball" -C "$dir"

  # The runner bundles its .NET runtime but needs ICU from the system.
  # installdependencies.sh may not know this distribution; the dnf line
  # installs what it would on a RHEL-like one.
  if ! ldconfig -p | grep -q 'libicuuc\.so'; then
    die "the runner's system libraries are missing; as root run
  $dir/bin/installdependencies.sh || dnf install -y libicu lttng-ust openssl-libs krb5-libs zlib
then run this script again"
  fi

  read -rs -p "Registration token for logicalclocks/$repo: " registration_token
  echo
  (cd "$dir" && ./config.sh --unattended --replace --url "https://github.com/logicalclocks/$repo" \
    --token "$registration_token" --name "thesofa-$repo" --labels hopsfs --work _work)

  # The runner passes these to every job, where ci/jenkins-run.sh reads them.
  (umask 077 && printf 'JENKINS_URL=%s\nJENKINS_USER=%s\nJENKINS_TOKEN=%s\n' \
    "$JENKINS_URL" "$JENKINS_USER" "$jenkins_token" > "$dir/.env")
done

# A user service per runner, the unit svc.sh would install system-wide,
# minus User= (it runs as this user) and with the user target.
units="$HOME/.config/systemd/user"
mkdir -p "$units"
for repo in "${REPOS[@]}"; do
  dir="$RUNNER_ROOT/$repo"
  cp "$dir/bin/runsvc.sh" "$dir/runsvc.sh"
  cat > "$units/github-runner-$repo.service" <<EOF
[Unit]
Description=GitHub Actions runner thesofa-$repo (logicalclocks/$repo)
After=network-online.target

[Service]
ExecStart=$dir/runsvc.sh
WorkingDirectory=$dir
KillMode=process
KillSignal=SIGTERM
TimeoutStopSec=5min
Restart=on-failure
RestartSec=30

[Install]
WantedBy=default.target
EOF
done
systemctl --user daemon-reload
for repo in "${REPOS[@]}"; do
  systemctl --user enable --now "github-runner-$repo.service"
done

echo
failed=false
for repo in "${REPOS[@]}"; do
  if systemctl --user is-active --quiet "github-runner-$repo.service"; then
    echo "$repo: runner service running"
  else
    echo "$repo: runner service NOT running; see: systemctl --user status github-runner-$repo"
    failed=true
  fi
done
# Without lingering, user services stop at the user's last logout and do
# not start at boot. systemd's default policy lets users enable it for
# themselves; only a stricter local policy needs root.
if [ "$(loginctl show-user "$USER_NAME" -p Linger --value 2>/dev/null)" = yes ]; then
  echo "Lingering is on for $USER_NAME: the runners start at boot and survive logout."
elif loginctl enable-linger --no-ask-password "$USER_NAME" 2>/dev/null; then
  echo "Enabled lingering for $USER_NAME: the runners start at boot and survive logout."
else
  echo "Could not enable lingering for $USER_NAME; as root, once: loginctl enable-linger $USER_NAME"
  failed=true
fi
[ "$failed" = false ] || exit 1
echo "They show as Idle under each repository's Settings > Actions > Runners."
echo "Status and logs: systemctl --user status 'github-runner-*'; journalctl --user -u 'github-runner-*' -f"
