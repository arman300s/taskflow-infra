#!/usr/bin/env bash
# Releases the TaskFlow API to tf-app as automation_bot over SSH (no root, no password).
# A new release goes live only if /health answers with its version. Otherwise the previous
# release is switched back automatically and the script fails.
#
#   scripts/release.sh deploy            # the code of the current commit
#   scripts/release.sh rollback [name]   # back to the previous release, or to the named one
#   scripts/release.sh list              # releases on the server (* live, - previous)
#
# Runs the same way from GitHub Actions (.github/workflows/deploy.yml) and from the laptop (make deploy).
# Environment:
#   DEPLOY_HOST     server address        (default: tf-app in ansible/inventory/hosts.yml)
#   DEPLOY_KEY      SSH key of the bot    (default: ~/.ssh/taskflow_automation_ed25519)
#   KEEP_RELEASES   releases kept         (default: 5)
#   HEALTH_TIMEOUT  seconds for /health   (default: 30)
set -euo pipefail
cd "$(dirname "$0")/.."

ACTION=${1:-}
NAME=${2:-}
KEY=${DEPLOY_KEY:-$HOME/.ssh/taskflow_automation_ed25519}
HOST=${DEPLOY_HOST:-$(sed -n 's/^ *tf-app: { ansible_host: \([^,]*\),.*/\1/p' ansible/inventory/hosts.yml)}
KEEP=${KEEP_RELEASES:-5}
TIMEOUT=${HEALTH_TIMEOUT:-30}
PORT=${APP_PORT:-8000}

die() { echo "error: $*" >&2; exit 1; }
[[ -n $HOST ]] || die "no tf-app address in ansible/inventory/hosts.yml"
[[ $KEEP =~ ^[0-9]+$ && $TIMEOUT =~ ^[0-9]+$ && $PORT =~ ^[0-9]+$ ]] || die "KEEP_RELEASES, HEALTH_TIMEOUT and APP_PORT must be numbers"
# release names go into a remote command line - allow only safe characters
[[ -z $NAME || $NAME =~ ^v[0-9A-Za-z._-]+$ ]] || die "invalid release name: $NAME"

# one SSH connection for the whole run (UFW allows only 6 new SSH connections per 30 s)
SOCK=$(mktemp -u "${TMPDIR:-/tmp}/tf-release.XXXXXX")
SSH_OPTS=(-i "$KEY" -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=15
          -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$HOME/.ssh/known_hosts_taskflow"
          -o ControlMaster=auto -o ControlPath="$SOCK" -o ControlPersist=60)
DEST="automation_bot@$HOST"
trap 'ssh "${SSH_OPTS[@]}" -O exit "$DEST" 2>/dev/null || true' EXIT

# ---------------------------------------------------------------- runs on the server
read -r -d '' REMOTE <<'EOF' || true
set -euo pipefail
APP=/opt/taskflow
REL=$APP/releases

live()     { [[ -e $APP/current ]] && basename "$(readlink -f "$APP/current")" || true; }
previous() { [[ -e $APP/previous ]] && basename "$(readlink -f "$APP/previous")" || true; }
version()  { sed -n 's/^VERSION = "\(.*\)"/\1/p' "$REL/$1/taskflow_api.py"; }
newest()   { find "$REL" -mindepth 1 -maxdepth 1 -type d ! -name '.*' -printf '%T@ %f\n' | sort -rn | cut -d' ' -f2; }

# atomic switch of a symlink: create a new link, then rename it over the old one
link() { ln -sfn "$REL/$2" "$APP/.$1.tmp" && mv -Tf "$APP/.$1.tmp" "$APP/$1"; }

healthy() { # healthy <version>: wait until /health reports this version
  local v
  for _ in $(seq 1 "$TIMEOUT"); do
    v=$(curl -fsS --max-time 2 "http://127.0.0.1:$PORT/health" 2>/dev/null |
        python3 -c 'import json,sys; print(json.load(sys.stdin)["version"])' 2>/dev/null) || v=
    [[ $v == "$1" ]] && return 0
    sleep 1
  done
  return 1
}

restart() { sudo -n systemctl restart taskflow; }

