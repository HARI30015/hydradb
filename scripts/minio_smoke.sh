#!/usr/bin/env bash
# MinIO storage smoke for HydraDB — no Docker required.
#
# Starts a MinIO server binary directly, creates a bucket, starts graph-node
# with CLOUD_PROVIDER=aws pointed at MinIO (S3-compatible), runs a
# CREATE + MATCH round trip over HTTP, and verifies objects actually landed
# in the MinIO bucket.
#
# Requires: a MinIO server binary (MINIO_BIN, or `minio` on PATH), curl with
# --aws-sigv4 support, and a built graph-node (target/debug/graph-node, or
# set GRAPH_NODE_BIN). MinIO's community binary download was retired
# (dl.min.io answers 410); build it from the AGPL source instead:
#   go install github.com/minio/minio@RELEASE.2025-10-15T17-29-55Z
set -euo pipefail

cd "$(dirname "$0")/.."
REPO_ROOT="$PWD"

MINIO_BIN="${MINIO_BIN:-$(command -v minio || true)}"
if [[ -z "$MINIO_BIN" ]]; then
  echo "minio binary not found: set MINIO_BIN or put minio on PATH" >&2
  exit 2
fi
GRAPH_NODE_BIN="${GRAPH_NODE_BIN:-$REPO_ROOT/target/debug/graph-node}"
if [[ ! -x "$GRAPH_NODE_BIN" ]]; then
  echo "graph-node binary not found at $GRAPH_NODE_BIN (build it first)" >&2
  exit 2
fi

ROOT="${MINIO_SMOKE_ROOT:-/tmp/hydradb-minio-smoke}"
rm -rf -- "$ROOT"
mkdir -p "$ROOT/minio-data" "$ROOT/cache"

export MINIO_ROOT_USER="${MINIO_ROOT_USER:-hydradbminio}"
export MINIO_ROOT_PASSWORD="${MINIO_ROOT_PASSWORD:-hydradb-minio-smoke-secret}"
BUCKET="${MINIO_BUCKET:-hydradb-minio-smoke}"
MINIO_ADDR="127.0.0.1:${MINIO_PORT:-19000}"
TOKEN="local-development-token-32-bytes"
printf '%s\n' "$TOKEN" > "$ROOT/auth-token"

minio_pid=""
node_pid=""
cleanup() {
  [[ -n "$node_pid" ]] && kill -TERM "$node_pid" 2>/dev/null || true
  [[ -n "$minio_pid" ]] && kill -TERM "$minio_pid" 2>/dev/null || true
}
trap cleanup EXIT

"$MINIO_BIN" server "$ROOT/minio-data" \
  --address "$MINIO_ADDR" --console-address "127.0.0.1:${MINIO_CONSOLE_PORT:-19001}" \
  > "$ROOT/minio.log" 2>&1 &
minio_pid=$!

for _ in $(seq 1 120); do
  curl -fsS "http://$MINIO_ADDR/minio/health/live" >/dev/null 2>&1 && break
  kill -0 "$minio_pid" 2>/dev/null || { cat "$ROOT/minio.log" >&2; exit 1; }
  sleep 0.25
done
curl -fsS "http://$MINIO_ADDR/minio/health/live" >/dev/null
echo "minio live at $MINIO_ADDR"

s3() { # s3 <method> <path>
  curl -fsS --aws-sigv4 "aws:amz:us-east-1:s3" \
    --user "$MINIO_ROOT_USER:$MINIO_ROOT_PASSWORD" \
    -X "$1" "http://$MINIO_ADDR$2"
}
s3 PUT "/$BUCKET" >/dev/null
echo "bucket created: $BUCKET"

export CLOUD_PROVIDER=aws
export AWS_ACCESS_KEY_ID="$MINIO_ROOT_USER"
export AWS_SECRET_ACCESS_KEY="$MINIO_ROOT_PASSWORD"
export AWS_REGION=us-east-1
export AWS_BUCKET="$BUCKET"
export AWS_ENDPOINT="http://$MINIO_ADDR"
export AWS_ALLOW_HTTP=true
export AWS_VIRTUAL_HOSTED_STYLE_REQUEST=false
export GRAPH_NAMESPACE=minio-smoke
export GRAPH_ID=default
export GRAPH_CELL_ID=cell-0
export GRAPH_CELLS=cell-0
export GRAPH_DATA_PATH=data
export GRAPH_ALLOW_PLAINTEXT=true
export GRAPH_AUTH_TOKEN_FILE="$ROOT/auth-token"
export GRAPH_DATA_CACHE_BYTES=67108864
export GRAPH_BOLT_NODE_ADDRESSES=node-0=127.0.0.1:17687
export GRAPH_NODE_ID=node-0
export GRAPH_BOLT_ADDR=127.0.0.1:17687
export GRAPH_HTTP_ADDR=127.0.0.1:18443
export GRAPH_ADMIN_ADDR=127.0.0.1:19091
export GRAPH_ADVERTISED_BOLT_ADDR=127.0.0.1:17687
export GRAPH_DATA_CACHE_DIR="$ROOT/cache"
export RUST_LOG=warn
export RUST_MIN_STACK="${RUST_MIN_STACK:-33554432}"

"$GRAPH_NODE_BIN" > "$ROOT/node.log" 2>&1 &
node_pid=$!

for _ in $(seq 1 160); do
  curl -fsS http://127.0.0.1:19091/readyz >/dev/null 2>&1 && break
  kill -0 "$node_pid" 2>/dev/null || { cat "$ROOT/node.log" >&2; exit 1; }
  sleep 0.25
done
curl -fsS http://127.0.0.1:19091/readyz >/dev/null
curl -fsS http://127.0.0.1:19091/metrics | grep -q graph_runtime_ready
echo "graph-node ready (MinIO-backed)"

query() {
  curl -fsS -X POST http://127.0.0.1:18443/v1/graphs/default/query \
    -H "Authorization: Bearer $TOKEN" \
    -H 'X-Graph-Namespace: minio-smoke' \
    -H 'Content-Type: application/json' \
    --data "{\"cell_id\":\"cell-0\",\"query\":\"$1\"}"
}
query 'CREATE (a {id: 1})-[:FOLLOWS]->(b {id: 2})' >/dev/null
result="$(query 'MATCH (a {id: 1})-[:FOLLOWS]->(b) RETURN b.id AS id')"
echo "MATCH result: $result"
grep -q '"value":2' <<<"$result"

# Give SlateDB a moment to flush WAL/manifest objects, then list the bucket.
sleep 2
listing="$(s3 GET "/$BUCKET?list-type=2")"
keys="$(grep -o '<Key>[^<]*</Key>' <<<"$listing" | sed 's/<[^>]*>//g' || true)"
count="$(grep -c . <<<"$keys" || true)"
echo "objects in bucket $BUCKET: $count"
echo "$keys" | head -20
[[ "$count" -gt 0 ]] || { echo "no objects landed in MinIO bucket" >&2; exit 1; }

echo "minio-smoke-ok"
