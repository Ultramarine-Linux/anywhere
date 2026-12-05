#!/usr/bin/env bash
set -euo pipefail

version=""
while getopts "v:" opt; do
  case $opt in
    v) version=$OPTARG ;;
    *) echo "usage: $0 [-v VERSION] [imager.json]" >&2; exit 2 ;;
  esac
done
shift $((OPTIND - 1))
json=${1:-raspberry-pi/imager.json}

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

if [[ -n $version ]]; then
  jq --arg v "$version" \
    '.os_list[].url |= sub("/ultramarine/[^/]+/"; "/ultramarine/\($v)/")' \
    "$json" > "$work/in.json"
else
  cp "$json" "$work/in.json"
fi

process() {
  local i=$1 url=$2 d="$work/$1"
  mkdir -p "$d"

  local headers last_modified length
  headers=$(curl -fsSIL "$url")
  last_modified=$(grep -i '^last-modified:' <<<"$headers" | tail -n1 | cut -d' ' -f2- | tr -d '\r' || true)
  length=$(grep -i '^content-length:' <<<"$headers" | tail -n1 | awk '{print $2}' | tr -d '\r' || true)
  if [[ -n $last_modified ]]; then
    date -u -d "$last_modified" +%F > "$d/date"
  else
    date -u +%F > "$d/date"
  fi

  mkfifo "$d/dl.fifo" "$d/ex.fifo"
  wc -c < "$d/dl.fifo" > "$d/dl_size" & local p1=$!
  wc -c < "$d/ex.fifo" > "$d/ex_size" & local p2=$!

  curl -fsSL "$url" | tee "$d/dl.fifo" | zstd -dc | tee "$d/ex.fifo" \
    | sha256sum | cut -d' ' -f1 > "$d/sha"
  wait "$p1" "$p2"

  if [[ -n $length && $length != "$(<"$d/dl_size")" ]]; then
    echo "short download for $url: $(<"$d/dl_size")/$length bytes" >&2
    return 1
  fi
}

mapfile -t urls < <(jq -r '.os_list[].url' "$work/in.json")

pids=()
for i in "${!urls[@]}"; do
  process "$i" "${urls[$i]}" & pids+=($!)
done

failed=0
for i in "${!pids[@]}"; do
  if ! wait "${pids[$i]}"; then
    echo "FAILED: ${urls[$i]}" >&2
    failed=1
  fi
done
(( failed )) && exit 1

cp "$work/in.json" "$work/out.json"
for i in "${!urls[@]}"; do
  d="$work/$i"
  jq --argjson i "$i" \
     --argjson ex "$(<"$d/ex_size")" \
     --argjson dl "$(<"$d/dl_size")" \
     --arg sha "$(<"$d/sha")" \
     --arg date "$(<"$d/date")" \
     '.os_list[$i] += {extract_size: $ex, extract_sha256: $sha, image_download_size: $dl, release_date: $date}' \
     "$work/out.json" > "$work/tmp.json"
  mv "$work/tmp.json" "$work/out.json"
  jq -r --argjson i "$i" '.os_list[$i] | "\(.name): \(.extract_sha256) (\(.extract_size) bytes)"' "$work/out.json"
done

cp "$work/out.json" "$json"
