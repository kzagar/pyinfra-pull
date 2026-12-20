#!/bin/sh
set -eu

if [ "$#" -lt 1 ]; then
    echo "Usage: $0 <hostname>" >&2
    exit 1
fi

HOST="$1"
STAGING_ROOT="${PYINFRA_PULL_STAGING_ROOT:-/var/lib/pyinfra-pull/staging}/$HOST"
LOCK_FILE="${PYINFRA_PULL_LOCK_DIR:-/var/lock}/pyinfra-pull-$HOST.lock"
DEPLOY_DIR="${PYINFRA_PULL_DEPLOY_DIR:-/opt/pyinfra-deploy}"

mkdir -p "$STAGING_ROOT" "$(dirname "$LOCK_FILE")"

case "${SSH_ORIGINAL_COMMAND:-}" in
    "sftp"|"internal-sftp"|*/sftp-server*)
        for sftp_srv in /usr/lib/openssh/sftp-server /usr/libexec/sftp-server /usr/lib/ssh/sftp-server; do
            if [ -x "$sftp_srv" ]; then
                exec "$sftp_srv" -d "$STAGING_ROOT" -u 0077
            fi
        done
        echo "sftp-server binary not found" >&2
        exit 1
        ;;
    "pull"|"")
        cd "$DEPLOY_DIR"
        exec flock -n "$LOCK_FILE" pyinfra -y "@stdio/$HOST" deploy.py
        ;;
    *)
        echo "Denied command: ${SSH_ORIGINAL_COMMAND}" >&2
        exit 1
        ;;
esac
