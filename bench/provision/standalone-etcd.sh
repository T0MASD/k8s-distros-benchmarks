# shellcheck shell=bash
# standalone-etcd.sh — etcd as its own process, for legs whose distro does not
# bring one. The k3s and Kairos legs use this instead of k3s's embedded etcd
# (--cluster-init).
#
# The blog accepts "control plane and etcd—or embedded etcd—on each node", but
# embedded means the etcd threads live inside the k3s process: where its memory
# goes, what its disk I/O accounts to, and "what does this node actually run"
# all stop being comparable with every row that runs etcd separately, and the
# k3s row ends up crediting k3s for threads the other rows attribute to etcd.
# Owner's ruling (2026-12-05): every row here runs etcd as its own process —
# kubeadm (static pod), Talos (appliance service) and RKE2/k0s (distro-managed)
# already did, and this is the k3s-shaped version of the same thing.
#
# It is not a wild card: the binary version is pinned in the lock (ETCD_VERSION,
# pinned for the same reason the observers are — a datastore that moves between
# legs changes what is measured), the tarball is checked against ETCD_SHA256,
# and the row carries the proof rather than a claim: the probe sees a second
# binary (ETCD_PROC/ETCD_BIN) so the datastore label reads plain "etcd", while
# an embedded one shows as a lone 2379 listener and reads "etcd (embedded)" —
# and --require-datastore then refuses to publish the table. If k3s comes up on
# embedded or SQLite anyway, the legs' own guards die rather than collecting.
#
# One directory, one unit, loopback only, TLS on both sides like kubeadm's —
# plaintext would make this the one row not paying for crypto its table-mates pay:
#   /var/lib/bench-etcd/bin/{etcd,etcdctl}      from the locked tarball
#   /var/lib/bench-etcd/data                    single member, "bench"
#   /var/lib/bench-etcd/tls/                    host-generated CA, server, client
#   /etc/systemd/system/bench-etcd.service
# Guests never fetch anything for this: the host downloads and checksums the
# tarball and generates the certs, because this harness's distro legs include a
# minimal OS (Hadron) that ships no openssl to generate them with.

ETCD_DIR=/var/lib/bench-etcd

etcd_standalone_install() { # distro
  local d="$1" ver url sha work tarball ok=0 i v
  ver="$(lock_get ETCD_VERSION)"; url="$(lock_get ETCD_BINARY_URL)"
  sha="$(lock_get ETCD_SHA256)"
  [ -n "$ver" ] && [ -n "$url" ] \
    || die "$d: ETCD_VERSION/ETCD_BINARY_URL unresolved — make versions-refresh"
  work="$(state_dir "$d")/etcd"; mkdir -p "$work/tls"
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

  # Certs, once per leg (a re-run reuses them; the disk is fresh each time
  # anyway). The CA is 10-year: this cluster's only face is 127.0.0.1.
  if [ ! -s "$work/tls/ca.crt" ]; then
    openssl req -x509 -newkey rsa:2048 -sha256 -nodes -days 3650 \
      -keyout "$work/tls/ca.key" -out "$work/tls/ca.crt" \
      -subj "/CN=bench-etcd-ca" \
      -addext "basicConstraints=critical,CA:TRUE" \
      -addext "keyUsage=critical,keyCertSign" >/dev/null 2>&1 \
      || die "$d: could not create the etcd CA"
    printf '%s\n' "subjectAltName=DNS:localhost,IP:127.0.0.1" \
      "extendedKeyUsage=serverAuth" > "$work/tls/server.ext"
    printf '%s\n' "extendedKeyUsage=clientAuth" > "$work/tls/client.ext"
    openssl req -newkey rsa:2048 -nodes -keyout "$work/tls/server.key" \
      -out "$work/tls/server.csr" -subj "/CN=localhost" >/dev/null 2>&1
    openssl x509 -req -in "$work/tls/server.csr" -CA "$work/tls/ca.crt" \
      -CAkey "$work/tls/ca.key" -CAcreateserial -days 3650 -sha256 \
      -extfile "$work/tls/server.ext" -out "$work/tls/server.crt" >/dev/null 2>&1 \
      || die "$d: could not sign the etcd server cert"
    openssl req -newkey rsa:2048 -nodes -keyout "$work/tls/client.key" \
      -out "$work/tls/client.csr" -subj "/CN=bench-client" >/dev/null 2>&1
    openssl x509 -req -in "$work/tls/client.csr" -CA "$work/tls/ca.crt" \
      -CAkey "$work/tls/ca.key" -CAcreateserial -days 3650 -sha256 \
      -extfile "$work/tls/client.ext" -out "$work/tls/client.crt" >/dev/null 2>&1 \
      || die "$d: could not sign the etcd client cert"
  fi

  # sudo everywhere: vm_run already elevates on Ubuntu and sudo is a no-op
  # there, and Kairos' admin user needs it — one command shape for both.
  vm_run "$d" "sudo mkdir -p $ETCD_DIR/bin $ETCD_DIR/tls && sudo chmod 700 $ETCD_DIR" \
    || die "$d: cannot create $ETCD_DIR"
  vm_scp "$d" "$tarball" /tmp/bench-etcd.tar.gz
  vm_run "$d" "set -e
    sudo tar -xzf /tmp/bench-etcd.tar.gz -C /tmp
    sudo mv /tmp/etcd-*/etcd /tmp/etcd-*/etcdctl $ETCD_DIR/bin/
    sudo rm -rf /tmp/etcd-* /tmp/bench-etcd.tar.gz
  " || die "$d: could not unpack etcd into $ETCD_DIR"
  for f in ca.crt server.crt server.key client.crt client.key; do
    vm_scp "$d" "$work/tls/$f" "/tmp/$f" || die "$d: could not copy etcd cert $f"
  done
  # Explicit file names, never a glob: $ETCD_DIR is mode 700 root (line above),
  # and on Hadron the ssh login shell is unprivileged — vm_run only elevates on
  # Ubuntu — so the shell cannot traverse the directory to expand $ETCD_DIR/tls/*.key.
  # The glob silently matches nothing, the literal reaches chmod, and the Kairos leg
  # dies with "cannot access .../*.key" while the identical Ubuntu leg sails through.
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
# build-tag detail we refuse to depend on. Readiness is answered below by
# asking etcd itself, over its own TLS, which proves more than systemd ever could.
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

  for i in $(seq 1 60); do
    if vm_run "$d" "sudo $ETCD_DIR/bin/etcdctl --endpoints=https://127.0.0.1:2379 \\
        --cacert=$ETCD_DIR/tls/ca.crt --cert=$ETCD_DIR/tls/client.crt \\
        --key=$ETCD_DIR/tls/client.key endpoint health --dial-timeout=2s --command-timeout=3s" \
        >/dev/null 2>&1; then ok=1; break; fi
    sleep 2
  done
  if [ "$ok" != 1 ]; then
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

# The distro legs call this after their cluster is Ready: a config file that was
# ignored, or an image that starts its bundled k3s early, would leave SQLite on
# disk while everything above still "worked". The row's probe would catch it at
# label time; dying here catches it before a 60-minute idle window is spent on a
# machine that is not the one the table claims.
etcd_standalone_gate() { # distro sqlite_db_path
  local d="$1" db="$2"
  if vm_run "$d" "sudo test -e $db" 2>/dev/null; then
    die "$d: $db exists although a standalone etcd was configured — the cluster came up on SQLite anyway; the datastore endpoint was ignored. bench/vm.sh logs $d has this leg's console"
  fi
}
