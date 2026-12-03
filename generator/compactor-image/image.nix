# Garage LMDB compactor image v2 — two tools, one image:
#
#   1. lmdb-compact-if-bloated — initContainer in the garage STS. Compacts the
#      LIVE database with mdb_copy -c into an emptyDir staging volume, verifies
#      logical contents via mdb_dump sha256 (ported from dotfiles
#      packages/lmdb-compact), then swaps. No snapshot dependency at all.
#   2. garage-compact-orchestrator — orchestrator Job (delete pod, wait Ready,
#      soak). The init container does all compaction work at pod (re)start.
#
# Runs as uid 1000 via the STS pod securityContext (runAsNonRoot/runAsUser/
# fsGroup all set by the chart) — same access level as garage itself. No root.
# fsGroup=1000 also auto-owns the emptyDir staging volume, so no chown step is
# needed (unlike the dotfiles host tool).
#
# Build:  nix-build generator/compactor-image
# Push:   REGISTRY BLOCKER (see clusters/mc.yaml) — resolve imagePullSecret or
#         local registry before enabling the init container.
{ pkgs ? import <nixpkgs> {} }:

let
  swap-script = pkgs.writeShellScriptBin "lmdb-compact-if-bloated" ''
    #!/usr/bin/env bash
    set -u
    # --- Tunables (env overridable) ---
    META_DIR="''${META_DIR:-/mnt/meta}"
    STAGING_DIR="''${STAGING_DIR:-/staging}"      # emptyDir: node ephemeral disk
    COMPACT_MIN_BYTES="''${COMPACT_MIN_BYTES:-42949672960}"  # 40GiB absolute gate
    COMPACT_FLOOR_BYTES="''${COMPACT_FLOOR_BYTES:-8589934592}" # 8GiB: never bother below this
    COMPACT_RATIO="''${COMPACT_RATIO:-2}"          # or 2x growth since last compaction (marker)
    DRY_RUN="''${DRY_RUN:-1}"                      # 1 = full pipeline except the final swap
    KEEP_BACKUP="''${KEEP_BACKUP:-0}"              # 1 = retain precompact backup (default: delete after verify)
    PEER_MIN="''${PEER_MIN:-2}"
    PEER_HEALTH_TIMEOUT="''${PEER_HEALTH_TIMEOUT:-4}"
    NS="$(cat /var/run/secrets/kubernetes.io/serviceaccount/namespace 2>/dev/null || echo garage)"
    HEADLESS_SVC="''${HEADLESS_SVC:-garage-headless.''${NS}.svc.cluster.local}"

    log() { echo "[lmdb-compact] $*"; }

    # ---- 1. Live DB layout (garage v2.6: db.lmdb/ dir with data.mdb) ----
    dbdir="$META_DIR/db.lmdb"
    live_file="$dbdir/data.mdb"
    marker="$dbdir/.compacted-size"
    if [ ! -f "$live_file" ]; then
      log "SKIP: no $live_file (first boot or unexpected layout)"
      exit 0
    fi
    live_size="$(stat -c %s "$live_file")" || { log "SKIP: stat failed on $live_file"; exit 0; }

    # clean stale partial swaps from any earlier crash
    rm -f "$dbdir/data.mdb.incoming" 2>/dev/null || true

    # ---- 2. Bloat gates (integer math). Compact if:
    #         live >= COMPACT_MIN_BYTES, OR
    #         a previous compaction marker exists and live grew >= RATIO x,
    #         provided live is above COMPACT_FLOOR_BYTES either way.
    do_compact=0
    if [ "$live_size" -ge "$COMPACT_MIN_BYTES" ]; then
      do_compact=1
      log "gate: absolute ($live_size >= $COMPACT_MIN_BYTES)"
    elif [ -f "$marker" ]; then
      prev="$(cat "$marker" 2>/dev/null || echo 0)"
      if ! [ "$prev" -gt 0 ] 2>/dev/null; then prev=0; fi
      if [ "$prev" -gt 0 ] && [ "$live_size" -ge $(( prev * COMPACT_RATIO )) ]; then
        do_compact=1
        log "gate: ratio (live=$live_size >= $prev x $COMPACT_RATIO)"
      fi
    fi
    if [ "$do_compact" = "1" ] && [ "$live_size" -lt "$COMPACT_FLOOR_BYTES" ]; then
      log "SKIP: below floor ($live_size < $COMPACT_FLOOR_BYTES)"
      exit 0
    fi
    if [ "$do_compact" != "1" ]; then
      log "SKIP: not bloated (live=''${live_size}B, min=$COMPACT_MIN_BYTES, marker=$(cat "$marker" 2>/dev/null || echo none))"
      exit 0
    fi

    # ---- 3. Peer readiness guard (never compact into a degraded cluster) ----
    # garage-headless DNS returns only Ready endpoints; self-exclusion is
    # automatic (we are in init, not Ready). <2 peers = mass-boot or split
    # state -> never proceed.
    peers="$(getent hosts "$HEADLESS_SVC" 2>/dev/null | awk '{print $1}' | sort -u)"
    n="$(printf '%s\n' "$peers" | grep -c . || true)"
    if [ "$n" -lt "$PEER_MIN" ]; then
      log "SKIP: only $n ready peer(s) (need $PEER_MIN) — mass-boot guard"
      exit 0
    fi
    for ip in $peers; do
      code="$(curl -s -o /dev/null -m "$PEER_HEALTH_TIMEOUT" -w '%{http_code}' "http://''${ip}:3903/health")"
      if [ "$code" != "200" ]; then
        log "SKIP: peer ''${ip} /health=''${code}"
        exit 0
      fi
    done
    log "gates pass: live=''${live_size}B, peers=$n healthy"

    # ---- 4. Compact the LIVE database into staging (mdb_copy -c) ----
    # NOTE: mdb_copy requires the destination dir to PRE-EXIST (it creates
    # data.mdb inside it; it never mkdirs the destination itself).
    rm -rf "$STAGING_DIR/db.lmdb.new" 2>/dev/null || true
    mkdir -p "$STAGING_DIR/db.lmdb.new"
    log "compacting live DB ($live_size bytes) into $STAGING_DIR ( mdb_copy -c; this reads the full LMDB )"
    if ! mdb_copy -c "$dbdir" "$STAGING_DIR/db.lmdb.new"; then
      log "FAIL: mdb_copy failed — original untouched, garage boots on existing DB"
      rm -rf "$STAGING_DIR/db.lmdb.new"
      exit 0   # fail-open
    fi
    staged_size="$(stat -c %s "$STAGING_DIR/db.lmdb.new/data.mdb" 2>/dev/null || echo 0)"
    if [ "$staged_size" = "0" ]; then
      log "FAIL: staged data.mdb missing/empty — original untouched"
      rm -rf "$STAGING_DIR/db.lmdb.new"
      exit 0
    fi
    freed_mb=$(( ( live_size - staged_size ) / 1024 / 1024 ))
    log "compacted: ''${live_size}B -> ''${staged_size}B (~''${freed_mb}MB reclaimable)"

    # ---- 5. Verify logical contents (mdb_dump sha256; strip env settings) ----
    # Ported from dotfiles packages/lmdb-compact. Slow on big DBs (one-time
    # cost on the 104GB pass; fast afterwards).
    log "verifying logical contents (mdb_dump hash — may take several minutes)"
    src_hash="$(mdb_dump -a "$dbdir" | sed -E '/^(mapsize|mapaddr|maxreaders)=/d' | sha256sum | cut -d' ' -f1)"
    cmp_hash="$(mdb_dump -a "$STAGING_DIR/db.lmdb.new" | sed -E '/^(mapsize|mapaddr|maxreaders)=/d' | sha256sum | cut -d' ' -f1)"
    if [ -z "$src_hash" ] || [ "$src_hash" != "$cmp_hash" ]; then
      log "FAIL: logical content hashes differ (src=''${src_hash:-none} staged=$cmp_hash) — original untouched"
      rm -rf "$STAGING_DIR/db.lmdb.new"
      exit 0   # fail-open
    fi
    log "verified identical logical contents: $src_hash"

    # ---- 6. Free-space check on the meta filesystem (final copy lands there) ----
    avail_kb="$(df -Pk "$META_DIR" | awk 'NR==2 {print $4}')"
    need_kb=$(( staged_size / 1024 + 1048576 ))   # staged copy + 1Gi headroom
    if [ "$avail_kb" -lt "$need_kb" ]; then
      log "SKIP: only ''${avail_kb}KB free on $META_DIR, need ~''${need_kb}KB"
      rm -rf "$STAGING_DIR/db.lmdb.new"
      exit 0
    fi

    if [ "$DRY_RUN" = "1" ]; then
      log "DRY-RUN: pipeline verified end-to-end; would swap $live_file <- staging (~''${freed_mb}MB freed). Set DRY_RUN=0 to execute."
      rm -rf "$STAGING_DIR/db.lmdb.new"
      exit 0
    fi

    # ---- 7. Swap (fail-open: any failure restores the original) ----
    # cp staging -> incoming (cross-fs, ~staged_size), then instant renames.
    backup="$dbdir/data.mdb.precompact"
    if ! cp "$STAGING_DIR/db.lmdb.new/data.mdb" "$dbdir/data.mdb.incoming"; then
      log "FAIL: copy into meta fs failed — original untouched"
      rm -f "$dbdir/data.mdb.incoming"
      rm -rf "$STAGING_DIR/db.lmdb.new"
      exit 0
    fi
    if ! mv "$live_file" "$backup"; then
      log "FAIL: could not move original aside — original untouched"
      rm -f "$dbdir/data.mdb.incoming"
      rm -rf "$STAGING_DIR/db.lmdb.new"
      exit 0
    fi
    if ! mv "$dbdir/data.mdb.incoming" "$live_file"; then
      mv "$backup" "$live_file" 2>/dev/null || true
      log "FAIL: swap failed, original restored"
      rm -f "$dbdir/data.mdb.incoming"
      rm -rf "$STAGING_DIR/db.lmdb.new"
      exit 0
    fi
    rm -f "$dbdir/lock.mdb"
    sync
    echo "$staged_size" > "$marker"
    rm -rf "$STAGING_DIR/db.lmdb.new"

    if [ "$KEEP_BACKUP" = "1" ]; then
      log "SWAPPED: $live_file <- compacted (~''${freed_mb}MB freed); backup retained at $backup (DELETE MANUALLY — it is 104GB-class on the system disk)"
    else
      rm -rf "$backup"
      log "SWAPPED: $live_file <- compacted (~''${freed_mb}MB freed); backup removed post-verify (snapshots + 2 peers cover rollback)"
    fi
    exit 0
  '';

  # Orchestrator: runs as a k8s Job with SA garage-compactor. Deletes one
  # garage pod at a time; the recreated pod's init container decides
  # (fail-open, hash-verified) whether to compact. Hard pre-gate first.
  orchestrator-script = pkgs.writeShellScriptBin "garage-compact-orchestrator" ''
    #!/usr/bin/env bash
    set -euo pipefail
    : "''${NS:=garage}"
    : "''${STAGE:=dry}"           # dry | real
    : "''${SOAK_S:=600}"
    : "''${WAIT_TIMEOUT_S:=1800}"   # init container may compact for many minutes
    LOCK="garage-compactor-lock"

    log() { echo "[orchestrator] $*"; }
    die() { echo "[orchestrator] ABORT: $*"; exit 1; }
    health() { # $1 = pod ip; 0 iff /health is 200
      local code
      code="$(curl -s -o /dev/null -m 4 -w '%{http_code}' "http://$1:3903/health" || echo 000)"
      [ "$code" = "200" ]
    }

    # ---- single-run lock (guards manual double-runs) ----
    if kubectl get configmap "$LOCK" -n "$NS" >/dev/null 2>&1; then
      die "lock $LOCK exists — another run in progress? (kubectl delete cm $LOCK -n $NS to clear)"
    fi
    kubectl create configmap "$LOCK" -n "$NS" >/dev/null
    trap 'kubectl delete configmap "$LOCK" -n "$NS" >/dev/null 2>&1 || true' EXIT

    # ---- pre-gate: 3 Ready pods, each /health 200 ----
    names="$(kubectl get pods -n "$NS" -o name | grep -E 'pod/garage-[0-9]+$' | sed 's|pod/||' | sort)"
    count="$(echo "$names" | grep -c . || true)"
    [ "$count" = "3" ] || die "expected 3 garage pods, got ($count): $names"
    declare -A ips
    for p in $names; do
      kubectl wait --for=condition=Ready "pod/$p" -n "$NS" --timeout=60s >/dev/null || die "$p not Ready"
      ip="$(kubectl get pod "$p" -n "$NS" -o jsonpath='{.status.podIP}')"
      ips[$p]="$ip"
      health "$ip" || die "$p ($ip) /health not 200"
      log "gate OK: $p ($ip)"
    done

    # ---- rolling pass: one pod at a time ----
    for p in $names; do
      for q in $names; do
        [ "$q" = "$p" ] && continue
        health "''${ips[$q]}" || die "peer $q unhealthy before deleting $p"
      done
      if [ "$STAGE" = "dry" ]; then
        log "DRY: gates pass; would delete $p (recreated pod's init container compacts if bloated)"
        continue
      fi
      log "deleting $p (init container compacts if gates pass)"
      kubectl delete pod "$p" -n "$NS" --wait=false >/dev/null
      kubectl wait --for=condition=Ready "pod/$p" -n "$NS" --timeout="$WAIT_TIMEOUT_S" >/dev/null \
        || die "$p not Ready after ''${WAIT_TIMEOUT_S}s"
      log "$p Ready again — lmdb-compact init log:"
      kubectl logs "pod/$p" -n "$NS" -c lmdb-compactor --tail=30 || true
      # refresh all pod IPs and re-verify the whole cluster
      for q in $names; do
        ip="$(kubectl get pod "$q" -n "$NS" -o jsonpath='{.status.podIP}')"
        ips[$q]="$ip"
        health "$ip" || die "$q ($ip) unhealthy after $p restart"
      done
      log "all healthy — soaking ''${SOAK_S}s before next node"
      sleep "$SOAK_S"
    done

    if [ "$STAGE" = "dry" ]; then
      log "DRY run complete — all gates pass on all nodes; rerun with STAGE=real to execute"
    else
      log "compaction pass complete for all nodes"
    fi
  '';
in
pkgs.dockerTools.buildLayeredImage {
  name = "garage-lmdb-compactor";
  tag = "latest";

  config = {
    Env = [ "PATH=/bin" ];
    User = "1000";
    # default entrypoint = init container behavior; the orchestrator Job
    # overrides command to run garage-compact-orchestrator
    Entrypoint = [ "${swap-script}/bin/lmdb-compact-if-bloated" ];
  };

  contents = [
    pkgs.bash
    pkgs.coreutils
    pkgs.curl
    pkgs.gawk
    pkgs.gnugrep
    pkgs.gnused
    pkgs.glibc # getent
    pkgs.lmdb # mdb_copy -c, mdb_dump -a
    pkgs.kubectl
    orchestrator-script
  ];
}
