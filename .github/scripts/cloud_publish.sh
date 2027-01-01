#!/usr/bin/env bash
set -euo pipefail

# Cloud Publisher untuk GitHub Actions — Apotek Farmart IG (Feed + Story)
# Berjalan di cloud tepat pukul 08:00 & 20:00 WIB tanpa MacBook menyala.

IG_GRAPH_VERSION="${IG_GRAPH_VERSION:-v22.0}"
BASE_URL="https://graph.facebook.com/${IG_GRAPH_VERSION}"
DRY_RUN="${DRY_RUN:-false}"
FORCE_SLOT="${FORCE_SLOT:-auto}"

QUEUE_FILE="cloud-queue/queue.json"
PUBLISHED_FILE="cloud-queue/published.json"

die() {
  printf 'ERROR: %s\n' "$1" >&2
  exit 1
}

check_meta_error() {
  local resp="$1"
  printf '%s' "${resp}" | jq -e . >/dev/null 2>&1 || die "Respons Meta bukan JSON: ${resp}"
  local err_msg
  err_msg="$(printf '%s' "${resp}" | jq -r '.error.message // empty')"
  if [ -n "${err_msg}" ]; then
    local err_code
    err_code="$(printf '%s' "${resp}" | jq -r '.error.code // empty')"
    die "Meta API error (${err_code:-unknown}): ${err_msg}"
  fi
}

wait_for_container() {
  local container_id="$1"
  local attempt=1
  local max_attempts=15
  local status_resp status_code
  while [ "${attempt}" -le "${max_attempts}" ]; do
    status_resp="$(curl -sS --get \
      "${BASE_URL}/${container_id}" \
      -H "Authorization: Bearer ${IG_ACCESS_TOKEN}" \
      --data-urlencode "fields=status_code,status")"
    check_meta_error "${status_resp}"
    status_code="$(printf '%s' "${status_resp}" | jq -r '.status_code // empty')"
    case "${status_code}" in
      FINISHED|PUBLISHED) return 0 ;;
      ERROR|EXPIRED) die "Container ${container_id} gagal (${status_code}): ${status_resp}" ;;
      *) sleep 2 ;;
    esac
    attempt=$((attempt + 1))
  done
  die "Timeout menunggu status container ${container_id} menjadi FINISHED."
}

[ -f "${QUEUE_FILE}" ] || die "File ${QUEUE_FILE} tidak ditemukan."
if [ ! -f "${PUBLISHED_FILE}" ]; then
  printf '[]\n' > "${PUBLISHED_FILE}"
fi

TODAY_WIB="$(TZ=Asia/Jakarta date +%Y-%m-%d)"
HOUR_WIB="$(TZ=Asia/Jakarta date +%H)"
if [ "${FORCE_SLOT}" = "08-00" ] || [ "${FORCE_SLOT}" = "20-00" ]; then
  TARGET_SLOT="${FORCE_SLOT}"
elif [ "$((10#${HOUR_WIB}))" -lt 14 ]; then
  TARGET_SLOT="08-00"
else
  TARGET_SLOT="20-00"
fi

# Duplicate-slot guard (dilewati saat dry-run)
if [ "${DRY_RUN}" != "true" ]; then
  ALREADY_TODAY="$(jq -r --arg d "${TODAY_WIB}" --arg s "${TARGET_SLOT}" \
    '[.[] | select(.date_wib == $d and .slot == $s)] | length' "${PUBLISHED_FILE}")"
  if [ "${ALREADY_TODAY}" -gt 0 ]; then
    echo "Slot ${TODAY_WIB} (${TARGET_SLOT} WIB) sudah dipublikasikan sebelumnya. Dilewati."
    exit 0
  fi
fi

# Cari item antrean pertama yang belum terbit sesuai slot; fallback ke item belum terbit mana pun
SELECTED_JSON="$(jq -c --slurpfile pub "${PUBLISHED_FILE}" --arg s "${TARGET_SLOT}" '
  ($pub[0] | map(.id)) as $done |
  (map(select((.id as $id | $done | index($id) | not) and .slot == $s)) | first) //
  (map(select(.id as $id | $done | index($id) | not)) | first) //
  empty
' "${QUEUE_FILE}")"

if [ -z "${SELECTED_JSON}" ]; then
  echo "Antrean kosong — buat batch baru di aplikasi Apotek Farmart IG lalu klik Kirim ke Cloud."
  exit 0
fi

ITEM_ID="$(printf '%s' "${SELECTED_JSON}" | jq -r '.id')"
ITEM_TITLE="$(printf '%s' "${SELECTED_JSON}" | jq -r '.title')"
FEED_FILE="$(printf '%s' "${SELECTED_JSON}" | jq -r '.feed_file')"
STORY_FILE="$(printf '%s' "${SELECTED_JSON}" | jq -r '.story_file')"
CAPTION_FILE="$(printf '%s' "${SELECTED_JSON}" | jq -r '.caption_file')"

