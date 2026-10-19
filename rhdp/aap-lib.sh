# AAP controller API helpers for setup.sh. Sourced after lib.sh, not run.
#
# Finds the order's AAP through oc (the AnsibleAutomationPlatform resource, its route and its
# admin password secret) and talks to the controller API with curl + jq. Objects are matched by
# name, so every call is safe to repeat: it creates what's missing and updates what's there.
# The admin password reaches curl on stdin, never on its command line.
#
# Overrides: AAP_NS (namespace, default aap).

AAP_NS="${AAP_NS:-aap}"

aap_connect() {
  need_oc
  command -v jq >/dev/null || die "jq not found"
  local name host
  name=$(ocq get ansibleautomationplatform -n "$AAP_NS" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
  [[ -n "$name" ]] || die "no AnsibleAutomationPlatform in namespace $AAP_NS (set AAP_NS?)"
  host=$(ocq get route -n "$AAP_NS" "$name" -o jsonpath='{.spec.host}' 2>/dev/null)
  [[ -n "$host" ]] || die "no route '$name' in namespace $AAP_NS"
  AAP_PW=$(ocq get secret -n "$AAP_NS" "$name-admin-password" -o jsonpath='{.data.password}' 2>/dev/null | base64 -d)
  [[ -n "$AAP_PW" ]] || die "no secret $name-admin-password in namespace $AAP_NS"
  AAP_URL="https://$host"
  AAP_API="$AAP_URL/api/controller/v2"
  aap_raw GET /ping/ >/dev/null 2>&1 || die "AAP API not answering at $AAP_API (or the admin login was refused)"
  echo "AAP: $AAP_URL (instance $name)"
}

# aap_raw METHOD PATH [JSON]: one API call; prints the body; fails on HTTP errors.
aap_raw() {
  local args=(-sS --fail-with-body -X "$1" -H 'Content-Type: application/json' "$AAP_API$2")
  [[ $# -ge 3 ]] && args+=(--data "$3")
  printf 'user = "admin:%s"\n' "$AAP_PW" | curl -K - "${args[@]}"
}

uri() { jq -rn --arg s "$1" '$s|@uri'; }

# aap_id COLLECTION NAME [EXTRA_QUERY]: id of the object with that name, or empty.
aap_id() { aap_raw GET "/$1/?name=$(uri "$2")${3:+&$3}" | jq -r '.results[0].id // empty'; }

# aap_upsert COLLECTION NAME JSON [EXTRA_QUERY] [CREATE_PATH]: create or update by name; prints the id.
aap_upsert() {
  local id; id=$(aap_id "$1" "$2" "${4:-}")
  if [[ -n "$id" ]]; then
    aap_raw PATCH "/$1/$id/" "$3" >/dev/null && echo "$id"
  else
    aap_raw POST "${5:-/$1/}" "$3" | jq -r '.id'
  fi
}

# aap_wait COLLECTION ID [TIMEOUT_S]: wait for a job or project update; saves its output.
# Returns 0 only when it finished "successful".
aap_wait() {
  local coll="$1" id="$2" limit="${3:-1800}" t=0 status out
  out="$OUTDIR/aap-$coll-$id.txt"
  while :; do
    status=$(aap_raw GET "/$coll/$id/" | jq -r '.status')
    case "$status" in successful|failed|error|canceled) break ;; esac
    (( t >= limit )) && { echo "  timed out after ${limit}s (status: $status)"; return 1; }
    sleep 10; t=$((t + 10))
  done
  mkdir -p "$OUTDIR"
  aap_raw GET "/$coll/$id/stdout/?format=txt" > "$out" 2>/dev/null || true
  echo "  $coll $id: $status  (output: $out)"
  if [[ "$status" != successful ]]; then tail -25 "$out" | sed 's/^/    /'; return 1; fi
}

# aap_launch TEMPLATE_NAME: launch a job template, wait for it, return its result.
aap_launch() {
  local tid jid
  tid=$(aap_id job_templates "$1"); [[ -n "$tid" ]] || die "no job template '$1': run 'setup.sh aap' first"
  echo "== launch: $1"
  jid=$(aap_raw POST "/job_templates/$tid/launch/" '{}' | jq -r '.job')
  aap_wait jobs "$jid"
}
