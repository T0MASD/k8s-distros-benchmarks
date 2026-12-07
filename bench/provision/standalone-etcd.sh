# shellcheck shell=bash
# standalone-etcd.sh — etcd as its own process, for legs whose distro does not
# bring one (k3s, and Kairos in etcd mode), instead of k3s's embedded
# --cluster-init. Embedded etcd lives inside the k3s process, so its memory and
# disk I/O stop being comparable with every row where etcd stands alone
# (kubeadm's static pod, Talos's appliance, RKE2's and k0s's managed etcd).
#
# The binary is pinned and checksummed (ETCD_VERSION + ETCD_SHA256 in the lock),
# and the row carries proof: the datastore probe sees the separate binary and
# labels it plain "etcd", where a lone 2379 listener would read "etcd (embedded)".
#
# Loopback only, TLS on both sides like kubeadm's — plaintext would make this
# the one row not paying for crypto:
#   /var/lib/bench-etcd/{bin,data,tls}   +   /etc/systemd/system/bench-etcd.service
# The host downloads the tarball and generates the certs: Hadron ships no openssl.
#
# Commands use sudo throughout: a no-op on Ubuntu (vm_run already elevates),
# required on Kairos — one command shape for both.

ETCD_DIR=/var/lib/bench-etcd

etcd_sign_cert() { # tls-dir name CN extensions — a key + cert signed by the leg's CA
  local tls="$1" name="$2"
  printf '%s\n' "$4" | tr ';' '\n' > "$tls/$name.ext"
  openssl req -newkey rsa:2048 -nodes -keyout "$tls/$name.key" \
    -out "$tls/$name.csr" -subj "/CN=$3" >/dev/null 2>&1
  openssl x509 -req -in "$tls/$name.csr" -CA "$tls/ca.crt" -CAkey "$tls/ca.key" \
    -CAcreateserial -days 3650 -sha256 -extfile "$tls/$name.ext" \
    -out "$tls/$name.crt" >/dev/null 2>&1
}

etcd_healthy() { # distro
  vm_run "$1" "sudo $ETCD_DIR/bin/etcdctl --endpoints=https://127.0.0.1:2379 \\
    --cacert=$ETCD_DIR/tls/ca.crt --cert=$ETCD_DIR/tls/client.crt \\
    --key=$ETCD_DIR/tls/client.key endpoint health --dial-timeout=2s --command-timeout=3s" \
    >/dev/null 2>&1
}

