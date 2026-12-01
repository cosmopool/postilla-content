#!/usr/bin/env bash
# Publishes a dictionary build to an R2 bucket (docs/CONTRACT.md, Publishing): the file at
# dict/<sha256>.db.gz, never overwritten, then the dict/latest pointer, in that order.
#
#   tools/publish_dict.sh out/dict-1.1.0.db.gz
#
# Env: R2_ACCOUNT_ID, R2_ACCESS_KEY_ID, R2_SECRET_ACCESS_KEY, R2_BUCKET. Needs the aws CLI.
set -euo pipefail

gz=$1
sha=$(sha256sum "$gz" | cut -d' ' -f1)
size=$(wc -c < "$gz" | tr -d ' ')
key="dict/$sha.db.gz"

export AWS_ACCESS_KEY_ID="$R2_ACCESS_KEY_ID" AWS_SECRET_ACCESS_KEY="$R2_SECRET_ACCESS_KEY" AWS_DEFAULT_REGION=auto
s3() { aws s3api --endpoint-url "https://$R2_ACCOUNT_ID.r2.cloudflarestorage.com" "$@"; }

if have=$(s3 head-object --bucket "$R2_BUCKET" --key "$key" --query ContentLength --output text 2>/dev/null); then
  if [ "$have" != "$size" ]; then
    echo "::error::$key is already in $R2_BUCKET with $have bytes, not $size" >&2
    exit 1
  fi
  echo "$key already in $R2_BUCKET"
else
  # No Content-Encoding: a client would gunzip it and its sha256 check would fail.
  s3 put-object --bucket "$R2_BUCKET" --key "$key" --body "$gz" \
    --content-type application/gzip --cache-control "public, max-age=31536000, immutable" > /dev/null
  echo "$key uploaded to $R2_BUCKET"
fi

latest=$(mktemp)
printf '%s %s\n' "$sha" "$size" > "$latest"
s3 put-object --bucket "$R2_BUCKET" --key dict/latest --body "$latest" \
  --content-type text/plain --cache-control no-cache > /dev/null
echo "dict/latest in $R2_BUCKET: $sha $size"
