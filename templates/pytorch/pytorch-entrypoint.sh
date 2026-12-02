#!/bin/bash
set -e

CONTAINERD_SOCKET=/var/run/docker/containerd/containerd.sock

# dind:0.0.2 pins iptables-legacy, and a kernel without ip_tables (Debian 12+ hosts, the 7.0 CI runner) has no legacy
# nat table, so the inner dockerd died at `iptables -t nat -N DOCKER`. Take whichever backend can open nat (DAH-2856).
select_iptables_backend() {
    local backend
    for backend in nft legacy; do
        if iptables-$backend -t nat -L -n >/dev/null 2>&1; then
            update-alternatives --set iptables /usr/sbin/iptables-$backend >/dev/null 2>&1 || true
            update-alternatives --set ip6tables /usr/sbin/ip6tables-$backend >/dev/null 2>&1 || true
            return 0
        fi
    done
}

# Starts the nested containerd and dockerd and waits until dockerd answers.
# Returns non-zero when the NVIDIA setup fails or dockerd never answers.
start_docker() {
    mkdir -p /var/run /var/lib/docker
    # This entrypoint is the first process after a container (re)start, so any
    # pidfile left by a previous run is stale by definition. Without this,
    # dockerd refuses to start when the recycled PID happens to be alive
    # ("process with PID N is still running") and the container restart-loops
    # (DAH-2341). A stale containerd socket refuses dockerd's first dial, and
    # gRPC then waits out its 1 s backoff before the next one.
    rm -f /var/run/docker.pid "$CONTAINERD_SOCKET"
    select_iptables_backend
    echo "Starting Docker daemon..."
    # containerd is started here rather than by dockerd: dockerd dials the
    # containerd it starts itself before its socket exists and retries after
    # gRPC's 1 s backoff, while with a containerd address a missing socket is
    # retried every 10 ms. Config: /etc/containerd/config.toml, same paths as before.
    # dockerd restarts a containerd it started itself, so an exited one is restarted
    # here whatever its exit code (SIGTERM gives 0); the shims keep the nested
    # containers running meanwhile.
    # The address is in /etc/docker/daemon.json ("containerd"), not a flag, so every
    # dockerd uses this containerd: one started by hand otherwise starts a second
    # containerd on the same root, which blocks on the metadata DB lock (DAH-6895).
    while :; do containerd >> /var/log/containerd.log 2>&1; sleep 1; done &
    dockerd --host=unix:///var/run/docker.sock > /var/log/dockerd.log 2>&1 &
    dockerd_pid=$!

    # dockerd needs ~0.5 s before it can run a GPU container, so the links are ready first
    echo "Preparing NVIDIA device paths for nested Docker..."
    if ! /nvidia-setup.sh; then
        echo "nvidia-setup.sh failed; nested containers would not see the GPU" >&2
        return 1
    fi

    # A deadline in wall time: a dockerd that accepts on its socket but never
    # answers makes every probe wait its full --max-time.
    local deadline=$((SECONDS + 30))
    while (( SECONDS < deadline )); do
        if curl -sf --max-time 1 --unix-socket /var/run/docker.sock http://localhost/_ping >/dev/null 2>&1; then
            echo "Docker daemon is ready."
            return 0
        fi
        kill -0 "$dockerd_pid" 2>/dev/null || break
        sleep 0.02
    done

    echo "Docker daemon did not become ready. Recent logs:" >&2
    tail -n 50 /var/log/containerd.log /var/log/dockerd.log >&2 || true
    return 1
}

if [[ "${ENABLE_DIND}" != "true" ]]; then
    exec "$@"
fi

# A dockerd that exits after it answered (a full /var/lib/docker volume kills
# it) is started again, as containerd is, so Docker comes back by itself once
# space is freed; nothing else restarts it (DAH-6895). A failed first start still
# ends the pod (start_docker returns non-zero before this runs).
# Alive and not a zombie: once the entrypoint execs the caller's command, that
# command is dockerd's parent and may never reap it, so kill -0 alone would
# still see a dead dockerd.
running() {
    kill -0 "$1" 2>/dev/null && [ "$(sed -E 's/.*\) ([A-Z]).*/\1/' "/proc/$1/stat" 2>/dev/null)" != Z ]
}

# A dockerd restarted by hand (service docker restart) is watched, not doubled: an
# answering socket or a live dockerd in the pidfile means one is up, and a second
# one would take docker.sock from it.
supervise_dockerd() {
    # A failed write to a full disk must not end the loop.
    set +e
    local pid=$1 owner
    while :; do
        while running "$pid"; do sleep 1; done
        sleep 2
        if curl -sf --max-time 1 --unix-socket /var/run/docker.sock http://localhost/_ping >/dev/null 2>&1; then continue; fi
        owner=$(cat /var/run/docker.pid 2>/dev/null)
        # The name check skips a PID that a dead dockerd left and another process got since.
        if [ -n "$owner" ] && running "$owner" && [ "$(cat "/proc/$owner/comm" 2>/dev/null)" = dockerd ]; then
            pid=$owner
            continue
        fi
        echo "dockerd exited; starting it again" >> /var/log/dockerd.log 2>/dev/null
        rm -f /var/run/docker.pid
        dockerd --host=unix:///var/run/docker.sock >> /var/log/dockerd.log 2>&1 &
        pid=$!
    done
}

# Because dockerd is started from this ENTRYPOINT rather than CMD, the nested
# daemon comes up even when the caller overrides CMD (lium's validator passes
# the renter's startup command as CMD). That command may call docker at once,
# so it runs only after the daemon answers.
if [[ "$*" != "/start.sh" ]]; then
    start_docker || exit 1
    supervise_dockerd "$dockerd_pid" &
    exec "$@"
fi

# The image's /start.sh brings up sshd and Jupyter, which do not need Docker, so
# it runs beside the daemon's start. A daemon that never comes up ends the pod,
# as it did when the daemon was started first: a DinD pod without Docker must
# not stay rented.
"$@" &
start_sh_pid=$!
if ! start_docker; then
    echo "Nested Docker is not available; stopping the pod." >&2
    kill "$start_sh_pid" 2>/dev/null || true
    exit 1
fi
supervise_dockerd "$dockerd_pid" &
wait "$start_sh_pid"
