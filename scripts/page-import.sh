#!/usr/bin/env bash
# Single-page imports: change one page without replacing the whole app.
# HUMAN-ONLY (it writes to the database). The agent uses
# `scripts/agent-run.sh pages-export|pages-install` while agent mode allows
# "pages". The method is in page-imports/README.md and RUNBOOK.md.
#
# Usage:
#   page-import.sh export  [-app ID] [-conn NAME] PAGE [PAGE...]
#       Exports each page (apex export -expComponents "PAGE:N" -skipExportDate)
#       to page-imports/App<ID>/export/f<ID>_page_<NNN>_<YYYYMMDD_HHMM>.sql.
#       Writes nothing else; never overwrites.
#   page-import.sh build   <gen_page_NNNNN_stamp.py>
#       = scripts/page-build.sh: run the generator, pagecheck the new file.
#   page-import.sh install [-conn NAME] [-force] <page_NNNNN_stamp.sql>
#       Refuses unless the page file, its revert file, its versions.md entry
#       and its generator are committed. Then:
#         drift check  the page in the database must still equal the export
#                      the generator started from (-force skips; humans only)
#         install      the file, as the stamped connection (parsing schema)
#         verify       see below
#         on failure   installs the revert (_live) file and verifies that
#   page-import.sh verify  [-conn NAME] <page file> [SINCE]
#       The checks install runs, on their own (SINCE = YYYYMMDDHH24MISS,
#       database time; default: the last hour by the database clock).
#   page-import.sh revert  [-conn NAME] <page_NNNNN_stamp.sql>
#       Installs that page file's revert (_live) file and verifies it.
#
# Verify = (1) the install returned no error, (2) every component the file
# creates is in apex_application_page_* with the expected type, and nothing
# else is, (3) the page opens: rendered inside the database for a test user
# (apex_session.create_session + wwv_flow.show; no password, the session is
# created for a name - set PAGE_CHECK_USER to change it), and (4) no
# apex_workspace_activity_log errors for the page since the install.
# Opening the page runs its before-header processes, as a real visit would.
#
# Target: page-imports/target.conf when it exists (app=, conn=, schema=; for
# repos whose imports go to another app than push.sh's, e.g. production when
# push.sh serves a working copy), otherwise the stamped connection and app
# (like push.sh). The app id is read from the page file and must match its
# page-imports/App<ID> folder. Agent mode ignores target.conf: it always
# uses the stamped dev connection and app.
# Every step is appended to tmp/page-imports.log.
#
# Everything lives in main(), called on the LAST line (see agent-run.sh).
set -euo pipefail

main() {
  command -v sql >/dev/null 2>&1 || PATH="$HOME/sqlcl/bin:$PATH"
  REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  cd "$REPO"
  CONN="__CONN__"
  APP_ID="__APP_ID__"
  SCHEMA="__SCHEMA__"
  HELP="$REPO/scripts/page-import-check.py"
  LOG="$REPO/tmp/page-imports.log"
  WORK="$REPO/tmp/page-import"
  CHECK_USER="${PAGE_CHECK_USER:-PAGE_IMPORT_CHECK}"
  AGENT=0; FORCE=0
  mkdir -p tmp "$WORK"
  load_target || return 2

  local cmd="${1:-}"; shift || true
  # -agent is passed by agent-run.sh only: fixed connection and app, no -force
  local args=()
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -agent) AGENT=1 ;;
      -force) FORCE=1 ;;
      -app)   shift; APP_ID="${1:-}" ;;
      -conn)  shift; CONN="${1:-}" ;;
      *) args+=("$1") ;;
    esac
    shift
  done
  if [[ $AGENT -eq 1 ]]; then
    CONN="__CONN__"; APP_ID="__APP_ID__"   # never target.conf: the agent's target is fixed
    [[ $FORCE -eq 0 ]] || { echo "REFUSED: -force is human-only" >&2; return 2; }
  fi
  [[ "$CONN" =~ ^[A-Za-z0-9_.$#@-]{1,128}$ ]] || { echo "invalid connection name: $CONN" >&2; return 2; }
  [[ "$APP_ID" =~ ^[0-9]+$ ]] || { echo "invalid app id: $APP_ID" >&2; return 2; }

  exec 9>"$REPO/tmp/.page-import.lock"
  flock -n 9 || { echo "another page-import.sh is still running" >&2; return 1; }

  case "$cmd" in
    export)  do_export "${args[@]}" ;;
    build)   bash "$REPO/scripts/page-build.sh" "${args[@]}" ;;
    install) do_install "${args[@]}" ;;
    verify)  do_verify_cmd "${args[@]}" ;;
    revert)  do_revert "${args[@]}" ;;
    *) sed -n '2,40p' "$0" | sed 's/^# \{0,1\}//' >&2; return 2 ;;
  esac
}

