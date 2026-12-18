#!/usr/bin/env bash
# Smoke test a running copy of the site.
#
# Usage: smoke-test.sh BASE_URL [CONTENT_DIR]
#
# Requests the home page, every top-level listed page found in CONTENT_DIR
# (default: ./content), the Panel and a missing page, then a sample of the
# thumbnails linked from the home page (which makes Kirby generate them).
# Fails on an unexpected status code or on PHP error text in a response.
set -euo pipefail

base_url="${1:?Usage: smoke-test.sh BASE_URL [CONTENT_DIR]}"
base_url="${base_url%/}"
content_dir="${2:-content}"
# Number of thumbnail URLs from the home page to request
max_media=5

failures=0
body="$(mktemp)"
trap 'rm -f "$body"' EXIT

check() {
  local path="$1" expected="$2" status
  status="$(curl -sSL -o "$body" -w '%{http_code}' --max-time 60 "$base_url$path")" || status="000"
  if [[ "$status" != "$expected" ]]; then
    echo "FAIL $path: HTTP $status, expected $expected"
    failures=$((failures + 1))
  elif grep -qiE '(Fatal error|Parse error|Warning:|Deprecated:|Whoops)' "$body"; then
    echo "FAIL $path: PHP error text in response"
    grep -iE -m3 '(Fatal error|Parse error|Warning:|Deprecated:|Whoops)' "$body" || true
    failures=$((failures + 1))
  else
    echo "ok   $path ($status)"
  fi
}

check / 200

# Listed pages are folders with a numeric prefix, e.g. content/2_stories
for dir in "$content_dir"/[0-9]*_*/; do
  [[ -d "$dir" ]] || continue
  slug="$(basename "$dir")"
  slug="${slug#*_}"
  [[ "$slug" == "home" ]] && continue
  check "/$slug" 200
done

check /panel 200
check /this-page-does-not-exist 404

# Thumbnails are generated on first request, which exercises PHP's GD extension
mapfile -t media < <(
  curl -sS --max-time 60 "$base_url/" \
    | grep -oE '/media/[^"'"'"' ]+\.(webp|jpg|jpeg|png)' \
    | sort -u | head -n "$max_media"
)
for url in "${media[@]}"; do
  check "$url" 200
done

if ((failures > 0)); then
  echo "$failures check(s) failed"
  exit 1
fi
echo "All checks passed"