activate() { # activate <release>: make it live and keep the old one as 'previous'
  local new=$1 old prev_before
  old=$(live); prev_before=$(previous)
  [[ -f $REL/$new/taskflow_api.py ]] || { echo "release $new does not exist"; exit 1; }
  if [[ $new != "$old" ]]; then
    [[ -n $old ]] && link previous "$old"
    link current "$new"
  fi
  restart
  if healthy "$(version "$new")"; then
    echo "live: $new (v$(version "$new")), previous: $(previous)"
    return 0
  fi

  echo "!! $new did not report v$(version "$new") on /health within ${TIMEOUT}s"
  sudo -n systemctl --no-pager status taskflow | tail -n 15 || true
  if [[ -n $old && $old != "$new" ]]; then
    echo "!! automatic rollback to $old"
    link current "$old"
    if [[ -n $prev_before ]]; then link previous "$prev_before"; else rm -f "$APP/previous"; fi
    restart
    if healthy "$(version "$old")"; then echo "rolled back: $old is live again"
    else echo "!! $old does not answer either - follow RUNBOOK.md"; fi
  fi
  exit 1
}

cleanup() { # keep the newest $KEEP releases, never the live or the previous one
  local live_r prev_r
  live_r=$(live); prev_r=$(previous)
  newest | tail -n +"$((KEEP + 1))" | while read -r r; do
    [[ $r == "$live_r" || $r == "$prev_r" ]] && continue
    if rm -rf "${REL:?}/$r" 2>/dev/null; then echo "removed old release $r"
    else echo "could not remove old release $r (no write permission)"; fi
  done
}

ACTION=$1; NAME=${2:-}
exec 9>"$REL/.lock"
flock -w 120 9 || { echo "another release is running"; exit 1; }

case $ACTION in
  stage)
    rm -rf "$REL/.staging-$NAME"; mkdir -p "$REL/.staging-$NAME" ;;
  deploy)
    if [[ -d $REL/$NAME ]]; then
      echo "$NAME is already on the server, reusing it"; rm -rf "$REL/.staging-$NAME"
    else
      chmod 755 "$REL/.staging-$NAME/taskflow_api.py"
      mv -T "$REL/.staging-$NAME" "$REL/$NAME"
    fi
    activate "$NAME"
    cleanup ;;
  rollback)
    target=${NAME:-$(previous)}
    [[ -n $target ]] || target=$(newest | grep -vx "$(live)" | head -n 1 || true)
    [[ -n $target ]] || { echo "no other release to roll back to"; exit 1; }
    echo "rollback: $(live) -> $target"
    activate "$target" ;;
  list)
    live_r=$(live); prev_r=$(previous)
    newest | while read -r r; do
      mark=' '
      if [[ $r == "$live_r" ]]; then mark='*'; elif [[ $r == "$prev_r" ]]; then mark='-'; fi
      printf '%s %-24s %s\n' "$mark" "$r" "$(date -r "$REL/$r" '+%F %T')"
    done ;;
esac
EOF
# ----------------------------------------------------------------------------------

# shellcheck disable=SC2029  # the command line is meant to be built here, values are validated above
on_server() { ssh "${SSH_OPTS[@]}" "$DEST" "TIMEOUT=$TIMEOUT KEEP=$KEEP PORT=$PORT bash -s -- $*" <<<"$REMOTE"; }

case $ACTION in
  deploy)
    [[ -z $(git status --porcelain -- app/taskflow_api.py) ]] ||
      die "app/taskflow_api.py has uncommitted changes - commit them, a release is always one commit"
    VERSION=$(sed -n 's/^VERSION = "\(.*\)"/\1/p' app/taskflow_api.py)
    RELEASE="v$VERSION-$(git rev-parse --short=7 HEAD)"
    echo ">> release $RELEASE -> $HOST"
    on_server stage "$RELEASE"
    scp "${SSH_OPTS[@]}" -q app/taskflow_api.py "$DEST:/opt/taskflow/releases/.staging-$RELEASE/"
    on_server deploy "$RELEASE" ;;
  rollback)
    echo ">> rollback on $HOST"
    on_server rollback "$NAME" ;;
  list)
    on_server list ;;
  *)
    sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
