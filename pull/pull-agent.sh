#!/bin/sh
set -eu
export LC_ALL=C

if [ "$#" -lt 1 ]; then
    echo "Usage: $0 <user@control_host> [ssh_key]" >&2
    exit 1
fi

CONTROL_HOST="$1"
SSH_KEY="${2:-}"
SSH_OPTS="-o BatchMode=yes"
if [ -n "$SSH_KEY" ]; then
    SSH_OPTS="$SSH_OPTS -i $SSH_KEY"
fi

WORK_DIR="$(mktemp -d /tmp/pyinfra-pull.XXXXXX)"
CTRL_SOCK="$WORK_DIR/ctrl.sock"
CMD_FIFO="$WORK_DIR/cmd.fifo"
RESP_FIFO="$WORK_DIR/resp.fifo"
ERR_FIFO="$WORK_DIR/err.fifo"
mkfifo "$CMD_FIFO" "$RESP_FIFO" "$ERR_FIFO"

HAS_SFTP=0
if command -v sftp >/dev/null 2>&1; then
    HAS_SFTP=1
fi

HAS_CTRL=0
# OpenSSH ControlMaster is not supported on Dropbear
if ssh -V 2>&1 | grep -qi "OpenSSH"; then
    # shellcheck disable=SC2086
    if ssh -fNM -S "$CTRL_SOCK" $SSH_OPTS \
        -o ServerAliveInterval=30 \
        -o ServerAliveCountMax=3 \
        "$CONTROL_HOST" 2>/dev/null; then
        HAS_CTRL=1
    fi
fi

cleanup() {
    if [ "$HAS_CTRL" -eq 1 ]; then
        ssh -S "$CTRL_SOCK" -O exit "$CONTROL_HOST" 2>/dev/null || true
    fi
    rm -rf "$WORK_DIR"
}
trap cleanup EXIT

read_exact_to_file() {
    len="$1"
    out_file="$2"
    if [ "$len" -eq 0 ]; then
        : > "$out_file"
        return 0
    fi
    if head -c "$len" <&3 > "$out_file" 2>/dev/null; then
        return 0
    fi
    # Fallback: chunked dd
    blocks=$((len / 4096))
    rem=$((len % 4096))
    : > "$out_file"
    if [ "$blocks" -gt 0 ]; then
        dd bs=4096 count="$blocks" <&3 >> "$out_file" 2>/dev/null
    fi
    if [ "$rem" -gt 0 ]; then
        dd bs=1 count="$rem" <&3 >> "$out_file" 2>/dev/null
    fi
}

send_done() {
    rc="$1"
    out_f="$2"
    err_f="$3"
    out_len="$(wc -c < "$out_f" | tr -d ' ')"
    err_len="$(wc -c < "$err_f" | tr -d ' ')"
    printf 'DONE %s %s %s\n' "$rc" "$out_len" "$err_len" >&4
    if [ "$out_len" -gt 0 ]; then
        cat "$out_f" >&4
    fi
    if [ "$err_len" -gt 0 ]; then
        cat "$err_f" >&4
    fi
}

send_err() {
    msg="$1"
    msg_len="$(printf '%s' "$msg" | wc -c | tr -d ' ')"
    printf 'ERR %s\n%s' "$msg_len" "$msg" >&4
}

demux_stderr() {
    while IFS= read -r line; do
        case "$line" in
            "E: "*) printf '%s\n' "${line#E: }" >&2 ;;
            *)      printf '%s\n' "$line" ;;
        esac
    done
}

demux_stderr < "$ERR_FIFO" &
DEMUX_PID=$!

if [ "$HAS_CTRL" -eq 1 ]; then
    ssh -S "$CTRL_SOCK" -o BatchMode=yes "$CONTROL_HOST" pull \
        < "$RESP_FIFO" > "$CMD_FIFO" 2> "$ERR_FIFO" &
else
    # shellcheck disable=SC2086
    ssh $SSH_OPTS "$CONTROL_HOST" pull \
        < "$RESP_FIFO" > "$CMD_FIFO" 2> "$ERR_FIFO" &
fi
SSH_PID=$!

exec 4> "$RESP_FIFO"
exec 3< "$CMD_FIFO"

printf 'HELLO 1 sftp=%s,ctrl=%s\n' "$HAS_SFTP" "$HAS_CTRL" >&4

if ! IFS=' ' read -r ok_tok SESSION_ID <&3 || [ "$ok_tok" != "OK" ]; then
    echo "Handshake failed: $ok_tok $SESSION_ID" >&2
    exit 1