etcd_standalone_install() { # distro
  local d="$1" ver url sha work tls tarball f v
  ver="$(lock_get ETCD_VERSION)"; url="$(lock_get ETCD_BINARY_URL)"
  sha="$(lock_get ETCD_SHA256)"
  [ -n "$ver" ] && [ -n "$url" ] \
    || die "$d: ETCD_VERSION/ETCD_BINARY_URL unresolved — make versions-refresh"
  work="$(state_dir "$d")/etcd"; tls="$work/tls"; mkdir -p "$tls"
  tarball="$work/$(basename "$url")"

  if [ ! -s "$tarball" ]; then
    log "$d: fetching etcd $ver"
    curl -fL --retry 3 --max-time 900 -o "$tarball.part" "$url" \
      || die "$d: etcd download failed ($url)"
    mv "$tarball.part" "$tarball"
  fi
  if [ -n "$sha" ]; then
    printf '%s  %s\n' "$sha" "$tarball" | sha256sum -c - >/dev/null 2>&1 \
      || die "$d: etcd tarball does not match the lock's ETCD_SHA256 — refusing to run it"
  else
    warn "$d: no ETCD_SHA256 in the lock — trusting HTTPS for the etcd tarball; run make versions-refresh"
  fi

  # Certs, once per leg. The CA is 10-year: this cluster's only face is 127.0.0.1.
  if [ ! -s "$tls/ca.crt" ]; then
    openssl req -x509 -newkey rsa:2048 -sha256 -nodes -days 3650 \
      -keyout "$tls/ca.key" -out "$tls/ca.crt" \
      -subj "/CN=bench-etcd-ca" \
      -addext "basicConstraints=critical,CA:TRUE" \
      -addext "keyUsage=critical,keyCertSign" >/dev/null 2>&1 \
      || die "$d: could not create the etcd CA"
    etcd_sign_cert "$tls" server localhost "subjectAltName=DNS:localhost,IP:127.0.0.1;extendedKeyUsage=serverAuth" \
      || die "$d: could not sign the etcd server cert"
    etcd_sign_cert "$tls" client bench-client "extendedKeyUsage=clientAuth" \
      || die "$d: could not sign the etcd client cert"
  fi

  vm_run "$d" "sudo mkdir -p $ETCD_DIR/bin $ETCD_DIR/tls && sudo chmod 700 $ETCD_DIR" \
    || die "$d: cannot create $ETCD_DIR"
  vm_scp "$d" "$tarball" /tmp/bench-etcd.tar.gz
  vm_run "$d" "set -e
    sudo tar -xzf /tmp/bench-etcd.tar.gz -C /tmp
    sudo mv /tmp/etcd-*/etcd /tmp/etcd-*/etcdctl $ETCD_DIR/bin/
    sudo rm -rf /tmp/etcd-* /tmp/bench-etcd.tar.gz
  " || die "$d: could not unpack etcd into $ETCD_DIR"
  for f in ca.crt server.crt server.key client.crt client.key; do
    vm_scp "$d" "$tls/$f" "/tmp/$f" || die "$d: could not copy etcd cert $f"
  done
  # Explicit file names, never a glob: $ETCD_DIR is mode 700 root, and on Hadron
  # the unprivileged ssh shell cannot traverse it to expand $ETCD_DIR/tls/*.key.
  vm_run "$d" "set -e
    sudo cp /tmp/ca.crt /tmp/server.crt /tmp/client.crt $ETCD_DIR/tls/
    sudo cp /tmp/server.key /tmp/client.key $ETCD_DIR/tls/
    sudo chmod 600 $ETCD_DIR/tls/server.key $ETCD_DIR/tls/client.key
    sudo chmod 644 $ETCD_DIR/tls/ca.crt $ETCD_DIR/tls/server.crt $ETCD_DIR/tls/client.crt
    rm -f /tmp/ca.crt /tmp/server.crt /tmp/server.key /tmp/client.crt /tmp/client.key
  " || die "$d: could not install the etcd certs"

  cat > "$work/bench-etcd.service" <<UNIT
[Unit]
Description=standalone etcd (k8s-distros-benchmarks)
Documentation=https://etcd.io/docs/
After=network.target

[Service]
# Type=exec, not notify: whether the release binary carries sd_notify is a
# build-tag detail. Readiness is checked by asking etcd itself over its own TLS.
Type=exec
ExecStart=$ETCD_DIR/bin/etcd \\
  --name=bench \\
  --data-dir=$ETCD_DIR/data \\
  --initial-advertise-peer-urls=https://127.0.0.1:2380 \\
  --listen-peer-urls=https://127.0.0.1:2380 \\
  --advertise-client-urls=https://127.0.0.1:2379 \\
  --listen-client-urls=https://127.0.0.1:2379 \\
  --initial-cluster=bench=https://127.0.0.1:2380 \\
  --initial-cluster-state=new \\
  --cert-file=$ETCD_DIR/tls/server.crt \\
  --key-file=$ETCD_DIR/tls/server.key \\
  --trusted-ca-file=$ETCD_DIR/tls/ca.crt \\
  --client-cert-auth=true \\
  --peer-cert-file=$ETCD_DIR/tls/server.crt \\
  --peer-key-file=$ETCD_DIR/tls/server.key \\
  --peer-trusted-ca-file=$ETCD_DIR/tls/ca.crt \\
  --peer-client-cert-auth=true
Restart=on-failure
RestartSec=2

[Install]
WantedBy=multi-user.target
UNIT
  vm_scp "$d" "$work/bench-etcd.service" /tmp/bench-etcd.service
  vm_run "$d" "set -e
    sudo install -m 0644 /tmp/bench-etcd.service /etc/systemd/system/bench-etcd.service
    rm -f /tmp/bench-etcd.service
    sudo systemctl daemon-reload
    sudo systemctl enable --now bench-etcd
  " || die "$d: bench-etcd.service would not start"

  if ! wait_until 120 2 etcd_healthy "$d"; then
    vm_run "$d" "sudo journalctl -u bench-etcd --no-pager -n 25 2>/dev/null || true" >&2 || true
    die "$d: standalone etcd never became healthy — bench/vm.sh logs $d has the console"
  fi

  v="$(vm_run "$d" "sudo $ETCD_DIR/bin/etcd --version" 2>/dev/null \
      | sed -n 's/^etcd Version: //p' | head -1)"
  record_meta "$d" "$(jq -n --arg v "v${v#v}" --arg b "$ETCD_DIR/bin/etcd" \
      '{etcd_version:$v, etcd_mode:"standalone", etcd_binary:$b,
        etcd_unit:"bench-etcd.service"}')"
  log "$d: standalone etcd ${v:-?} healthy on loopback TLS ($ETCD_DIR)"
}

