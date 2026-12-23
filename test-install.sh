#!/usr/bin/env bash
#
# Regression tests for the offline install path in install.sh.
#
#   ./test-install.sh
#
# Needs no Docker, no bundle and no network: it lifts the real code out of
# install.sh and runs it against fixtures. Both bugs it covers shipped in a
# bundle that built cleanly and could not be installed from, so the point is to
# fail here rather than on a node with no connection.
#
# Exits non-zero if any assertion fails.
set -uo pipefail
cd "$(dirname "$0")"

INSTALL_SH="${INSTALL_SH:-install.sh}"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

pass=0; fail=0
ok()   { pass=$((pass+1)); printf '  ok    %s\n' "$1"; }
bad()  { fail=$((fail+1)); printf '  FAIL  %s\n' "$1"; }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (expected $2, got $3)"; fi; }

printf 'Offline install tests against %s\n' "$INSTALL_SH"

# ---------------------------------------------------------------------------
# 1. model_present(): does the model-presence check agree with what `ollama
#    list` actually prints? It prints tagged names, so a bare model name from
#    the workflow is never in it literally. A prefix match looked right and
#    reported a correctly restored bundle as missing its own model.
printf '\nmodel_present()\n'

FN="$(sed -n '/^model_present() {$/,/^}$/p' "$INSTALL_SH")"
if [ -z "$FN" ]; then
  bad "could not extract model_present() from $INSTALL_SH"
else
  eval "$FN"
  FIXTURE=""
  # Stands in for the `docker compose exec ... ollama list` inside the function.
  docker() { printf '%s' "$FIXTURE"; }

  HDR='NAME               ID              SIZE      MODIFIED'
  present() { if model_present; then echo present; else echo absent; fi; }

  TRIAGE_MODEL=llama3.1
  FIXTURE="$HDR
llama3.1:latest    42182419e950    4.7 GB    2 days ago
"
  check "a bare workflow model name matches its :latest row" present "$(present)"

  TRIAGE_MODEL=llama3.1:8b
  FIXTURE="$HDR
llama3.1:8b        42182419e950    4.7 GB    2 days ago
"
  check "an explicitly tagged name matches its own row" present "$(present)"

  TRIAGE_MODEL=llama3.1
  FIXTURE="$HDR
mistral:latest     aaaaaaaaaaaa    4.1 GB    2 days ago
"
  check "a different model is not a match" absent "$(present)"

  TRIAGE_MODEL=llama3
  FIXTURE="$HDR
llama3.1:latest    42182419e950    4.7 GB    2 days ago
"
  check "a prefix of another model is not a match" absent "$(present)"

  TRIAGE_MODEL=llama3.1
  FIXTURE="$HDR
"
  check "an empty model list is not a match" absent "$(present)"

  FIXTURE=""
  check "no output at all is not a match" absent "$(present)"

  unset -f docker
fi

# ---------------------------------------------------------------------------
# 2. The bundle restore pipeline, run for real on a fixture archive built the
#    way scripts/make-offline-bundle.sh builds the model tarball. gunzip has
#    already decompressed the stream by the time tar sees it, so asking tar to
#    decompress again fails with "stdin: not in gzip format".
printf '\nbundle restore pipeline\n'

mkdir -p "$WORK/src/models/manifests/registry.ollama.ai/library/llama3.1"
echo fixture > "$WORK/src/models/manifests/registry.ollama.ai/library/llama3.1/latest"
echo blob > "$WORK/src/models/blob-sha256-test"

# Same command shape as make-offline-bundle.sh: tar -czf - -C <dir> .
tar -czf "$WORK/bundle.tar.gz" -C "$WORK/src" . \
  || bad "could not build the fixture bundle"

# The restore command lifted out of install.sh, with the container prefix and
# the container path swapped for local equivalents. If the flags in install.sh
# regress, this regresses with them.
RESTORE="$(grep -A1 'gunzip -c "\$BUNDLE/ollama-models.tar.gz"' "$INSTALL_SH" | tail -n1)"
case "$RESTORE" in
  *'tar -xf -'*) ok "install.sh restores with 'tar -xf' (not -xzf)" ;;
  *)             bad "unexpected restore command in $INSTALL_SH: $RESTORE" ;;
esac

mkdir -p "$WORK/dest"
if gunzip -c "$WORK/bundle.tar.gz" | tar -xf - -C "$WORK/dest" 2>"$WORK/err"; then
  ok "gunzip -c | tar -xf restores the archive"
else
  bad "gunzip -c | tar -xf failed: $(cat "$WORK/err")"
fi

if [ -f "$WORK/dest/models/manifests/registry.ollama.ai/library/llama3.1/latest" ]; then
  ok "the restored tree has the model manifest ollama reads at startup"
else
  bad "the model manifest is missing from the restored tree"
fi

# Locks in the reason for the flag: the old command genuinely cannot work.
if gunzip -c "$WORK/bundle.tar.gz" | tar -xzf - -C "$WORK/dest" 2>/dev/null; then
  bad "gunzip -c | tar -xzf unexpectedly succeeded; the -xf flag may no longer matter"
