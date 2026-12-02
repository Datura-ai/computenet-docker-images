#!/usr/bin/env bash
# pytorch-entrypoint.sh with ENABLE_DIND=true, run against stubbed containerd, dockerd, curl, docker and
# nvidia-setup.sh (no docker, no root). Checks:
#   - an overridden CMD (a renter's startup command) runs only after dockerd answers, and not at all when
#     dockerd or the NVIDIA setup fails;
#   - the default /start.sh starts before dockerd answers (sshd does not wait for Docker), and the pod ends
#     when dockerd or the NVIDIA setup fails;
#   - the wait for dockerd ends after its deadline when dockerd accepts but never answers (cut from 30 s to 3 s);
#   - a containerd that exits is started again, whatever its exit code;
#   - a dockerd that exits after it answered is started again, with no --containerd flag (the address is in
#     daemon.json, so a dockerd started by hand uses the same containerd, DAH-6895), also when dockerd.log
#     cannot be written; a dockerd restarted by hand gets no second dockerd beside it.
#   - daemon.json turns on live-restore, so a restarted dockerd keeps the nested containers.
#
# Usage: templates/pytorch/tests/test-entrypoint.sh
#        ENTRYPOINT=<file> templates/pytorch/tests/test-entrypoint.sh   (another revision of the entrypoint)
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
entrypoint="${ENTRYPOINT:-$here/../pytorch-entrypoint.sh}"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# Stubs read the case's dir from CASE_DIR; every stub that stays up records its PID there for the cleanup.
mkdir -p "$work/bin"
# STUB_CONTAINERD=exit-once:<code>: the first run exits with <code> (137 = killed, 0 = stopped by SIGTERM),
# the next one stays up.
cat > "$work/bin/containerd" <<'STUB'
#!/usr/bin/env bash
if [[ "${STUB_CONTAINERD:-}" = exit-once:* ]] && [ ! -e "$CASE_DIR/containerd-exited" ]; then
  touch "$CASE_DIR/containerd-exited"; exit "${STUB_CONTAINERD#exit-once:}"
fi
[ -e "$CASE_DIR/containerd-exited" ] && touch "$CASE_DIR/containerd-restarted"
echo $$ >> "$CASE_DIR/pids"; exec sleep 30
STUB
# STUB_DOCKERD: ready:<seconds> answers after a delay; fail exits at once, like dockerd with a broken daemon.json;
# dies-once answers, then exits (a full /var/lib/docker), and the next run stays up.
# A direct #!/bin/bash, not env: the kernel then names the process dockerd (the supervisor checks the name).
cat > "$work/bin/dockerd" <<'STUB'
#!/bin/bash
case "$*" in *--containerd*) echo "flag given: the address belongs in daemon.json" >&2; exit 1 ;; esac
case "$STUB_DOCKERD" in
  fail) echo "failed to start daemon: invalid daemon.json" >&2; exit 1 ;;
  dies-once)
    if [ ! -e "$CASE_DIR/dockerd-died" ]; then
      touch "$CASE_DIR/docker-ready"; sleep 0.5; rm "$CASE_DIR/docker-ready"; touch "$CASE_DIR/dockerd-died"; exit 1
    fi
    touch "$CASE_DIR/dockerd-restarted" "$CASE_DIR/docker-ready"; echo $$ >> "$CASE_DIR/pids"; exec sleep 30 ;;
  ready:*) echo $$ >> "$CASE_DIR/pids"; sleep "${STUB_DOCKERD#ready:}"; touch "$CASE_DIR/docker-ready"; exec sleep 30 ;;
  # dies-once on a full disk: dockerd.log cannot be written for 3 s after it dies.
  dies-log-full)
    if [ ! -e "$CASE_DIR/dockerd-died" ]; then
      touch "$CASE_DIR/docker-ready"; sleep 0.5; chmod 444 "$CASE_DIR/var/log/dockerd.log"
      (sleep 3; chmod 644 "$CASE_DIR/var/log/dockerd.log") &
      rm "$CASE_DIR/docker-ready"; touch "$CASE_DIR/dockerd-died"; exit 1
    fi
    touch "$CASE_DIR/dockerd-restarted" "$CASE_DIR/docker-ready"; echo $$ >> "$CASE_DIR/pids"; exec sleep 30 ;;
  # dies-once and leaves a pidfile whose PID now belongs to another live process.
  dies-pid-reused)
    if [ ! -e "$CASE_DIR/dockerd-died" ]; then
      touch "$CASE_DIR/docker-ready"; sleep 0.5; sleep 30 & echo $! | tee -a "$CASE_DIR/pids" > "$CASE_DIR/var/run/docker.pid"
      rm "$CASE_DIR/docker-ready"; touch "$CASE_DIR/dockerd-died"; exit 1
    fi
    touch "$CASE_DIR/dockerd-restarted" "$CASE_DIR/docker-ready"; echo $$ >> "$CASE_DIR/pids"; exec sleep 30 ;;
  # `service docker restart` by hand: the first dockerd stops and a new one, not started by the entrypoint,
  # writes the pidfile and takes the socket. Any later start by the entrypoint is a second dockerd.
  handover)
    # no exec: the process stays named dockerd
    if [ -n "${STUB_MANUAL:-}" ]; then
      echo $$ > "$CASE_DIR/var/run/docker.pid"; echo $$ >> "$CASE_DIR/pids"; sleep 30 & echo $! >> "$CASE_DIR/pids"; wait
    fi
    if [ -e "$CASE_DIR/dockerd-handed-over" ]; then touch "$CASE_DIR/second-dockerd"; echo $$ >> "$CASE_DIR/pids"; exec sleep 30; fi
    echo $$ > "$CASE_DIR/var/run/docker.pid"; touch "$CASE_DIR/docker-ready"; sleep 0.5
    # the new dockerd does not answer, so the supervisor must find it through the pidfile
    rm "$CASE_DIR/docker-ready"; touch "$CASE_DIR/dockerd-handed-over"; STUB_MANUAL=1 "$0" </dev/null >/dev/null 2>&1 & exit 0 ;;