# k3s_use_standalone_etcd distro — point a k3s that has never started at the
# standalone etcd. k3s picks its datastore when the cluster is created and never
# revisits it, so the config must be in place, and no SQLite database may exist,
# before the first start.
k3s_use_standalone_etcd() {
  local d="$1" cfg; cfg="$(state_dir "$d")/k3s-etcd.yaml"
  cat > "$cfg" <<YAML
datastore-endpoint: https://127.0.0.1:2379
datastore-cafile: $ETCD_DIR/tls/ca.crt
datastore-certfile: $ETCD_DIR/tls/client.crt
datastore-keyfile: $ETCD_DIR/tls/client.key
YAML
  vm_scp "$d" "$cfg" /tmp/k3s-etcd.yaml \
    || die "$d: could not copy the k3s datastore config in"
  vm_run "$d" "sudo install -d /etc/rancher/k3s \
    && sudo install -m 0644 /tmp/k3s-etcd.yaml /etc/rancher/k3s/config.yaml" \
    || die "$d: could not install /etc/rancher/k3s/config.yaml"
  if vm_run "$d" "sudo test -e /var/lib/rancher/k3s/server/db/state.db" 2>/dev/null; then
    die "$d: k3s already has a SQLite database — a cluster created on SQLite cannot move to etcd; bench/vm.sh reset $d and re-run"
  fi
}

# etcd_standalone_gate distro sqlite_db_path — called once the cluster is Ready.
# If the datastore endpoint was ignored there is a SQLite file on disk; dying
# here saves a 60-minute idle window on a machine the table would mislabel.
etcd_standalone_gate() {
  local d="$1" db="$2"
  if vm_run "$d" "sudo test -e $db" 2>/dev/null; then
    die "$d: $db exists although a standalone etcd was configured — the cluster came up on SQLite anyway; the datastore endpoint was ignored. bench/vm.sh logs $d has this leg's console"
  fi
}

# k0s_use_etcd distro — k0s runs and manages its own etcd when storage.type says
# so. Like k3s it decides once, when `k0s install controller` creates the
# cluster, so the validated config has to be in place before that.
k0s_use_etcd() {
  local d="$1" cfg; cfg="$(state_dir "$d")/k0s-etcd.yaml"
  cat > "$cfg" <<'YAML'
apiVersion: kube.k0sproject.io/v1beta1
kind: ClusterConfig
metadata:
  name: k0s
spec:
  storage:
    type: etcd
YAML
  vm_scp "$d" "$cfg" /tmp/k0s-etcd.yaml
  # --config is a flag: `k0s config validate FILE` fails with "unknown command"
  vm_run "$d" "sudo install -d /etc/k0s \
    && sudo install -m 0644 /tmp/k0s-etcd.yaml /etc/k0s/k0s.yaml \
    && sudo k0s config validate --config /etc/k0s/k0s.yaml" \
    || die "$d: /etc/k0s/k0s.yaml (storage.type=etcd) was rejected — not starting a cluster whose datastore we cannot trust"
  if vm_run "$d" "sudo test -e /var/lib/k0s/db/state.db" 2>/dev/null; then
    die "$d: k0s already has a SQLite database at /var/lib/k0s/db/state.db — reset the disk and re-run"
  fi
}