else
  ok "gunzip -c | tar -xzf still fails, which is why -xf is required"
fi

# ---------------------------------------------------------------------------
# 4. Step 8 has to retry, not post once. n8n answers /healthz before it registers
#    the production webhook, so a single POST races the restart in step 7 and
#    reports a working node as broken — which is exactly what the first real
#    air-gapped install did.
printf '\nsmoke test retry\n'

LOOP="$(sed -n '/^  RESPONSE=""$/,/^  done$/p' "$INSTALL_SH")"
if [ -z "$LOOP" ]; then
  bad "could not extract the smoke-test retry loop from $INSTALL_SH"
else
  # The loop captures curl in a command substitution, which is a subshell, so the
  # call count has to live in a file to survive.
  sleep() { :; }   # otherwise the give-up path takes 90 real seconds
  SMOKE_BODY='{}'
  CURL_SUCCEED_ON=0
  curl() {
    n=$(( $(cat "$WORK/calls") + 1 ))
    echo "$n" > "$WORK/calls"
    if [ "$CURL_SUCCEED_ON" -ne 0 ] && [ "$n" -ge "$CURL_SUCCEED_ON" ]; then
      printf '{"status":"received","id":"1"}'
    else
      printf 'Cannot POST /webhook/sos-intake'
    fi
  }
  calls() { cat "$WORK/calls"; }

  echo 0 > "$WORK/calls"; CURL_SUCCEED_ON=1
  eval "$LOOP"
  check "a webhook ready immediately is posted to once" 1 "$(calls)"
  case "$RESPONSE" in *received*) ok "...and is reported as success" ;; *) bad "a ready webhook was not reported as success" ;; esac

  echo 0 > "$WORK/calls"; CURL_SUCCEED_ON=4
  eval "$LOOP"
  check "a webhook that registers late is waited for, not failed" 4 "$(calls)"
  case "$RESPONSE" in *received*) ok "...and is still reported as success" ;; *) bad "a late webhook was reported as failure" ;; esac

  echo 0 > "$WORK/calls"; CURL_SUCCEED_ON=0
  eval "$LOOP"
  check "a webhook that never answers is given up on" 30 "$(calls)"
  case "$RESPONSE" in *received*) bad "success reported with no working webhook" ;; *) ok "...and is not reported as success" ;; esac

  unset -f curl sleep calls
fi

# ---------------------------------------------------------------------------
# 5. A deploy script that reports success it did not verify is worse than one
#    that fails loudly. The first real air-gapped install printed "Deployment
#    complete" and exited 0 with the intake path broken.
printf '\nhonest exit status\n'

GUARD="$(sed -n '/SMOKE_OK" = "0"/,/^fi$/p' "$INSTALL_SH")"
case "$GUARD" in
  *"exit 1"*) ok "a failed smoke test exits non-zero" ;;
  *)          bad "nothing makes a failed smoke test exit non-zero" ;;
esac
case "$GUARD" in
  *INCOMPLETE*) ok "...and says so instead of printing the success banner" ;;
  *)            bad "the failure path does not distinguish itself from success" ;;
esac
if grep -q 'SMOKE_OK=1' "$INSTALL_SH"; then
  ok "success is recorded only on a response, not assumed"
else
  bad "SMOKE_OK is never set on success"
fi

# The same guard, run for real: extracted, given each outcome, and judged on its
# exit status and on whether it names the half that is broken.
guard() { ( SMOKE_OK="$1"; DASHBOARD_OK="$2"; eval "$GUARD"; exit 0 ) > "$WORK/banner" 2>&1; echo $?; }
says()  { if grep -q "$1" "$WORK/banner"; then echo yes; else echo no; fi; }

check "intake and dashboard both up is a success" 0 "$(guard 1 1)"
check "an untested intake (no curl) does not fail the install" 0 "$(guard skipped 1)"
check "a dead dashboard exits non-zero" 1 "$(guard 1 0)"
check "...and names the dashboard" yes "$(says DASHBOARD)"
check "...without blaming intake, which works" no "$(says INTAKE)"
check "a dead dashboard is not excused by a missing curl" 1 "$(guard skipped 0)"
check "dead intake exits non-zero" 1 "$(guard 0 1)"
check "...without blaming the dashboard" no "$(says DASHBOARD)"

# ---------------------------------------------------------------------------
# 5b. The dashboard wait. Intake never touches NocoDB, so a crash-looping
#     dashboard went unnoticed behind a success banner.
printf '\ndashboard check\n'

WAIT="$(sed -n '/^dashboard_answers() {$/,/^}$/p; /^DASHBOARD_OK=0$/,/^done$/p' "$INSTALL_SH")"
if [ -z "$WAIT" ]; then
  bad "could not extract the dashboard wait from $INSTALL_SH"
