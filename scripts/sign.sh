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

# ---- live progress -------------------------------------------------------
# Every few seconds the job rewrites signs/<job>.json so the install page can
# show a real progress bar instead of a static "signing..." text.
TOTAL=0
START_TS=$(date +%s)
HB_PID=""

fbytes() { stat -c %s "$1" 2>/dev/null || echo 0; }

# Background jobs run in a subshell, so the current stage is shared via a file.
set_stage() { echo "$1" > "$WORK/stage"; }
stage_now() { cat "$WORK/stage" 2>/dev/null || echo queued; }
total_now() { cat "$WORK/total" 2>/dev/null || echo 0; }
set_stage queued

put_json() { # $1 file  -> upload to R2 (best effort, never fails the job)
  aws s3 cp "$1" "s3://${R2_BUCKET}/${RESULT_KEY}" \
    --endpoint-url "$EP" --content-type application/json >/dev/null 2>&1 || true
}

status() { # $1 status  $2 stage  $3 percent  $4 message  $5 extra-json
  printf '{"status":"%s","job":"%s","ipa_key":"%s","stage":"%s","percent":%s,"elapsed":%s,"message":"%s"%s,"ts":"%s"}' \
    "$1" "$JOB_ID" "$IPA_KEY" "$2" "$3" "$(( $(date +%s) - START_TS ))" "$4" "${5:-}" "$(date -u +%FT%TZ)" \
    > "$WORK/status.json"
  put_json "$WORK/status.json"
}

heartbeat() {
  local up=76 st b o sp total
  while :; do
    st=$(stage_now)
    total=$(total_now)
    case "$st" in
      download)
        b=$(fbytes "$WORK/in.ipa")
        sp=0
        if [ "${total:-0}" -gt 0 ]; then sp=$(( b * 100 / total )); fi
        [ "$sp" -gt 100 ] && sp=100
        status running download $(( sp * 30 / 100 )) "Downloading app" \
          ",\"stage_percent\":${sp},\"bytes\":${b},\"total\":${total}"
        ;;
      sign)
        o=$(fbytes "$WORK/out.ipa")
        sp=0
        if [ "${total:-0}" -gt 0 ]; then sp=$(( o * 100 / total )); fi
        [ "$sp" -gt 99 ] && sp=99
        status running sign $(( 30 + sp * 45 / 100 )) "Signing app" ",\"stage_percent\":${sp}"
        ;;
      upload)
        up=$(( up + 2 )); [ "$up" -gt 98 ] && up=98
        status running upload "$up" "Uploading signed app" ""
        ;;
      *)
        status running queued 0 "Starting signing server" ""
        ;;
    esac
    sleep 4
  done
}

stop_heartbeat() {
  if [ -n "$HB_PID" ]; then
    kill "$HB_PID" 2>/dev/null || true
    wait "$HB_PID" 2>/dev/null || true
    HB_PID=""
  fi
}

result() { # $1 status  $2 message  $3 url
  stop_heartbeat
  printf '{"status":"%s","job":"%s","ipa_key":"%s","url":"%s","message":"%s","stage":"%s","percent":"%s","ts":"%s"}' \
    "$1" "$JOB_ID" "$IPA_KEY" "$3" "$2" "$1" "$([ "$1" = ok ] && echo 100 || echo 0)" \
    "$(date -u +%FT%TZ)" > "$WORK/result.json"
  put_json "$WORK/result.json"
}

wipe_keys() {
  shred -u "$WORK/in.p12" "$WORK/in.mobileprovision" 2>/dev/null || true
}

die() { echo "ERROR: $1" >&2; result error "$1" ""; wipe_keys; exit 1; }
trap 'stop_heartbeat' EXIT

status running queued 0 "Starting signing server" ""
heartbeat & HB_PID=$!

echo "$P12_B64"  | tr -d '\n' | base64 -d > "$WORK/in.p12"            || die "p12 decode failed"
echo "$PROV_B64" | tr -d '\n' | base64 -d > "$WORK/in.mobileprovision" || die "profile decode failed"

TOTAL=$(curl -sIL --retry 2 "$BASE/$IPA_KEY" | awk 'tolower($1)=="content-length:"{v=$2} END{print v+0}' | tr -d '\r')
echo "${TOTAL:-0}" > "$WORK/total"

set_stage download
echo "Downloading ${IPA_KEY} (${TOTAL} bytes) ..."
curl -fL --retry 3 --retry-delay 2 -o "$WORK/in.ipa" "$BASE/$IPA_KEY" || die "ipa download failed"
ls -l "$WORK/in.ipa"

set_stage sign
echo "Signing ..."
/tmp/zsign -k "$WORK/in.p12" -p "$P12_PASS" -m "$WORK/in.mobileprovision" \
  -f -z 1 -o "$WORK/out.ipa" "$WORK/in.ipa" || die "zsign failed"
wipe_keys

unzip -l "$WORK/out.ipa" | grep -qi embedded.mobileprovision || die "profile not embedded"

set_stage upload
echo "Uploading ..."
status running upload 76 "Uploading signed app" ""
aws s3 cp "$WORK/out.ipa" "s3://${R2_BUCKET}/${OUT_KEY}" \
  --endpoint-url "$EP" --content-type application/octet-stream || die "r2 upload failed"

result ok "signed" "$BASE/$OUT_KEY"
echo "DONE $BASE/$OUT_KEY"

stop_heartbeat
rm -f "$WORK/in.ipa" "$WORK/out.ipa" "$WORK/result.json" "$WORK/status.json" "$WORK/stage" "$WORK/total"
