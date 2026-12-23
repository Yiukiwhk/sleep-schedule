#!/usr/bin/env bash
# Restricted deployment entrypoint for the GitHub Actions deploy key.
#
# Installed on the server as /usr/local/sbin/sleep-schedule-deploy and allowed
# through a single sudoers rule for the sleepdeploy user.  It only accepts a
# user-uploaded stage directly under /home/sleepdeploy/incoming, copies that
# stage into a root-owned temporary directory, and then runs the root-owned
# remote_apply_fix.sh.  The deploy key can therefore never make root execute a
# file from the uploaded bundle (for example a replaced schema_check.py).
set -euo pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
umask 022

if [ "$#" -ne 1 ]; then
    echo "usage: $0 /home/sleepdeploy/incoming/<run>" >&2
    exit 2
fi

stage=$1
case "$stage" in
    /home/sleepdeploy/incoming/*) ;;
    *) echo "invalid stage path: $stage" >&2; exit 2 ;;
esac

name=${stage##*/}
case "$name" in
    ''|*[!A-Za-z0-9._-]*) echo "invalid stage name: $name" >&2; exit 2 ;;
esac
if [ "$stage" != "/home/sleepdeploy/incoming/$name" ]; then
    echo "stage must be a direct child of /home/sleepdeploy/incoming" >&2
    exit 2
fi
if [ -L "$stage" ] || [ ! -d "$stage" ]; then
    echo "stage is not a real directory: $stage" >&2
    exit 2
fi
if [ "$(stat -c '%U' -- "$stage")" != sleepdeploy ]; then
    echo "stage must be owned by sleepdeploy: $stage" >&2
    exit 2
fi

special=$(find "$stage" \( -type l -o ! -type d -a ! -type f \) -print -quit)
if [ -n "$special" ]; then
    echo "stage contains a symlink or special file: $special" >&2
    exit 2
fi

root_stage=$(mktemp -d /var/tmp/sleep-schedule-deploy.XXXXXX)
cleanup() { rm -rf -- "$root_stage"; }
trap cleanup EXIT

# Copy without following links so a file swapped for a symlink between the
# check above and this copy cannot pull arbitrary files into the release.
rsync -rlt --no-links --no-specials --chmod=D755,F644 "$stage/" "$root_stage/"
if find "$root_stage" -type l -print -quit | grep -q .; then
    echo "refusing to deploy: copied stage contains a symlink" >&2
    exit 2
fi

export STAGE="$root_stage"
# remote_apply_fix.sh requires this variable; the script runs as root here, so
# sudo does not need a password and the value is never used.
export SUDO_PASS="unused"
# Root-owned copy, not the file from the uploaded stage.
export SCHEMA_CHECK=/usr/local/lib/sleep-schedule-deploy/schema_check.py
if [ ! -f "$SCHEMA_CHECK" ]; then
    echo "trusted schema_check.py is missing: $SCHEMA_CHECK" >&2
    exit 2
fi

/usr/local/lib/sleep-schedule-deploy/remote_apply_fix.sh
