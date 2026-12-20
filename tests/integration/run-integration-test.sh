#!/bin/sh
set -eu

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
REPO_ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/../.." && pwd)"

NET_NAME="pyinfra-pull-test-$$"
CTRL_NAME="pyinfra-pull-ctrl-$$"
TARGET_NAME="pyinfra-pull-target-$$"
WORK_DIR="$(mktemp -d)"

cleanup() {
    podman logs "$CTRL_NAME" >&2 || true
    podman rm -f "$CTRL_NAME" "$TARGET_NAME" >/dev/null 2>&1 || true
    podman network rm "$NET_NAME" >/dev/null 2>&1 || true
    rm -rf "$WORK_DIR"
}
trap cleanup EXIT

ssh-keygen -t ed25519 -N "" -f "$WORK_DIR/id_ed25519" >/dev/null
PUB_KEY="$(cat "$WORK_DIR/id_ed25519.pub")"
printf 'command="/usr/local/bin/ssh-dispatch.sh test-target",no-port-forwarding,no-X11-forwarding,no-agent-forwarding %s\n' "$PUB_KEY" > "$WORK_DIR/authorized_keys"
chmod 600 "$WORK_DIR/id_ed25519"
chmod 644 "$WORK_DIR/authorized_keys"

podman network create "$NET_NAME" >/dev/null

podman build -t pyinfra-pull-control -f "$SCRIPT_DIR/Containerfile.control" "$REPO_ROOT"
podman build -t pyinfra-pull-target -f "$SCRIPT_DIR/Containerfile.target" "$REPO_ROOT"

podman run -d --name "$CTRL_NAME" --network "$NET_NAME" \
    -v "$WORK_DIR/authorized_keys:/home/pyinfra/.ssh/authorized_keys:ro,Z" \
    pyinfra-pull-control >/dev/null

# Wait briefly for sshd to start
sleep 1

echo "=== Case 1: sftp=1, ctrl=1 ==="
podman run --rm --network "$NET_NAME" \
    -v "$WORK_DIR/id_ed25519:/root/.ssh/id_ed25519:ro,Z" \
    pyinfra-pull-target \
    /bin/sh -eu -c "
        mkdir -p /root/.ssh
        ssh-keyscan -H $CTRL_NAME >> /root/.ssh/known_hosts 2>/dev/null
        /usr/local/bin/pull-agent.sh pyinfra@$CTRL_NAME /root/.ssh/id_ed25519
        grep -qx 'pyinfra-pull-ok' /tmp/pyinfra-pull-verified
        test -s /tmp/pyinfra-pull-uploaded.py
        test \"\$(wc -c < /tmp/pyinfra-pull-large.bin)\" -eq 131072
        jq --version >/dev/null
        grep -qx 'host=test-target' /etc/pyinfra-pull-test.conf
        grep -qx 'env=integration' /etc/pyinfra-pull-test.conf
    "

echo "=== Case 2: sftp=0, ctrl=1 ==="
podman run --rm --network "$NET_NAME" \
    -v "$WORK_DIR/id_ed25519:/root/.ssh/id_ed25519:ro,Z" \
    pyinfra-pull-target \
    /bin/sh -eu -c "
        mkdir -p /root/.ssh /tmp/nosftp-bin
        ssh-keyscan -H $CTRL_NAME >> /root/.ssh/known_hosts 2>/dev/null
        ln -s /usr/bin/ssh /tmp/nosftp-bin/ssh
        PATH=/tmp/nosftp-bin:/bin /usr/local/bin/pull-agent.sh pyinfra@$CTRL_NAME /root/.ssh/id_ed25519
        grep -qx 'pyinfra-pull-ok' /tmp/pyinfra-pull-verified
        test -s /tmp/pyinfra-pull-uploaded.py
        test \"\$(wc -c < /tmp/pyinfra-pull-large.bin)\" -eq 131072
    "

echo "=== Case 3: sftp=0, ctrl=0 ==="
podman run --rm --network "$NET_NAME" \
    -v "$WORK_DIR/id_ed25519:/root/.ssh/id_ed25519:ro,Z" \
    pyinfra-pull-target \
    /bin/sh -eu -c "
        mkdir -p /root/.ssh /tmp/noctrl-bin
        ssh-keyscan -H $CTRL_NAME >> /root/.ssh/known_hosts 2>/dev/null
        printf '#!/bin/sh\nif [ \"\$1\" = \"-V\" ]; then echo Dropbear; exit 0; fi\nexec /usr/bin/ssh \"\$@\"\n' > /tmp/noctrl-bin/ssh
        chmod +x /tmp/noctrl-bin/ssh
        PATH=/tmp/noctrl-bin:/bin /usr/local/bin/pull-agent.sh pyinfra@$CTRL_NAME /root/.ssh/id_ed25519
        grep -qx 'pyinfra-pull-ok' /tmp/pyinfra-pull-verified
        test -s /tmp/pyinfra-pull-uploaded.py
        test \"\$(wc -c < /tmp/pyinfra-pull-large.bin)\" -eq 131072
    "

echo "=== Case 4: push mode ==="
chmod 644 "$WORK_DIR/id_ed25519.pub"
podman run -d --name "$TARGET_NAME" --network "$NET_NAME" \
    -v "$WORK_DIR/id_ed25519.pub:/root/.ssh/authorized_keys:ro,Z" \
    pyinfra-pull-target /usr/sbin/sshd -D -e >/dev/null
sleep 1

podman run --rm --network "$NET_NAME" \
    -v "$WORK_DIR/id_ed25519:/tmp/id_ed25519:ro,Z" \
    pyinfra-pull-control \
    /bin/sh -eu -c "
        mkdir -p /root/.ssh
        printf 'Host test-target\n  HostName %s\n  User root\n  IdentityFile /tmp/id_ed25519\n  StrictHostKeyChecking no\n  UserKnownHostsFile /dev/null\n' '$TARGET_NAME' > /root/.ssh/config
        cd /opt/pyinfra-deploy
        pyinfra -y test-target deploy.py
    "

podman exec "$TARGET_NAME" /bin/sh -eu -c "
    grep -qx 'pyinfra-pull-ok' /tmp/pyinfra-pull-verified
    test -s /tmp/pyinfra-pull-uploaded.py
    test \"\$(wc -c < /tmp/pyinfra-pull-large.bin)\" -eq 131072
    jq --version >/dev/null
    grep -qx 'host=test-target' /etc/pyinfra-pull-test.conf
    grep -qx 'env=integration' /etc/pyinfra-pull-test.conf
"

echo "All integration test cases passed."
