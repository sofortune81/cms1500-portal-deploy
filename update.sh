#!/bin/sh
# Update the portal to the version in portal.env. Backup first, fetch, restart, verify.
# Usage: sh update.sh                                 (reads PORTAL_VERSION from portal.env)
#        sh update.sh 1.2.3                           (also rewrites PORTAL_VERSION)
#        sh update.sh 1.2.3 --tarball portal-1.2.3.tar (air-gapped: load, never pull)
#   portal-<version>.tar in this folder is used automatically when you name that version.
#        sh update.sh 1.2.3 --refuse-older            (what the update watcher runs)
# Exit codes of its own: 2 refused before any change; 7 --refuse-older and the version is older
# than the installed one; 8 the pulled image is not the one our licence server signed.
set -eu
cd "$(dirname "$0")"

# Docker Desktop ends a failed docker command with a "docker ai" upsell; silence it.
export DOCKER_CLI_HINTS=false

# >>> shared preflight: byte-identical in install.sh and update.sh, pinned by a test >>>
# The bundle is four standalone scripts with no library file between them, so this block is
# duplicated rather than sourced. Every failure here is exit 2 plus the one command that
# fixes it: a customer either has Docker or does not, and there is nothing to undo.
require_docker() {
  if ! command -v docker >/dev/null 2>&1; then
    echo "docker is not installed, or not on this shell's PATH." >&2
    echo "  Install Docker Engine: https://docs.docker.com/engine/install/" >&2
    exit 2
  fi
  docker_err=$(docker info 2>&1 >/dev/null) || {
    case "$docker_err" in
      *ermission\ denied*)
        echo "this account may not talk to the docker daemon." >&2
        echo "  Add yourself to the docker group, then log out and back in:" >&2
        echo "    sudo usermod -aG docker \$USER" >&2
        ;;
      *)
        echo "the docker daemon is not reachable." >&2
        echo "  Start it:  sudo systemctl start docker" >&2
        echo "  Check it:  docker info" >&2
        ;;
    esac
    exit 2
  }
}

#: Where the compose plugin lives inside the portal image (Dockerfile copies it there).
COMPOSE_IN_IMAGE="/opt/compose/docker-compose"

# True when the `docker compose` subcommand resolves at all.
have_compose() {
  docker compose version >/dev/null 2>&1
}

# Where a copied plugin must land for THIS user's docker to find it. docker reads
# $DOCKER_CONFIG/cli-plugins, defaulting to $HOME/.docker/cli-plugins, before the system
# directories a distro package would use, so honouring DOCKER_CONFIG is not optional.
# Under `sudo sh install.sh` sudo resets HOME, so this resolves to /root/.docker/cli-plugins
# -- which is also where the sudo'd docker calls later in the same script look, so the run is
# self-consistent either way. It does mean a plugin installed under sudo is invisible to the
# same person running `docker compose` as themselves afterwards, which is why the installer
# prints the path it used.
# Both are tested with ${VAR:-}: a bare $HOME under `set -u` aborts with "parameter not set"
# in the one environment (cron, a bare `env -i` shell) where the diagnosis matters most.
# NOTE this runs in a command substitution, where `exit` leaves only the subshell -- every
# caller is `PLUGIN_DIR=$(compose_plugin_dir) || exit 2`.
compose_plugin_dir() {
  if [ -n "${DOCKER_CONFIG:-}" ]; then
    echo "${DOCKER_CONFIG}/cli-plugins"
    return 0
  fi
  if [ -n "${HOME:-}" ]; then
    echo "${HOME}/.docker/cli-plugins"
    return 0
  fi
  echo "neither DOCKER_CONFIG nor HOME is set, so there is nowhere docker looks for a plugin." >&2
  echo "  Set one and re-run, for example:  HOME=/root sh install.sh <version>" >&2
  return 2
}

