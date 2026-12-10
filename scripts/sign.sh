#!/usr/bin/env bash
# Server-side IPA signing on a GitHub Actions runner.
# Required env: P12_B64, PROV_B64, P12_PASS, IPA_KEY, JOB_ID
#               R2_ACCESS_KEY_ID, R2_SECRET_ACCESS_KEY, R2_ACCOUNT_ID, R2_BUCKET
set -uo pipefail

: "${P12_B64:?}" "${PROV_B64:?}" "${IPA_KEY:?}" "${JOB_ID:?}"
: "${R2_ACCESS_KEY_ID:?}" "${R2_SECRET_ACCESS_KEY:?}" "${R2_ACCOUNT_ID:?}" "${R2_BUCKET:?}"

BASE="https://pub-ac4013d81e5a454b9a4ef4848de56d93.r2.dev"
EP="https://${R2_ACCOUNT_ID}.r2.cloudflarestorage.com"
WORK=/tmp/signwork
mkdir -p "$WORK"

# aws-cli standard env names
export AWS_ACCESS_KEY_ID="$R2_ACCESS_KEY_ID"
export AWS_SECRET_ACCESS_KEY="$R2_SECRET_ACCESS_KEY"
export AWS_DEFAULT_REGION="auto"

OUT_KEY="signed/${JOB_ID}-${IPA_KEY}"
RESULT_KEY="signs/${JOB_ID}.json"

[ -n "${P12_PASS:-}" ] && echo "::add-mask::${P12_PASS}"

result() { # $1 status  $2 message  $3 url
  printf '{"status":"%s","job":"%s","ipa_key":"%s","url":"%s","message":"%s","ts":"%s"}' \
    "$1" "$JOB_ID" "$IPA_KEY" "$3" "$2" "$(date -u +%FT%TZ)" > "$WORK/result.json"
  aws s3 cp "$WORK/result.json" "s3://${R2_BUCKET}/${RESULT_KEY}" \
    --endpoint-url "$EP" --content-type application/json || true
}

wipe_keys() {
  shred -u "$WORK/in.p12" "$WORK/in.mobileprovision" 2>/dev/null || true
}

die() { echo "ERROR: $1" >&2; result error "$1" ""; wipe_keys; exit 1; }

echo "$P12_B64"  | tr -d '\n' | base64 -d > "$WORK/in.p12"            || die "p12 decode failed"
echo "$PROV_B64" | tr -d '\n' | base64 -d > "$WORK/in.mobileprovision" || die "profile decode failed"

echo "Downloading ${IPA_KEY} ..."
curl -fL --retry 3 --retry-delay 2 -o "$WORK/in.ipa" "$BASE/$IPA_KEY" || die "ipa download failed"
ls -l "$WORK/in.ipa"

echo "Signing ..."
/tmp/zsign -k "$WORK/in.p12" -p "$P12_PASS" -m "$WORK/in.mobileprovision" \
  -f -z 1 -o "$WORK/out.ipa" "$WORK/in.ipa" || die "zsign failed"
wipe_keys

unzip -l "$WORK/out.ipa" | grep -qi embedded.mobileprovision || die "profile not embedded"

echo "Uploading ..."
aws s3 cp "$WORK/out.ipa" "s3://${R2_BUCKET}/${OUT_KEY}" \
  --endpoint-url "$EP" --content-type application/octet-stream || die "r2 upload failed"

result ok "signed" "$BASE/$OUT_KEY"
echo "DONE $BASE/$OUT_KEY"

rm -f "$WORK/in.ipa" "$WORK/out.ipa" "$WORK/result.json"