esac
STUB
# STUB_CURL=hang: the socket accepts and never answers, so curl waits out its --max-time 1 (exit 28).
cat > "$work/bin/curl" <<'STUB'
#!/usr/bin/env bash
[ "${STUB_CURL:-}" = hang ] && { sleep 1; exit 28; }
[ -e "$CASE_DIR/docker-ready" ]
STUB
cat > "$work/bin/docker" <<'STUB'
#!/usr/bin/env bash
[ -e "$CASE_DIR/docker-ready" ] || { echo "Cannot connect to the Docker daemon" >&2; exit 1; }
STUB
cat > "$work/nvidia-setup.sh" <<'STUB'
#!/usr/bin/env bash
exit "${STUB_NVIDIA_EXIT:-0}"
STUB
# The default CMD: notes whether Docker answered before it started, then stays up like /start.sh.
cat > "$work/start.sh" <<'STUB'
#!/usr/bin/env bash
if [ -e "$CASE_DIR/docker-ready" ]; then touch "$CASE_DIR/start-after-docker"; else touch "$CASE_DIR/start-before-docker"; fi
echo $$ >> "$CASE_DIR/pids"; exec sleep 30
STUB
chmod +x "$work"/bin/* "$work/nvidia-setup.sh" "$work/start.sh"
# macOS checks a new executable on its first run (~0.4 s); take that hit here, not inside the timed cases.
CASE_DIR="$work" "$work/bin/curl"; CASE_DIR="$work" "$work/nvidia-setup.sh"

fail=0
pass() { echo "ok: $1"; }
flunk() { echo "FAIL: $1" >&2; fail=1; }

# run_entrypoint <seconds> <cmd…>: the entrypoint's exit status, or 124 when it still runs after <seconds>.
# Each run gets a fresh $dir, so a process left by one case cannot write into the next one's files.
# "@/x" in the command means "$dir/x"; the entrypoint's /var, /nvidia-setup.sh and /start.sh are moved
# under $dir and $work, and the 30 s deadline for dockerd is cut to 3 s.
run_entrypoint() {
  local limit=$1 arg args=() tick rc=124; shift
  dir="$(mktemp -d "$work/case.XXXX")"
  mkdir -p "$dir/var/log"
  sed -e "s#/var/#$dir/var/#g" -e "s#/nvidia-setup.sh#$work/nvidia-setup.sh#g" -e "s#/start.sh#$work/start.sh#g" \
    -e "s#SECONDS + 30#SECONDS + 3#" \
    "$entrypoint" > "$dir/entrypoint.sh"
  for arg in "$@"; do args+=("${arg/#@/$dir}"); done
  CASE_DIR="$dir" ENABLE_DIND=true PATH="$work/bin:$PATH" bash "$dir/entrypoint.sh" "${args[@]}" > "$dir/out.log" 2>&1 &
  local pid=$!
  for ((tick = 0; tick < limit * 10; tick++)); do
    kill -0 "$pid" 2>/dev/null || { wait "$pid"; rc=$?; break; }
    sleep 0.1
  done
  [ $rc -eq 124 ] && { kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; }
  # the entrypoint's background jobs (their command lines hold $dir) and the stubs' sleeps
  pkill -f "$dir/" 2>/dev/null
  [ -f "$dir/pids" ] && xargs kill 2>/dev/null < "$dir/pids"
  return $rc
}

# 1. Renter command `docker info`, dockerd answers after 300 ms → the command sees a ready daemon.
STUB_DOCKERD=ready:0.3 run_entrypoint 5 docker info; rc=$?
if [ $rc -eq 0 ]; then pass "an overridden CMD runs after dockerd answers"
else flunk "overridden CMD 'docker info' exited $rc: $(tail -n 1 "$dir/out.log")"; fi

# 2. dockerd fails → the renter command does not run, the container exits non-zero.
STUB_DOCKERD=fail run_entrypoint 5 touch @/cmd-ran; rc=$?
if [ $rc -ne 0 ] && [ $rc -ne 124 ] && [ ! -e "$dir/cmd-ran" ]; then pass "a failed dockerd stops an overridden CMD"
else flunk "failed dockerd: exit $rc, command ran: $([ -e "$dir/cmd-ran" ] && echo yes || echo no)"; fi

# 3. NVIDIA setup fails → the renter command does not run, the container exits non-zero.
STUB_NVIDIA_EXIT=1 STUB_DOCKERD=ready:0 run_entrypoint 5 touch @/cmd-ran; rc=$?
if [ $rc -ne 0 ] && [ $rc -ne 124 ] && [ ! -e "$dir/cmd-ran" ]; then pass "a failed NVIDIA setup stops an overridden CMD"
else flunk "failed NVIDIA setup: exit $rc, command ran: $([ -e "$dir/cmd-ran" ] && echo yes || echo no)"; fi

# 4. Default /start.sh, dockerd answers after 1 s → /start.sh starts first and the pod stays up.
STUB_DOCKERD=ready:1 run_entrypoint 3 "$work/start.sh"; rc=$?
if [ $rc -eq 124 ] && [ -e "$dir/start-before-docker" ]; then pass "/start.sh starts before dockerd answers and the pod stays up"
else flunk "default CMD: exit $rc (124 = still up), started before docker: $([ -e "$dir/start-before-docker" ] && echo yes || echo no)"; fi

# 5. Default /start.sh, dockerd fails → the pod ends non-zero.
STUB_DOCKERD=fail run_entrypoint 5 "$work/start.sh"; rc=$?
if [ $rc -ne 0 ] && [ $rc -ne 124 ]; then pass "a failed dockerd ends a /start.sh pod"
else flunk "default CMD with failed dockerd: exit $rc (124 = pod still up)"; fi

# 6. Default /start.sh, NVIDIA setup fails → the pod ends non-zero.
STUB_NVIDIA_EXIT=1 STUB_DOCKERD=ready:0 run_entrypoint 5 "$work/start.sh"; rc=$?
if [ $rc -ne 0 ] && [ $rc -ne 124 ]; then pass "a failed NVIDIA setup ends a /start.sh pod"
else flunk "default CMD with failed NVIDIA setup: exit $rc (124 = pod still up)"; fi

# 7. containerd dies once → it is started again, the pod stays up.
STUB_CONTAINERD=exit-once:137 STUB_DOCKERD=ready:0 run_entrypoint 3 "$work/start.sh"; rc=$?
if [ $rc -eq 124 ] && [ -e "$dir/containerd-restarted" ]; then pass "a crashed containerd is restarted"
else flunk "crashed containerd: exit $rc (124 = still up), restarted: $([ -e "$dir/containerd-restarted" ] && echo yes || echo no)"; fi

# 8. dockerd is alive and its socket accepts but never answers → the wait ends at the deadline (3 s here),
#    the renter command does not run, the container exits non-zero.
STUB_CURL=hang STUB_DOCKERD=ready:60 run_entrypoint 6 touch @/cmd-ran; rc=$?
if [ $rc -ne 0 ] && [ $rc -ne 124 ] && [ ! -e "$dir/cmd-ran" ]; then pass "a dockerd that never answers is given up at the deadline"
else flunk "dockerd that never answers: exit $rc (124 = still waiting), command ran: $([ -e "$dir/cmd-ran" ] && echo yes || echo no)"; fi

# 9. containerd exits 0 once (a SIGTERM) → it is started again, the pod stays up.
STUB_CONTAINERD=exit-once:0 STUB_DOCKERD=ready:0 run_entrypoint 3 "$work/start.sh"; rc=$?
if [ $rc -eq 124 ] && [ -e "$dir/containerd-restarted" ]; then pass "a containerd that exits 0 is restarted"
else flunk "containerd exited 0: exit $rc (124 = still up), restarted: $([ -e "$dir/containerd-restarted" ] && echo yes || echo no)"; fi

# 10. dockerd answers, then dies (a full /var/lib/docker) → it is started again, the pod stays up; also with an
#     overridden CMD, which the entrypoint execs.
#     The overridden-CMD run needs /proc: without it, a dockerd zombie that sleep never reaps looks alive.
for cmd in "$work/start.sh" "sleep 30"; do
  [ "$cmd" = "sleep 30" ] && [ ! -d /proc ] && { echo "skip: dockerd restart under an overridden CMD (no /proc)"; continue; }
  STUB_DOCKERD=dies-once run_entrypoint 5 $cmd; rc=$?
  if [ $rc -eq 124 ] && [ -e "$dir/dockerd-restarted" ]; then pass "a dockerd that dies after it answered is restarted ($cmd)"
  else flunk "dockerd died after it answered ($cmd): exit $rc (124 = still up), restarted: $([ -e "$dir/dockerd-restarted" ] && echo yes || echo no)"; fi
done

# 12. dockerd.log cannot be written when dockerd dies (a full disk) → the supervisor still starts dockerd again.
STUB_DOCKERD=dies-log-full run_entrypoint 9 "$work/start.sh"; rc=$?
if [ $rc -eq 124 ] && [ -e "$dir/dockerd-restarted" ]; then pass "a dockerd that dies on a full disk is restarted"
else flunk "dockerd died on a full disk: exit $rc (124 = still up), restarted: $([ -e "$dir/dockerd-restarted" ] && echo yes || echo no)"; fi

# 13. dockerd restarted by hand → the entrypoint watches the new one and starts no second dockerd; its pidfile stays.
#     Needs /proc: the supervisor reads the pidfile owner's name there.
if [ ! -d /proc ]; then echo "skip: dockerd restarted by hand (no /proc)"
else
STUB_DOCKERD=handover run_entrypoint 5 "$work/start.sh"; rc=$?
if [ $rc -eq 124 ] && [ ! -e "$dir/second-dockerd" ] && [ -s "$dir/var/run/docker.pid" ]; then pass "a dockerd restarted by hand gets no second dockerd"
else flunk "dockerd restarted by hand: exit $rc (124 = still up), second dockerd: $([ -e "$dir/second-dockerd" ] && echo yes || echo no), pidfile: $([ -s "$dir/var/run/docker.pid" ] && echo kept || echo deleted)"; fi
fi

# 14. dockerd dies and its pidfile names a PID that another process got since → dockerd is started again.
STUB_DOCKERD=dies-pid-reused run_entrypoint 5 "$work/start.sh"; rc=$?
if [ $rc -eq 124 ] && [ -e "$dir/dockerd-restarted" ]; then pass "a stale pidfile with a reused PID does not stop the restart"
else flunk "stale pidfile with a reused PID: exit $rc (124 = still up), restarted: $([ -e "$dir/dockerd-restarted" ] && echo yes || echo no)"; fi

# 11. daemon.json names the containerd the entrypoint runs (no second containerd from a hand-started dockerd).
if python3 -c 'import json,sys; sys.exit(json.load(open(sys.argv[1])).get("containerd") != "/var/run/docker/containerd/containerd.sock")' "$here/../daemon.json"; then
  pass "daemon.json points dockerd at the entrypoint's containerd"
else flunk "daemon.json has no containerd address of the entrypoint's containerd"; fi

# 15. daemon.json turns on live-restore, so a restarted dockerd keeps the nested containers that outlived the old one.
if python3 -c 'import json,sys; sys.exit(json.load(open(sys.argv[1])).get("live-restore") is not True)' "$here/../daemon.json"; then
  pass "daemon.json turns on live-restore"
else flunk "daemon.json has no \"live-restore\": true"; fi

exit "$fail"