# Health wait, run INSIDE the container: the image's own python does the GET -- the same probe
# as the compose healthcheck -- so the host needs no curl or wget. 30 tries, 2s apart.
wait_for_health() {
  health_try=0
  until compose exec -T portal python -P -c \
      "import urllib.request; urllib.request.urlopen('http://127.0.0.1:8000/health')" \
      >/dev/null 2>&1; do
    health_try=$((health_try+1))
    if [ "$health_try" -ge 30 ]; then
      echo "portal did not come up; see: $COMPOSE_CMD logs portal" >&2
      return 1
    fi
    sleep 2
  done
}

# [FEATURE: IN-APP UPDATE] The cron line that lets the portal's Updates tab apply a version
# (install_watcher.sh). Called last, once the portal answers. Never fatal: a host with no cron
# still runs the portal and still updates by hand, so a refusal is a warning naming the retry.
# update.sh calls it too, which is how a bundle that predates the watcher gains it.
# Mutates: the operator's crontab, through install_watcher.sh.
install_update_watcher() {
  if [ ! -f install_watcher.sh ]; then
    echo "warning: install_watcher.sh is not in this folder, so the in-app update watcher was not installed." >&2
    return 0
  fi
  echo "== update watcher"
  if ! sh ./install_watcher.sh; then
    echo "warning: the in-app update watcher was not installed; the portal runs, but its Updates tab cannot apply a version." >&2
    echo "  Fix the cause above, then run:  sh install_watcher.sh" >&2
  fi
  return 0
}
# <<< shared preflight <<<

require_docker

if [ ! -f portal.env ]; then
  echo "portal.env is missing; this host is not installed. Use: sh install.sh <version>" >&2
  exit 2
fi

# Arguments first, so a typo refuses before anything is read or written. A tarball host was
# installed with `install.sh --tarball` and cannot reach the registry at all, so pulling
# there fails AFTER the backup has run and leaves the operator mid-update with no way forward.
NEW_VERSION=""
TARBALL=""
REFUSE_OLDER=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --tarball)
      if [ "$#" -lt 2 ] || [ -z "$2" ]; then
        echo "--tarball needs a file path" >&2
        exit 2
      fi
      TARBALL="$2"
      shift 2
      ;;
    --refuse-older)
      REFUSE_OLDER="--refuse-older"
      shift
      ;;
    -*)
      echo "unknown option: $1" >&2
      echo "usage: sh update.sh [<version>] [--tarball <file>] [--refuse-older]" >&2
      exit 2
      ;;
    *)
      if [ -n "$NEW_VERSION" ]; then
        echo "unexpected argument: $1" >&2
        exit 2
      fi
      NEW_VERSION="$1"
      shift
      ;;
  esac
done
if [ -n "$TARBALL" ] && [ ! -f "$TARBALL" ]; then
  echo "no such tarball: $TARBALL" >&2
  exit 2
fi
# Named a version and its tarball is right here: use it. An offline host has no registry
# credentials, so pulling because the flag was left off is a dead end. A bare `sh update.sh`
# keeps its meaning -- re-apply the version already in portal.env -- and never guesses.
if [ -z "$TARBALL" ] && [ -n "$NEW_VERSION" ] && [ -f "portal-$NEW_VERSION.tar" ]; then
  TARBALL="portal-$NEW_VERSION.tar"
  echo "Using $TARBALL found in this folder."
fi

# Read as text, never sourced. `. ./portal.env` would execute a file of secrets as shell, so a
# pasted AWS secret or Entra id containing a space, a backtick or $(...) would run as the
# operator at update time. Same `sed -n` form install.sh uses on the template. These are for
# the messages below only -- Compose reads the file itself through --env-file.
# Everything that can refuse runs before portal.env is written, so a refusal leaves it
# byte-for-byte as it was and there is nothing to undo.
PORTAL_IMAGE=$(sed -n 's/^PORTAL_IMAGE=//p' portal.env)
PINNED_VERSION=$(sed -n 's/^PORTAL_VERSION=//p' portal.env)

