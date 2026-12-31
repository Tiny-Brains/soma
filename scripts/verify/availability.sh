#!/usr/bin/env bash
# Run only against a disposable Soma node seeded with availability.sql.
# ADMIN_COOKIE and PLAYER_COOKIE are the two fixture sessions (soma_session values).
set -euo pipefail
: "${ADMIN_COOKIE:?}" "${PLAYER_COOKIE:?}"
base=http://localhost:8080/v1
fail=0
checks=0
request() {
  local want=$1 path=$2 token=$3
  shift 3
  local code
  code=$(curl -sS -o "$out" -w '%{http_code}' -H "Cookie: soma_session=$token" "$@" "$base/$path")
  checks=$((checks+1))
  if [[ $code != "$want" ]]; then
    echo "$path expected $want, got $code"
    head -c 160 "$out"
    echo
    fail=$((fail+1))
  fi
}
out=$(mktemp)
trap 'rm -f "$out"' EXIT
admin=$ADMIN_COOKIE
player=$PLAYER_COOKIE
post=(-H 'Content-Type: application/json' -d '{}')
toggle=admin/games/slam/availability
request 403 "$toggle/enabled" "$player" "${post[@]}"
request 403 admin/games "$player"
request 404 "$toggle/invalid" "$admin" "${post[@]}"
for state in enabled disabled enabled; do
  request 204 "$toggle/$state" "$admin" "${post[@]}"
  want=200
  [[ $state == disabled ]] && want=404
  request 200 admin/games "$admin"
  jq -e '.[] | select(.id=="slam")' "$out" >/dev/null
  for path in games/slam games/slam/seasons games/slam/leaderboard games/slam/leaderboard/series games/slam/picks \
    games/slam/seasons/slam-review/{maps,maps/test-board,playing,evaluations} \
    "models/$MODEL" "versions/$VERSION" "matches/$MATCH" "matches/$MATCH/related" \
    "threads?model=$MODEL" "threads?match=$MATCH" 'matches?game=slam'; do
    request "$want" "$path" ''
  done
  for path in games/slam/submission private/games/slam/seasons "private/models/$MODEL" \
    "private/versions/$VERSION" "private/matches/$MATCH" "me/matches/$MATCH" \
    "me/versions/$VERSION" 'me/matches?game=slam' 'models?game=slam'; do
    request "$want" "$path" "$player"
  done
  request 200 status ''
  count=2
  [[ $state == disabled ]] && count=1
  jq -e --argjson n "$count" '.arena.matches_last_hour == $n' "$out" >/dev/null
  for path in games matches profiles/reviewplayer models me/matches me/notifications; do
    request 200 "$path" "$player"
    if ! grep -qi ants "$out"; then echo "Missing Ants on $path"; fail=$((fail+1)); fi
    if grep -Eqi "slam|$MATCH|$MODEL|$VERSION" "$out"; then seen=enabled; else seen=disabled; fi
    if [[ $seen != "$state" ]]; then echo "Wrong $state visibility on $path"; fail=$((fail+1)); fi
  done
  jq -e --argjson n "$count" '([.notifications[] | select(.kind=="result")] | length) == $n' "$out" >/dev/null
  if [[ $state == disabled ]]; then
    request 404 submissions "$player" -H 'Content-Type: application/json' -d "$(jq -nc --arg id "$MODEL" \
      '{game:"slam",model:$id,season:"slam-review",weights_hash:("sha256:"+("a"*64)),manifest_hash:("sha256:"+("b"*64))}')"
    request 404 "models/$MODEL/story" ''
    request 404 "matches/$MATCH/frame" ''
    request 404 "models/$MODEL/certificate" ''
    request 404 "models/$MODEL/rivals" ''
    request 404 "models/$MODEL/season" ''
    request 404 "models/$MODEL" "$player" -X PATCH -H 'Content-Type: application/json' -d '{"name":"Hidden edit"}'
    request 404 models "$player" -H 'Content-Type: application/json' -d '{"game":"slam","name":"Hidden model"}'
  fi
  echo "$state checked"
done
request 204 "$toggle/disabled" "$admin" "${post[@]}"
draft=review-draft-$(date +%s)
request 201 games/slam/seasons "$admin" -H 'Content-Type: application/json' \
  -d "{\"name\":\"$draft\",\"submissions_open_at\":\"2090-01-01T00:00:00Z\",\"submissions_close_at\":\"2090-02-01T00:00:00Z\"}"
for role in player admin; do
  want=404
  [[ $role == admin ]] && want=200
  request "$want" "games/slam/seasons/$draft" "${!role}" -X PATCH -H 'Content-Type: application/json' \
    -d '{"submissions_close_at":"2090-03-01T00:00:00Z"}'
done
request 200 admin/games "$admin"
jq -e --arg slug "$draft" '.[] | select(.id=="slam" and .enabled==false) | .seasons[] | select(.slug==$slug)' "$out" >/dev/null
echo "$checks requests, $fail failures"
exit "$fail"
