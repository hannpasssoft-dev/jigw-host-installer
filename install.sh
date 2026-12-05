#!/usr/bin/env bash
set -euo pipefail
umask 077
fail() { printf '%s\n' "$1" >&2; exit 1; }
root="$HOME/.jigw-hermes"
[[ $OSTYPE == linux* ]] || fail "이 설치기는 Linux에서 실행해야 합니다. 에이전트를 운영할 Linux 서버에서 다시 실행하세요."
if (( EUID == 0 )); then
  printf '%s\n' 'JIGW host installer stopped before setup: current Linux user is root (UID 0).' >&2
  printf '%s\n' 'Use the account that will own the agent files and run its own rootless Docker engine.' >&2
  if [[ -n ${SUDO_USER:-} && $SUDO_USER != root ]]; then
    printf '%s\n' 'If you opened this shell with sudo -i, type exit to leave it.' >&2
  fi
  fail 'In that account, run id -un to confirm the username, then run npx @jigw/install without sudo.'
fi
for tool in curl tar sha256sum mktemp install mv base64 flock timeout loginctl grep; do
  command -v "$tool" >/dev/null || fail "Install the missing tool: $tool. Then run this command again."
done
[[ -x /usr/bin/node ]] && /usr/bin/node -e 'process.exit(Number(process.versions.node.split(".")[0]) >= 22 ? 0 : 1)' || fail "Install Node.js 22 or later at /usr/bin/node and retry."
mkdir -m 700 -- "$root" 2>/dev/null || [[ -d $root && ! -L $root && -O $root && $(stat -c %a "$root") == 700 ]] || fail "Check ownership and permissions on ~/.jigw-hermes (mode 700)."
stage=$(mktemp -d -- "$root/.setup.XXXXXXXX") || fail "Check free space and write access in ~/.jigw-hermes."
trap 'rm -rf -- "$stage"' EXIT
check_worker_host() {
  local linger
  linger=$(timeout 10 loginctl show-user "$EUID" -p Linger --value) ||
    fail "Could not read the unattended service setting for UID $EUID. From this account, check loginctl show-user $EUID -p Linger and retry."
  case "$linger" in
    yes) ;;
    no)
      printf 'The worker may stop after the last SSH session closes (Linger=no, UID %s).\n' "$EUID" >&2
      printf 'Ask a server administrator to run: loginctl enable-linger %q\n' "$(id -un)" >&2
      fail "Then retry from the same Linux account."
      ;;
    *) fail "Unexpected Linger value for UID $EUID. Check loginctl show-user $EUID -p Linger before retrying." ;;
  esac
  command -v systemctl >/dev/null && timeout 10 systemctl --user show-environment >/dev/null ||
    fail "현재 계정의 systemd 사용자 서비스에 연결할 수 없습니다. 설치 계정으로 직접 로그인한 뒤 systemctl --user status를 확인하세요."
  local runtime endpoint options
  runtime=$(loginctl show-user "$EUID" -p RuntimePath --value) ||
    fail "설치 계정의 systemd 런타임 경로를 확인할 수 없습니다. loginctl user 설정을 확인하세요."
  [[ $runtime == /* ]] || fail "설치 계정의 systemd 런타임 경로가 비어 있습니다. 로그인 세션을 확인하세요."
  endpoint=${DOCKER_HOST:-"unix://$runtime/docker.sock"}
  [[ $endpoint == "unix://$runtime/"* && $endpoint != *'/../'* && $endpoint != *'/..' ]] ||
    fail "설치 계정의 런타임 경로 아래에 있는 rootless Docker Unix 소켓을 DOCKER_HOST에 지정한 뒤 다시 실행하세요."
  command -v docker >/dev/null || fail "Docker CLI가 없습니다. 이 계정에 rootless Docker를 준비하세요."
  local socket=${endpoint#unix://} source='default for this user' rc
  [[ -z ${DOCKER_HOST:-} ]] || source=DOCKER_HOST
  if [[ ! -S $socket ]]; then
    printf 'JIGW Docker check stopped: no Unix socket found at %q (%s, UID %s).\n' "$socket" "$source" "$EUID" >&2
    fail "Check the socket path and whether this user can access its parent directory. Check that this user's rootless Docker service has started and is listening at that path. Then retry."
  fi
  timeout 15 docker --host "$endpoint" version --format '{{.Server.Version}}' >/dev/null || {
    rc=$?
    printf 'JIGW Docker check stopped: Unix socket found at %q (%s, UID %s).\n' "$socket" "$source" "$EUID" >&2
    if (( rc == 124 )); then
      printf '%s\n' 'Docker did not return its server version within 15 seconds.' >&2
    else
      printf 'Docker could not read the server version (exit %s). See the Docker error above.\n' "$rc" >&2
    fi
    printf 'From the same account, run: docker --host %q version\n' "$endpoint" >&2
    fail "Check the rootless Docker service status and logs for this socket. Retry when the command shows a Server version."
  }
  options=$(timeout 15 docker --host "$endpoint" info --format '{{range .SecurityOptions}}{{println .}}{{end}}') ||
    fail "JIGW Docker check stopped: the engine returned its version, but docker info failed. Check the Docker error above and run docker info against the same socket."
  grep -Fxq 'name=rootless' <<<"$options" ||
    fail "이 소켓의 Docker는 rootless가 아닙니다. 설치 계정의 rootless Docker 소켓을 확인하세요."
  printf '%s\n' 'services:' '  probe:' '    image: busybox:latest' |
    timeout 15 docker --host "$endpoint" compose -f - config -q ||
    fail "Docker Compose가 실행되지 않습니다. 이 계정의 Docker Compose v2 플러그인을 설치하거나 복구한 뒤 다시 시도하세요."
}
case ${1:-install} in
install)
  check_worker_host
  install -m 700 -- "$0" "$stage/launcher"
  mv -Tf -- "$stage/launcher" "$root/jigw-host-install.sh"
  echo "설치 완료. 서버 실행 환경 확인을 통과했습니다. JIGW 관리자 화면에서 서버 등록 명령을 발급하세요."
  ;;
register)
  [[ $# == 6 && $2 =~ ^https://[a-zA-Z0-9.-]+(:[0-9]+)?$ && $3 =~ ^[a-z0-9][a-z0-9_-]{0,63}$ && $4 =~ ^[a-f0-9-]{36}$ && $5 =~ ^[a-f0-9]{64}$ ]] || fail "관리자 화면에서 발급한 등록 명령 전체를 다시 복사하세요."
  check_worker_host
  IFS= read -r code || fail "등록 코드가 없습니다. 관리자 화면에서 명령을 다시 복사하세요."
  tls=()
  if [[ -n $6 ]]; then printf '%s' "$6" | base64 -d > "$stage/ca.pem"; tls=(--cacert "$stage/ca.pem"); fi
  url="$2/api/managed-agent/host-release?invite=$4&host=$3&sha256=$5"
  status=$(printf '%s' "$code" | curl -q --proto '=https' --silent --show-error --connect-timeout 10 --max-time 120 "${tls[@]}" -H 'Content-Type: text/plain' --data-binary @- -o "$stage/archive" -w '%{http_code}' "$url") || fail "설치는 완료됐습니다. 이 서버에서 등록 주소의 네트워크 경로와 TLS 인증서를 확인한 뒤 등록만 재시도하세요."
  if [[ $status != 200 ]]; then
    printf 'JIGW registration failed (HTTP %s). Server diagnostic:\n' "$status" >&2
    if [[ -s $stage/archive ]]; then head -c 2048 "$stage/archive" >&2; printf '\n' >&2; fi
    fail "Use the request ID and reason above. Do not repeat the same command until the matching registration request is confirmed in JIGW."
  fi
  printf '%s  %s\n' "$5" "$stage/archive" | sha256sum -c || fail "배포본 해시 불일치. 관리자 화면에서 현재 등록 명령을 다시 받으세요."
  dest="$root/release-$5"
  if [[ ! -d $dest ]]; then mkdir "$stage/release"; tar --no-same-owner --no-same-permissions -xzf "$stage/archive" -C "$stage/release"; mv -T "$stage/release" "$dest" || [[ -d $dest ]]; fi
  state="$root/enrollment-$4"
  mkdir -p -m 700 -- "$state"
  printf '%s\n' "$code" | /usr/bin/node "$dest/host/enroll.mjs" enroll --origin "$2" --host "$3" --invite "$4" --state-dir "$state/host-identity" --start-worker
  ;;
*) fail "Run without arguments to install. Obtain the registration command from your administrator." ;;
esac