#: container_name in docker-compose.yml.
PORTAL_CONTAINER=cms1500-portal
# The version in the name of the image that container was made from; nothing when there is no
# container or its image has no version in its name.
container_version() {
  container_ref=$(docker inspect --type container --format '{{.Config.Image}}' "$PORTAL_CONTAINER" 2>/dev/null) \
    || return 0
  case "$container_ref" in
    *@*) return 0 ;;   # started by digest
    *:*) ;;
    *) return 0 ;;
  esac
  case "${container_ref##*:}" in
    *[!0-9A-Za-z._-]*) ;;   # a registry port, not a tag
    *) printf '%s\n' "${container_ref##*:}" ;;
  esac
}

# The installed version is the one the portal's container was made from, running or stopped:
# after a failed restart portal.env already names the next one. portal.env answers only when there
# is no container. The image is taken by its id, which nothing can re-point, unlike a tag.
INSTALLED_IMAGE="${PORTAL_IMAGE}:${PINNED_VERSION}"
INSTALLED_VERSION=""
CONTAINER_IMAGE=$(docker inspect --type container --format '{{.Image}}' "$PORTAL_CONTAINER" 2>/dev/null) \
  || CONTAINER_IMAGE=""
if [ -n "$CONTAINER_IMAGE" ]; then
  INSTALLED_IMAGE="$CONTAINER_IMAGE"
  INSTALLED_VERSION=$(container_version)
fi
[ -n "$INSTALLED_VERSION" ] || INSTALLED_VERSION="$PINNED_VERSION"

# An update never installs anything: install.sh provisions the plugin, and a host that lost
# it since then gets the exact commands back rather than a surprise write.
if ! have_compose; then
  PLUGIN_DIR=$(compose_plugin_dir) || exit 2
  echo "the docker compose plugin is missing on this host." >&2
  echo "  Put it back from the portal image (nothing is downloaded):" >&2
  echo "    mkdir -p $PLUGIN_DIR" >&2
  echo "    CID=\$(docker create ${PORTAL_IMAGE}:${INSTALLED_VERSION})" >&2
  echo "    docker cp \$CID:$COMPOSE_IN_IMAGE $PLUGIN_DIR/docker-compose" >&2
  echo "    docker rm -f \$CID" >&2
  echo "    chmod +x $PLUGIN_DIR/docker-compose" >&2
  exit 2
fi

if [ -n "$NEW_VERSION" ]; then
  # Only a strict version charset reaches sed: & expands to the whole match and / ends the
  # replacement, so either inside the argument would corrupt portal.env.
  case "$NEW_VERSION" in
    *[!0-9A-Za-z._-]*) echo "bad version: $NEW_VERSION" >&2; exit 2 ;;
  esac
  # With no such line the substitution matches nothing, and the update would report success
  # while still running the old tag. Refuse instead of updating to a version nobody set.
  if ! grep -q '^PORTAL_VERSION=' portal.env; then
    echo "portal.env has no PORTAL_VERSION= line; cannot pin version $NEW_VERSION." >&2
    exit 2
  fi
fi

# Prints "older" when version $1 is older than $2, else "not older". The order of
# review_portal/update_announcement.py::version_key, which a test holds it to: the dotted core by
# number, then a pre-release below its release, then its label and number. Numbers are compared as
# digits, by length first, because awk's own lose precision.
version_order() {
  printf '%s\n%s\n' "$1" "$2" | LC_ALL=C awk '
    function digits(s) { sub(/[^0-9].*/, "", s); sub(/^0+/, "", s); return s }
    # The added letter makes awk compare as text.
    function text_order(x, y) { x = "n" x; y = "n" y; return x < y ? -1 : (x > y ? 1 : 0) }
    function order(x, y) {
      if (length(x) != length(y)) return length(x) < length(y) ? -1 : 1
      return text_order(x, y)
    }
    {
      dash = index($0, "-")
      core[NR] = dash ? substr($0, 1, dash - 1) : $0
      release[NR] = dash ? 0 : 1
      rest = dash ? substr($0, dash + 1) : ""
      label[NR] = rest
      sub(/[0-9].*/, "", label[NR])
      number[NR] = digits(substr(rest, length(label[NR]) + 1))
      label[NR] = tolower(label[NR])
    }
    END {
      n = split(core[1], a, "[.]"); m = split(core[2], b, "[.]")
      for (i = 1; i <= n || i <= m; i++) {
        result = order(digits(a[i]), digits(b[i]))
        if (result) break
      }
      if (!result) result = release[1] - release[2]
      if (!result) result = text_order(label[1], label[2])
      if (!result) result = order(number[1], number[2])
      print result < 0 ? "older" : "not older"
    }'
}