# page-imports/target.conf: key=value lines (app, conn, schema), # comments
load_target() {
  T_APP="$APP_ID"; T_CONN="$CONN"; T_SCHEMA="$SCHEMA"
  local f="$REPO/page-imports/target.conf" k v
  [[ -f "$f" ]] || return 0
  while IFS='=' read -r k v; do
    k="${k//[[:space:]]/}"; v="${v%%#*}"; v="${v//[[:space:]]/}"
    case "$k" in
      ''|\#*) ;;
      app)    T_APP="$v" ;;
      conn)   T_CONN="$v" ;;
      schema) T_SCHEMA="$v" ;;
      *) echo "page-imports/target.conf: unknown key '$k' (app, conn, schema)" >&2; return 1 ;;
    esac
  done < "$f"
  [[ "$T_APP" =~ ^[0-9]+$ && "$T_CONN" =~ ^[A-Za-z0-9_.$#@-]{1,128}$ && "$T_SCHEMA" =~ ^[A-Za-z0-9_$#]{1,128}$ ]] \
    || { echo "page-imports/target.conf: app must be a number, conn and schema plain names" >&2; return 1; }
  APP_ID="$T_APP"; CONN="$T_CONN"; SCHEMA="$T_SCHEMA"
}

log() { echo "$(date '+%F %T') ${AGENT_TAG:-}$*" >> "$LOG"; }
say() { echo "$*"; log "$*"; }

sqlrun() {  # stdin = script; runs it as $CONN, output to stdout
  sql -S -name "$CONN" 2>&1
}

committed() {  # every path tracked and unchanged
  local p rel bad=0
  for p in "$@"; do
    rel="$(realpath --relative-to="$REPO" "$p")"
    if ! git ls-files --error-unmatch -- "$rel" >/dev/null 2>&1; then
      echo "REFUSED: $rel is not committed" >&2; bad=1
    elif ! git diff --quiet HEAD -- "$rel"; then
      echo "REFUSED: $rel has uncommitted edits" >&2; bad=1
    fi
  done
  return $bad
}

page_file_ok() {  # $1 = page file; sets FILE_APP FILE_PAGE PAGES_DIR
  local f="$1" rel
  [[ -f "$f" ]] || { echo "no such file: $f" >&2; return 2; }
  rel="$(realpath --relative-to="$REPO" "$f")"
  [[ "$rel" =~ ^page-imports/App([0-9]+)/pages/page_([0-9]{5})_[0-9]{8}_[0-9]{4}(_live)?\.sql$ ]] \
    || { echo "REFUSED: $rel is not page-imports/App<ID>/pages/page_<NNNNN>_<YYYYMMDD_HHMM>.sql" >&2; return 2; }
  local dir_app="${BASH_REMATCH[1]}" name_page="$((10#${BASH_REMATCH[2]}))"
  read -r FILE_APP FILE_PAGE < <(python3 -I "$HELP" meta "$f")
  [[ "$FILE_APP" == "$dir_app" ]] || { echo "REFUSED: $rel installs into app $FILE_APP, but sits in App$dir_app" >&2; return 2; }
  [[ "$FILE_PAGE" == "$name_page" ]] || { echo "REFUSED: $rel holds page $FILE_PAGE, its name says $name_page" >&2; return 2; }
  if [[ $AGENT -eq 1 && "$FILE_APP" != "$APP_ID" ]]; then
    echo "REFUSED: agent mode installs into app $APP_ID only ($rel is for app $FILE_APP)" >&2; return 2
  fi
  PAGES_DIR="$(dirname "$rel")"
}

# ---- export --------------------------------------------------------------------
do_export() {
  [[ $# -ge 1 ]] || { echo "usage: page-import.sh export [-app ID] PAGE [PAGE...]" >&2; return 2; }
  local p stamp dir stage script="" out f target made=()
  for p in "$@"; do [[ "$p" =~ ^[0-9]+$ ]] || { echo "not a page number: $p" >&2; return 2; }; done
  stamp="$(date +%Y%m%d_%H%M)"
  dir="page-imports/App$APP_ID/export"
  for p in "$@"; do
    target="$dir/f${APP_ID}_page_$(printf %03d "$p")_$stamp.sql"
    [[ -e "$target" ]] && { echo "REFUSED: $target exists (one export per page per minute; never overwritten)" >&2; return 1; }
  done
  stage="$WORK/export"; rm -rf "$stage"; mkdir -p "$stage" "$dir"
  for p in "$@"; do
    script+="apex export -applicationid $APP_ID -expComponents \"PAGE:$p\" -skipExportDate -dir \"$stage\""$'\n'
  done
  say "EXPORT app $APP_ID pages $* via $CONN"
  out="$(printf 'whenever sqlerror exit failure\n%sexit\n' "$script" | sqlrun)" || true
  echo "$out" >> "$LOG"
  for p in "$@"; do
    f="$stage/f${APP_ID}_page_$p.sql"
    if [[ ! -s "$f" ]] || ! grep -q -- "--     PAGE: $p\$" "$f"; then
      echo "$out" >&2
      say "FAILED export of page $p (no f${APP_ID}_page_$p.sql) - nothing written for it"
      return 1
    fi
  done
  for p in "$@"; do
    target="$dir/f${APP_ID}_page_$(printf %03d "$p")_$stamp.sql"
    mv "$stage/f${APP_ID}_page_$p.sql" "$target"
    made+=("$target")
  done
  say "OK exported: ${made[*]}"
  printf '%s\n' "${made[@]}"
  echo
  echo "Next: copy the newest generator for the page (or start one, page-imports/README.md) to"
  echo "  page-imports/App$APP_ID/pages/_generator/gen_page_<NNNNN>_<YYYYMMDD_HHMM>.py"
  echo "reading the export above, then: scripts/page-build.sh <generator>"
}

# ---- verify --------------------------------------------------------------------
# verify <file> <since> : 0 = all good; prints what it found
do_verify() {
  local f="$1" since="$2" out rc=0 open errs auth
  python3 -I "$HELP" expect "$f" > "$WORK/expected.txt"
  {
    python3 -I "$HELP" sql-components "$FILE_APP" "$FILE_PAGE"
    python3 -I "$HELP" sql-open "$FILE_APP" "$FILE_PAGE" "$CHECK_USER"
    python3 -I "$HELP" sql-errors "$FILE_APP" "$FILE_PAGE" "$since"
    echo "exit"
  } > "$WORK/verify.sql"
  out="$(sqlrun < "$WORK/verify.sql")" || true
  echo "$out" >> "$LOG"
  grep '^C|' <<< "$out" > "$WORK/actual.txt" || true
  if grep -qE '(^|\s)(ORA|PLS|SP2)-[0-9]{4,5}' <<< "$(grep -v -E '^(C|OPEN|ERR)\|' <<< "$out")"; then
    echo "verify: the check queries failed:"; grep -E '(ORA|PLS|SP2)-' <<< "$out" | head -5 | sed 's/^/  /'
    return 1
  fi
  python3 -I "$HELP" compare "$WORK/expected.txt" "$WORK/actual.txt" || rc=1
  open="$(grep -m1 '^OPEN|' <<< "$out" || true)"
  case "$open" in
    OPEN\|rendered\|*) echo "open: page $FILE_PAGE rendered for $CHECK_USER (${open##*|})" ;;
    OPEN\|raised\|*)   echo "open: FAILED - rendering raised: ${open#OPEN|raised|}"; rc=1 ;;
    *)                 echo "open: FAILED - no result from the open check"; rc=1 ;;
  esac
  errs="$(grep '^ERR|' <<< "$out" || true)"
  # the test user is nobody: a page behind an authorization scheme refuses it.
  # That is not a broken page, so it is reported, not failed on.
  auth="$(grep -iE "^ERR\|[^|]*\|$CHECK_USER\|.*(not authorized|insufficient privileges|authorization|access denied by (application|page) security check)" <<< "$errs" || true)"
  [[ -n "$auth" ]] && { echo "open: NOTE - the page needs an authorization the test user does not have; open it yourself to see it:"; sed 's/^ERR|/  /' <<< "$auth" | cut -c1-300; }
  errs="$(grep -v -F -x -f <(printf '%s\n' "$auth") <<< "$errs" | grep . || true)"
  if [[ -n "$errs" ]]; then
    echo "activity log: $(wc -l <<< "$errs") error(s) on page $FILE_PAGE since $since:"
    sed 's/^ERR|/  /' <<< "$errs" | cut -c1-400
    rc=1
  else
    echo "activity log: no errors on page $FILE_PAGE since $since"
  fi
  return $rc
}

db_now() {  # database time (the activity log's clock), optionally $1 minutes ago
  local back="${1:-0}"
  [[ "$back" =~ ^[0-9]+$ ]] || back=0
  printf "set heading off feedback off pagesize 0\nselect 'NOW|' || to_char(sysdate - %s/1440, 'YYYYMMDDHH24MISS') from dual;\nexit\n" "$back" \
    | sqlrun | grep -oP '^NOW\|\K[0-9]{14}' | head -1 || true
}

do_verify_cmd() {
  [[ $# -ge 1 && $# -le 2 ]] || { echo "usage: page-import.sh verify <page file> [SINCE]" >&2; return 2; }
  page_file_ok "$1" || return $?
  local since="${2:-}"
  if [[ -z "$since" ]]; then since="$(db_now 60)"; fi
  [[ "$since" =~ ^[0-9]{14}$ ]] || { echo "SINCE must be YYYYMMDDHH24MISS" >&2; return 2; }
  log "VERIFY $1 since $since"
  if do_verify "$1" "$since"; then say "VERIFY OK $1"; else say "VERIFY FAILED $1"; return 1; fi
}

# ---- install -------------------------------------------------------------------
sql_install() {  # $1 file -> 0 when the import ran clean
  local f="$1" out rc=0
  out="$(printf 'whenever sqlerror exit failure\n@"%s"\nexit\n' "$(realpath "$f")" | sqlrun)" || rc=$?
  echo "$out" >> "$LOG"
  if [[ $rc -ne 0 ]] || grep -qE '(^|\s)(ORA|PLS|SP2)-[0-9]{4,5}|^Error starting at' <<< "$out" \
     || ! grep -q '\.\.\.done' <<< "$out"; then
    echo "$out" | grep -E '(ORA|PLS|SP2)-[0-9]|^Error' | head -8 | sed 's/^/  /'
    [[ $rc -ne 0 ]] && echo "  (SQLcl exit code $rc)"
    return 1
  fi
  return 0
}

print_lines() {
  echo "  Install: @$(realpath "$1")"
  echo "  Revert:  @$(realpath "$2")"
}

do_install() {
  [[ $# -eq 1 ]] || { echo "usage: page-import.sh install <page-imports/App<ID>/pages/page_NNNNN_stamp.sql>" >&2; return 2; }
  local f="$1" rev gen live_body now t_rev drift_out cur
  page_file_ok "$f" || return $?
  [[ "$f" != *_live.sql ]] || { echo "REFUSED: that is a revert file - use: page-import.sh revert <the new page file>" >&2; return 2; }
  rev="$(python3 -I "$HELP" revert-for "$f")" || return 2
  [[ -f "$rev" ]] || { echo "REFUSED: revert file $rev (from the versions entry) does not exist" >&2; return 2; }
  gen="$(python3 -I "$HELP" generator-for "$f")" || return 2
  committed "$f" "$rev" "$gen" "$(dirname "$f")/page_$(basename "$f" | cut -c6-10)_versions.md" || return 1

  log "INSTALL START $f (app $FILE_APP page $FILE_PAGE, $CONN, HEAD $(git rev-parse --short HEAD))"
  echo "== app $FILE_APP page $FILE_PAGE via $CONN =="
  print_lines "$f" "$rev"

  # ---- drift: the page in the database must still be the export the generator read
  echo "== drift check: exporting page $FILE_PAGE to compare with the revert file =="
  rm -rf "$WORK/drift"; mkdir -p "$WORK/drift"
  drift_out="$(printf 'set heading off feedback off pagesize 0\nselect %s from dual;\napex export -applicationid %s -expComponents "PAGE:%s" -skipExportDate -dir "%s"\nexit\n' \
    "'NOW|' || to_char(sysdate, 'YYYYMMDDHH24MISS')" "$FILE_APP" "$FILE_PAGE" "$WORK/drift" | sqlrun)" || true
  echo "$drift_out" >> "$LOG"
  now="$(grep -oP '^NOW\|\K[0-9]{14}' <<< "$drift_out" | head -1 || true)"
  [[ -n "$now" ]] || { say "FAILED: could not reach the database as $CONN - nothing installed"; echo "$drift_out" | tail -5 >&2; return 1; }
  cur="$WORK/drift/f${FILE_APP}_page_${FILE_PAGE}.sql"
  [[ -s "$cur" ]] || { say "FAILED: drift-check export of page $FILE_PAGE failed - nothing installed"; return 1; }
  if ! cmp -s <(python3 -I "$HELP" body "$rev") "$cur"; then
    if [[ $FORCE -eq 1 ]]; then
      say "DRIFT ignored (-force): page $FILE_PAGE changed since the export"
    else
      say "REFUSED: page $FILE_PAGE changed in the database since the export the generator read - installing would erase that."
      diff <(python3 -I "$HELP" body "$rev") "$cur" | head -20 | sed 's/^/    /'
      echo "Next: page-import.sh export $FILE_PAGE, a new dated generator from that export, build, commit, install." >&2
      return 1
    fi
  else
    echo "no changes to page $FILE_PAGE since the export."
  fi

  # ---- install + verify
  echo "== installing $(basename "$f") =="
  if sql_install "$f"; then
    log "import OK $f"
    echo "== verifying =="
    if do_verify "$f" "$now"; then
      say "INSTALLED and verified: $f"
      echo
      echo "Done. Lines used:"; print_lines "$f" "$rev"
      if [[ "$FILE_APP" == "__APP_ID__" ]]; then
        echo "Next: pull (agent: agent-run.sh pull) so apex/ matches what the import put in, then commit."
      else
        echo "Next: apex/ tracks app __APP_ID__, not $FILE_APP, so a pull won't show this change. Bring it across"
        echo "      to __APP_ID__ before its next push or promote (see CLAUDE.md), then pull and commit."
      fi
      return 0
    fi
    say "VERIFY FAILED after install: $f"
  else
    say "IMPORT FAILED: $f"
  fi

  # ---- automatic revert
  echo "== reverting: installing $(basename "$rev") =="
  t_rev="$(db_now)"; t_rev="${t_rev:-$now}"
  if sql_install "$rev"; then
    echo "== verifying the revert =="
    if do_verify "$rev" "$t_rev"; then
      say "REVERTED and verified: page $FILE_PAGE is back to $(basename "$rev")"
    else
      say "REVERTED but the revert did not verify cleanly: read the output above and check page $FILE_PAGE now"
    fi
  else
    say "REVERT FAILED: $rev did not install - page $FILE_PAGE may be half-changed. Install the revert line by hand NOW."
  fi
  echo; echo "Lines used:"; print_lines "$f" "$rev"
  return 1
}

do_revert() {
  [[ $# -eq 1 ]] || { echo "usage: page-import.sh revert <page_NNNNN_stamp.sql>" >&2; return 2; }
  local f="$1" rev now
  page_file_ok "$f" || return $?
  rev="$(python3 -I "$HELP" revert-for "$f")" || return 2
  committed "$rev" || return 1
  now="$(db_now)"; [[ -n "$now" ]] || { say "FAILED: could not reach the database as $CONN"; return 1; }
  log "REVERT START $rev (for $f)"
  print_lines "$f" "$rev"
  if sql_install "$rev" && do_verify "$rev" "$now"; then
    say "REVERTED and verified: $rev"
  else
    say "REVERT FAILED or did not verify: $rev"; return 1
  fi
}

main "$@"; exit $?
