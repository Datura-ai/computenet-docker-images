#!/bin/sh
# Runs inside the image on a GPU host (E2E_GPU=1): the baked miner runs, the scripts parse, the sidecar parses.
set -e
if [ -x /opt/krig/krig-miner ]; then
    # arm64: KRig, loaded beside its own libraries as Kryptex's launcher does
    LD_LIBRARY_PATH=/opt/krig /opt/krig/krig-miner --version
    miner="krig-miner"
else
    peakminer --version | grep -q "peakminer ${PEARL_MINER_BAKED_VERSION}"
    miner="peakminer ${PEARL_MINER_BAKED_VERSION}"
fi
bash -n /usr/local/bin/entrypoint.sh
bash -n /usr/local/bin/update_miner.sh
python3 -c "import ast; ast.parse(open('/usr/local/bin/metrics_sidecar.py').read())"
echo "pearl-miner smoke: ${miner}, scripts parse"