[ -n "${GITHUB_REPOSITORY:-}" ] || die "GITHUB_REPOSITORY tidak tersedia."
FEED_URL="https://raw.githubusercontent.com/${GITHUB_REPOSITORY}/main/cloud-queue/media/${FEED_FILE}"
STORY_URL="https://raw.githubusercontent.com/${GITHUB_REPOSITORY}/main/cloud-queue/media/${STORY_FILE}"
CAPTION_PATH="cloud-queue/captions/${CAPTION_FILE}"
[ -f "${CAPTION_PATH}" ] || die "File caption tidak ditemukan: ${CAPTION_PATH}"
CAPTION="$(cat "${CAPTION_PATH}")"
CAPTION_LEN=${#CAPTION}

if [ "${DRY_RUN}" = "true" ]; then
  jq -n \
    --arg date_wib "${TODAY_WIB}" \
    --arg target_slot "${TARGET_SLOT}" \
    --arg selected_id "${ITEM_ID}" \
    --arg title "${ITEM_TITLE}" \
    --arg feed_url "${FEED_URL}" \
    --arg story_url "${STORY_URL}" \
    --argjson caption_length "${CAPTION_LEN}" \
    '{
      dry_run: true,
      date_wib: $date_wib,
      target_slot: $target_slot,
      selected_id: $selected_id,
      title: $title,
      feed_url: $feed_url,
      story_url: $story_url,
      caption_length: $caption_length
    }'
  exit 0
fi

[ -n "${IG_ACCESS_TOKEN:-}" ] || die "Secret IG_ACCESS_TOKEN belum diset di GitHub Secrets."
[ -n "${IG_USER_ID:-}" ] || die "Secret IG_USER_ID belum diset di GitHub Secrets."

# 1. Publikasikan IG Feed
FEED_CREATE="$(curl -sS -X POST \
  "${BASE_URL}/${IG_USER_ID}/media" \
  -H "Authorization: Bearer ${IG_ACCESS_TOKEN}" \
  --data-urlencode "image_url=${FEED_URL}" \
  --data-urlencode "caption=${CAPTION}")"
check_meta_error "${FEED_CREATE}"
FEED_CID="$(printf '%s' "${FEED_CREATE}" | jq -r '.id // empty')"
[ -n "${FEED_CID}" ] || die "Gagal membuat container Feed: ${FEED_CREATE}"
wait_for_container "${FEED_CID}"

FEED_PUB="$(curl -sS -X POST \
  "${BASE_URL}/${IG_USER_ID}/media_publish" \
  -H "Authorization: Bearer ${IG_ACCESS_TOKEN}" \
  --data-urlencode "creation_id=${FEED_CID}")"
check_meta_error "${FEED_PUB}"
FEED_MEDIA_ID="$(printf '%s' "${FEED_PUB}" | jq -r '.id // empty')"
[ -n "${FEED_MEDIA_ID}" ] || die "Gagal mempublikasikan Feed: ${FEED_PUB}"

# 2. Publikasikan IG Story
STORY_CREATE="$(curl -sS -X POST \
  "${BASE_URL}/${IG_USER_ID}/media" \
  -H "Authorization: Bearer ${IG_ACCESS_TOKEN}" \
  --data-urlencode "media_type=STORIES" \
  --data-urlencode "image_url=${STORY_URL}")"
check_meta_error "${STORY_CREATE}"
STORY_CID="$(printf '%s' "${STORY_CREATE}" | jq -r '.id // empty')"
[ -n "${STORY_CID}" ] || die "Gagal membuat container Story: ${STORY_CREATE}"
wait_for_container "${STORY_CID}"

STORY_PUB="$(curl -sS -X POST \
  "${BASE_URL}/${IG_USER_ID}/media_publish" \
  -H "Authorization: Bearer ${IG_ACCESS_TOKEN}" \
  --data-urlencode "creation_id=${STORY_CID}")"
check_meta_error "${STORY_PUB}"
STORY_MEDIA_ID="$(printf '%s' "${STORY_PUB}" | jq -r '.id // empty')"
[ -n "${STORY_MEDIA_ID}" ] || die "Gagal mempublikasikan Story: ${STORY_PUB}"

# 3. Catat ke cloud-queue/published.json
NOW_UTC="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
TMP_PUB="$(mktemp)"
jq --arg id "${ITEM_ID}" \
   --arg date_wib "${TODAY_WIB}" \
   --arg slot "${TARGET_SLOT}" \
   --arg title "${ITEM_TITLE}" \
   --arg feed_media_id "${FEED_MEDIA_ID}" \
   --arg story_media_id "${STORY_MEDIA_ID}" \
   --arg published_at_utc "${NOW_UTC}" \
   '. + [{
      id: $id,
      date_wib: $date_wib,
      slot: $slot,
      title: $title,
      feed_media_id: $feed_media_id,
      story_media_id: $story_media_id,
      published_at_utc: $published_at_utc
    }]' "${PUBLISHED_FILE}" > "${TMP_PUB}"
mv "${TMP_PUB}" "${PUBLISHED_FILE}"

echo "PUBLISHED OK: ${ITEM_ID} | Feed=${FEED_MEDIA_ID} | Story=${STORY_MEDIA_ID}"