fi

EXIT_STATUS=0
while IFS=' ' read -r cmd arg1 arg2 arg3 <&3; do
    case "$cmd" in
        EXEC)
            cmd_len="$arg1"
            cmd_f="$WORK_DIR/cmd.sh"
            out_f="$WORK_DIR/out"
            err_f="$WORK_DIR/err"
            read_exact_to_file "$cmd_len" "$cmd_f"
            set +e
            /bin/sh "$cmd_f" > "$out_f" 2> "$err_f"
            rc=$?
            set -e
            send_done "$rc" "$out_f" "$err_f"
            ;;
        PUT_INLINE)
            mode="$arg1"
            dest_len="$arg2"
            data_len="$arg3"
            dest_f="$WORK_DIR/dest"
            read_exact_to_file "$dest_len" "$dest_f"
            dest="$(cat "$dest_f")"
            dest_dir="$(dirname "$dest")"
            mkdir -p "$dest_dir"
            tmp_dest="$(mktemp "$dest_dir/.pyinfra-tmp.XXXXXX")"
            read_exact_to_file "$data_len" "$tmp_dest"
            chmod "$mode" "$tmp_dest"
            mv -f "$tmp_dest" "$dest"
            : > "$WORK_DIR/empty"
            send_done 0 "$WORK_DIR/empty" "$WORK_DIR/empty"
            ;;
        PUT_SFTP)
            mode="$arg1"
            rel_len="$arg2"
            dest_len="$arg3"
            rel_f="$WORK_DIR/rel"
            dest_f="$WORK_DIR/dest"
            read_exact_to_file "$rel_len" "$rel_f"
            read_exact_to_file "$dest_len" "$dest_f"
            staged_rel="$(cat "$rel_f")"
            dest="$(cat "$dest_f")"
            dest_dir="$(dirname "$dest")"
            mkdir -p "$dest_dir"
            tmp_dest="$(mktemp "$dest_dir/.pyinfra-tmp.XXXXXX")"
            err_f="$WORK_DIR/err"
            : > "$WORK_DIR/empty"
            set +e
            printf 'get %s %s\n' "$staged_rel" "$tmp_dest" | \
                sftp -b - -o BatchMode=yes -o "ControlPath=$CTRL_SOCK" "$CONTROL_HOST" \
                >/dev/null 2>"$err_f"
            rc=$?
            set -e
            if [ "$rc" -eq 0 ]; then
                chmod "$mode" "$tmp_dest"
                mv -f "$tmp_dest" "$dest"
            else
                rm -f "$tmp_dest"
            fi
            send_done "$rc" "$WORK_DIR/empty" "$err_f"
            ;;
        GET_INLINE)
            src_len="$arg1"
            src_f="$WORK_DIR/src"
            read_exact_to_file "$src_len" "$src_f"
            src="$(cat "$src_f")"
            : > "$WORK_DIR/empty"
            if [ -r "$src" ]; then
                send_done 0 "$src" "$WORK_DIR/empty"
            else
                printf 'Cannot read %s\n' "$src" > "$WORK_DIR/err"
                send_done 1 "$WORK_DIR/empty" "$WORK_DIR/err"
            fi
            ;;
        GET_SFTP)
            src_len="$arg1"
            rel_len="$arg2"
            src_f="$WORK_DIR/src"
            rel_f="$WORK_DIR/rel"
            read_exact_to_file "$src_len" "$src_f"
            read_exact_to_file "$rel_len" "$rel_f"
            src="$(cat "$src_f")"
            staged_rel="$(cat "$rel_f")"
            err_f="$WORK_DIR/err"
            : > "$WORK_DIR/empty"
            set +e
            printf 'put %s %s\n' "$src" "$staged_rel" | \
                sftp -b - -o BatchMode=yes -o "ControlPath=$CTRL_SOCK" "$CONTROL_HOST" \
                >/dev/null 2>"$err_f"
            rc=$?
            set -e
            send_done "$rc" "$WORK_DIR/empty" "$err_f"
            ;;
        BYE)
            EXIT_STATUS="${arg1:-0}"
            break
            ;;
        *)
            send_err "Unknown command: $cmd"
            EXIT_STATUS=1
            break
            ;;
    esac
done

exec 3<&-
exec 4>&-
wait "$SSH_PID" 2>/dev/null || true
wait "$DEMUX_PID" 2>/dev/null || true
exit "$EXIT_STATUS"