# What our licence server signed for this version: the image's digest, compared after the pull.
# The host has no Python, so the image already installed does the checking, in a throwaway
# container with no network and data/ read-only: a compromised portal can write data/, not that
# image. -P and -w /app because it can also plant modules in data/, the image's working folder,
# which plain `python -m` imports first. Mounting the folder rather than the files keeps a link
# planted in it inside the container.
# 0 prints the digest, 4 is nothing announced or an offline host, 7 the older-version refusal.
TARGET_VERSION="${NEW_VERSION:-$PINNED_VERSION}"
IMAGE_REF="${PORTAL_IMAGE}:${TARGET_VERSION}"
SIGNED_DIGEST=""
VERIFY_STATUS=1
if [ -d data ]; then
  VERIFY_STATUS=0
  # shellcheck disable=SC2086 # REFUSE_OLDER is empty or the one fixed flag
  VERIFIED=$(docker run --rm --pull never --network none -v "$PWD/data:/data:ro" -w /app --entrypoint python \
    "$INSTALLED_IMAGE" -P -m review_portal.image_verify \
    --version "$TARGET_VERSION" --installed "$INSTALLED_VERSION" $REFUSE_OLDER) || VERIFY_STATUS=$?
fi
case "$VERIFY_STATUS" in
  0) SIGNED_DIGEST=$(printf '%s\n' "$VERIFIED" | sed -n 's/^DIGEST=//p') ;;
  4|7) ;;
  125|126|127)
    # docker's own codes: the check never started, so nothing says this version may go on.
    if [ -n "$REFUSE_OLDER" ]; then
      echo "could not start the installed image $INSTALLED_IMAGE to check version $TARGET_VERSION; nothing was changed." >&2
      echo "  Once docker can run it, ask again, or run by hand:  sh update.sh $TARGET_VERSION" >&2
      exit 2
    fi
    ;;
  *)
    # An installed image from before the check. It still updates, unchecked and saying so, but
    # which version is older needs no image to answer.
    if [ -n "$REFUSE_OLDER" ] && [ "$(version_order "$TARGET_VERSION" "$INSTALLED_VERSION")" != "not older" ]; then
      VERIFY_STATUS=7
    fi
    ;;
esac
if [ "$VERIFY_STATUS" -eq 7 ]; then
  echo "refusing to install $TARGET_VERSION over $INSTALLED_VERSION; to go back, see README.md, 'Rollback'." >&2
  exit 7
fi

# Compose substitutes ${PORTAL_IMAGE}:${PORTAL_VERSION} in docker-compose.yml from the process
# environment, a file literally named `.env`, or --env-file, and from nothing else. The
# service's `env_file: portal.env` populates the CONTAINER, not that substitution, and this
# bundle never creates a `.env`. Every compose call goes through here so the flag cannot be
# dropped from one of them.
compose() {
  docker compose --env-file portal.env "$@"
}
#: What to tell an operator to type; keep in step with `compose` above.
COMPOSE_CMD="docker compose --env-file portal.env"