else
  sleep() { :; }
  UP_ON=0
  docker() {
    n=$(( $(cat "$WORK/calls") + 1 )); echo "$n" > "$WORK/calls"
    [ "$UP_ON" -ne 0 ] && [ "$n" -ge "$UP_ON" ]
  }
  wait_for() { echo 0 > "$WORK/calls"; UP_ON="$1"; eval "$WAIT" >/dev/null; echo "$DASHBOARD_OK after $(cat "$WORK/calls")"; }

  check "a dashboard already up is asked once" "1 after 1" "$(wait_for 1)"
  check "a slow dashboard is waited for" "1 after 9" "$(wait_for 9)"
  check "a dashboard that never answers is given up on" "0 after 60" "$(wait_for 0)"
  unset -f docker sleep wait_for
fi

# ---------------------------------------------------------------------------
# 5c. Which Ollama image a node runs. The bundle's slim build is used only when it
#     is really loaded and is the version compose pins; a stale choice in .env
#     would hold a node on an old version without saying so.
printf '\nollama image choice\n'

FN="$(sed -n '/^select_ollama_image() {$/,/^}$/p' "$INSTALL_SH")"
if [ -z "$FN" ]; then
  bad "could not extract select_ollama_image() from $INSTALL_SH"
else
  eval "$FN"
  LOADED=""
  docker() { [ "$3" = "$LOADED" ]; }   # docker image inspect <name>
  choose() {  # <pinned> <loaded image> <.env line>
    ( cd "$WORK" || exit 1
      PINNED_OLLAMA="$1"; LOADED="$2"
      printf 'NODE_IP=10.0.0.1\n%s\nPOSTGRES_PASSWORD=keep\n' "$3" > .env
      select_ollama_image; select_ollama_image
      [ "$(grep -cE '^(NODE_IP=10.0.0.1|POSTGRES_PASSWORD=keep)$' .env)" = 2 ] || echo "LOST SETTINGS"
      sed -n 's/^OLLAMA_IMAGE=//p' .env )
  }
  check "no bundle means the official image" "" "$(choose ollama/ollama:2 '' '')"
  check "a loaded slim image is used" triage-ollama-slim:2 "$(choose ollama/ollama:2 triage-ollama-slim:2 '')"
  check "a slim image of another version is not" "" "$(choose ollama/ollama:2 triage-ollama-slim:1 '')"
  check "a stale choice is dropped when the pin moves" "" "$(choose ollama/ollama:2 triage-ollama-slim:1 OLLAMA_IMAGE=triage-ollama-slim:1)"
  check "...or replaced, when the new one is loaded" triage-ollama-slim:2 "$(choose ollama/ollama:2 triage-ollama-slim:2 OLLAMA_IMAGE=triage-ollama-slim:1)"
  check "an operator's own image is left alone" my/ollama:9 "$(choose ollama/ollama:2 triage-ollama-slim:2 OLLAMA_IMAGE=my/ollama:9)"
  unset -f docker choose
fi

PIN="$(sed -nE 's/.*image: \$\{OLLAMA_IMAGE:-(.+)\}.*/\1/p' docker-compose.yml)"
BASE="$(awk '/^FROM ollama\/ollama:/ {print $2; exit}' ollama/Dockerfile)"
check "the slim build starts from the version compose pins" "$PIN" "${BASE%@sha256:*}"
case "$BASE" in
  *@sha256:????????????????????????????????????????????????????????????????) ok "...pinned by digest, not just by tag" ;;
  *) bad "ollama/Dockerfile does not pin its base by digest: $BASE" ;;
esac

# ---------------------------------------------------------------------------
# 6. Git Bash rewrites container-internal paths. It silently sent the step 5
#    model restore to C:/Program Files/Git/root/.ollama, and separately sent the
#    eval harness to a module path that did not exist, so the suite exited
#    without running a single case. Any script handing docker an absolute
#    container path needs the guard — check all of them, not just whichever one
#    broke most recently.
printf '\nwindows path guard\n'

UNGUARDED=""
CHECKED=0
for f in $(find . -name '*.sh' -not -path './.git/*' | sort); do
  grep -qE 'docker (compose )?(exec|run)[^|]*( |=)/[a-zA-Z]' "$f" || continue
  CHECKED=$((CHECKED+1))
  if grep -q '^export MSYS_NO_PATHCONV=1' "$f"; then
    ok "${f#./} guards against Git Bash path rewriting"
  else
    bad "${f#./} hands docker an absolute container path with no MSYS_NO_PATHCONV"
    UNGUARDED="$UNGUARDED ${f#./}"
  fi
done
if [ "$CHECKED" -eq 0 ]; then
  bad "found no scripts passing container paths to docker; the check has stopped checking"
fi

# ---------------------------------------------------------------------------
# 3. Both scripts must read the model name from the same place, or a bundle can
#    be built for one model and verified against another.
printf '\nmodel name source\n'

EXPR='DEFAULT_MODEL'
a="$(grep -c "$EXPR" install.sh)"
b="$(grep -c "$EXPR" scripts/make-offline-bundle.sh)"
if [ "$a" -ge 1 ] && [ "$b" -ge 1 ]; then
  ok "install.sh and make-offline-bundle.sh both read $EXPR from the workflow"
else
  bad "the two scripts no longer agree on where the model name comes from"
fi

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
