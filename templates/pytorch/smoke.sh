#!/bin/sh
# Run by scripts/build-smoke.sh inside the booted container. A DinD image is booted there with --privileged, so its
# nested dockerd must answer: pytorch-entrypoint.sh starts it beside /start.sh rather than before it.
set -e
# start.sh starts Jupyter because smoke.env sets JUPYTER_PASSWORD; /api answers without the token, /api/kernels needs it.
jupyter_answers() { python3 -c 'import urllib.request; urllib.request.urlopen("http://127.0.0.1:8888/api", timeout=1)' 2>/dev/null; }
for _ in $(seq 1 60); do jupyter_answers && break; sleep 0.5; done
jupyter_answers || { echo "Jupyter does not answer on port 8888"; exit 1; }
echo "Jupyter answers"
# Jupyter must open in the pod volume (smoke.env names a path that is neither /root nor /workspace): anywhere else is wiped on reboot.
python3 -c '
import os, re, urllib.request as u
expected_preferred_path = os.environ.get("LIUM_VOLUME_PATH", "/root").lstrip("/")
page = u.urlopen(u.Request("http://127.0.0.1:8888/lab", headers={"Authorization": "token " + os.environ["JUPYTER_PASSWORD"]}), timeout=30).read().decode()
assert re.search(r"\"preferredPath\": *\"%s\"" % re.escape(expected_preferred_path), page), (expected_preferred_path, re.findall(r"\"preferredPath\": *\"[^\"]*\"", page))
' || { echo "Jupyter does not open in the pod volume"; exit 1; }
[ "$(cat /etc/lium-volume-path)" = "${LIUM_VOLUME_PATH:-/root}" ] || { echo "/etc/lium-volume-path does not name the pod volume"; exit 1; }
echo "Jupyter and the login tip use the pod volume"
# /root is the renter's volume: Docker copies what the image keeps there into it, so the Dockerfile's cleanup must hold.
for leftover in /root/.cache /root/.launchpadlib /root/.wget-hsts /root/.local/share/jupyter/nbextensions /root/.jupyter/nbconfig; do
    [ ! -e "$leftover" ] || { echo "image leaves $leftover in /root"; exit 1; }
done
echo "/root holds no build leftovers"
/usr/sbin/sshd -T | grep -qx 'passwordauthentication no' || { echo "sshd asks for a password"; exit 1; }
echo "sshd takes keys only"
[ "$ENABLE_DIND" = true ] || exit 0
# The validator mounts the pod's volume over /root after `docker run`, when Jupyter may already be up; a kernel
# must still start. tmpfs stands in for the volume (mounting needs the --privileged a DinD image is booted with).
mount -t tmpfs smoke-root /root
python3 -c '
import json, os, urllib.request as u
auth = {"Authorization": "token " + os.environ["JUPYTER_PASSWORD"]}
kernel = json.load(u.urlopen(u.Request("http://127.0.0.1:8888/api/kernels", data=b"{}", headers=auth), timeout=30))
u.urlopen(u.Request("http://127.0.0.1:8888/api/kernels/" + kernel["id"], headers=auth, method="DELETE"), timeout=30)
' || { echo "Jupyter cannot start a kernel once a volume is mounted over /root"; exit 1; }
umount /root
echo "Jupyter starts kernels with a volume mounted over /root"
for _ in $(seq 1 60); do
    if docker info >/dev/null 2>&1; then
        echo "nested dockerd answers"
        # Without these rules an IPv6 network made inside the pod reaches the pod's other nested networks.
        ip6tables -S | grep -q DOCKER || { echo "nested dockerd wrote no IPv6 firewall rules"; exit 1; }
        echo "nested dockerd isolates IPv6 networks"
        exit 0
    fi
    sleep 0.5
done
docker info