mkdir -p data/backups
# db_backup runs as root in the container and hands each copy to its folder's owner. The
# watcher runs this script as the operator, so the folder is already theirs; run as root (by
# hand, with sudo) a new data/backups would be root's, so give it to whoever owns the bundle
# and the operator can still copy backups off the host without sudo. The folder only, never
# recursive; the copies stay 0600. -h: data/ is the container's /data, so the name may be a
# planted link, never followed.
if [ "$(id -u)" -eq 0 ]; then
  BUNDLE_OWNER=$(ls -ldn . | awk '{print $3 ":" $4}')
  chown -h "$BUNDLE_OWNER" data/backups \
    || echo "could not give data/backups to $BUNDLE_OWNER; the backup stays root's." >&2
fi
echo "== backup"
compose exec -T portal python -P -m dev_tools.db_backup \
  --db /data/runtime/review_portal/review_portal.db --out /data/backups --keep 14

# portal.env still names the installed version here, and does until the image is on this host and
# has passed: whatever stops the run before that (a failed step, a stalled backup, a reboot) leaves
# no unchecked version for a later `compose up` or update to start from.
if [ -n "$TARBALL" ]; then
  echo "== load $TARBALL"
  docker load -i "$TARBALL"
else
  echo "== pull $IMAGE_REF"
  # Compose takes a variable from the environment before the --env-file.
  ( export PORTAL_VERSION="$TARGET_VERSION"; compose pull )
fi
if [ -n "$TARBALL" ] || [ -z "$SIGNED_DIGEST" ]; then
  # A loaded image carries no registry digest to compare.
  echo "note: $IMAGE_REF was not checked against a signed release." >&2
elif docker image inspect --format '{{range .RepoDigests}}{{println .}}{{end}}' "$IMAGE_REF" \
    | grep -qxF "${PORTAL_IMAGE}@${SIGNED_DIGEST}"; then
  echo "image matches the signed release"
else
  # Off the tag, so no later `compose up` can start it. The installed version's tag goes back to the
  # image its container runs, not to what the tag named before this pull: a run cut off between
  # pull and check leaves an unchecked image there.
  if [ -n "$CONTAINER_IMAGE" ] && [ "$TARGET_VERSION" = "$INSTALLED_VERSION" ]; then
    docker tag "$CONTAINER_IMAGE" "$IMAGE_REF" || true
  else
    docker image rm "$IMAGE_REF" >/dev/null || true
  fi
  echo "the image at $IMAGE_REF is not the one we released; the portal was not changed. Contact support." >&2
  exit 8
fi

# The pin stays even if the restart fails: the image is here, so asking again finishes the job.
# Written beside portal.env and renamed over it, so a full disk never leaves half a file of
# secrets; the copy comes first because it carries the mode and owner over.
if [ -n "$NEW_VERSION" ]; then
  if ! cp -p portal.env portal.env.new \
      || ! chmod u+w portal.env.new \
      || ! sed "s/^PORTAL_VERSION=.*/PORTAL_VERSION=$NEW_VERSION/" portal.env > portal.env.new \
      || ! mv -f portal.env.new portal.env; then
    rm -f portal.env.new || true
    echo "could not write version $NEW_VERSION to portal.env, so the portal was not restarted and still runs $INSTALLED_VERSION." >&2
    echo "  Check the free disk space and that this account may write in $PWD, then run the update again." >&2
    exit 1
  fi
fi
PORTAL_VERSION="$TARGET_VERSION"
echo "== restart"
compose up -d

echo "== health"
wait_for_health || exit 1
# What answered is not proof of what was asked for; compose can leave the old container in place.
if ! docker inspect --type container --format '{{.Config.Image}}' "$PORTAL_CONTAINER" >/dev/null; then
  echo "something answers on the portal's port, but docker did not say which version runs; see: $COMPOSE_CMD ps" >&2
  exit 1
fi
RUNNING_VERSION=$(container_version)
if [ -n "$RUNNING_VERSION" ] && [ "$RUNNING_VERSION" != "$TARGET_VERSION" ]; then
  echo "the portal answers but still runs $RUNNING_VERSION, not $TARGET_VERSION; see: $COMPOSE_CMD ps" >&2
  exit 1
fi
echo "portal ${RUNNING_VERSION:-$PORTAL_VERSION} is up"

install_update_watcher
