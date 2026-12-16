#!/usr/bin/env bash
# Single-page imports, step 2-3: run a page generator, then pagecheck on what
# it wrote. No database connection: safe for the agent to run at any time.
#
# Usage: page-build.sh page-imports/App<APP>/pages/_generator/gen_page_<NNNNN>_<stamp>.py
#
# The generator (see page-imports/README.md) reads a committed export from
# page-imports/App<APP>/export/ and writes, next to its _generator folder:
#   page_<NNNNN>_<stamp>.sql              the changed page
#   page_<NNNNN>_<export stamp>_live.sql  the export unchanged (the revert file)
# It never overwrites a file. This script refuses if either file exists
# already, and when pagecheck finds a mistake it deletes the two files this
# run wrote, so you fix the GENERATOR (never the output) and run it again.
#
# pagecheck.py comes from the apex-page-gen skill. Looked for in order:
#   $PAGECHECK, tools/apex-page-gen/pagecheck.py, ~/.claude/skills/apex-page-gen/pagecheck.py
set -euo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO"
HELP="$REPO/scripts/page-import-check.py"
LOG="$REPO/tmp/page-imports.log"
mkdir -p tmp
log() { echo "$(date '+%F %T') build: $*" >> "$LOG"; }

GEN="${1:-}"
[[ -n "$GEN" && $# -eq 1 ]] || { echo "usage: page-build.sh page-imports/App<APP>/pages/_generator/gen_page_<NNNNN>_<stamp>.py" >&2; exit 2; }
[[ -f "$GEN" ]] || { echo "no such file: $GEN" >&2; exit 2; }
REL="$(realpath --relative-to="$REPO" "$GEN")"
[[ "$REL" =~ ^page-imports/App[0-9]+/pages/_generator/gen_pages?(_[0-9]{5})+_[0-9]{8}_[0-9]{4}\.py$ ]] \
  || { echo "REFUSED: $REL is not page-imports/App<APP>/pages/_generator/gen_page_<NNNNN>_<YYYYMMDD_HHMM>.py (several pages: gen_pages_<NNNNN>_<MMMMM>_<stamp>.py)" >&2; exit 2; }
PAGES="$(dirname "$(dirname "$REL")")"

find_pagecheck() {
  local c
  for c in "${PAGECHECK:-}" "$REPO/tools/apex-page-gen/pagecheck.py" "$HOME/.claude/skills/apex-page-gen/pagecheck.py"; do
    [[ -n "$c" && -f "$c" ]] && { echo "$c"; return 0; }
  done
  return 1
}
PC="$(find_pagecheck)" || { echo "REFUSED: pagecheck.py not found (set PAGECHECK=/path/to/pagecheck.py, or install the apex-page-gen skill)" >&2; exit 2; }

mapfile -t OUTS < <(python3 -I "$HELP" outputs "$REL")
[[ ${#OUTS[@]} -ge 2 ]] || { echo "REFUSED: cannot tell from $REL which files it writes (expect STAMP / LIVE_STAMP constants and f'page_NNNNN_{STAMP}.sql' names, as in page-imports/README.md)" >&2; exit 2; }
# The new page file must not exist. The revert (_live) file may: a second
# attempt from the same export shares it, and the generator keeps it only if
# it is byte-identical (checked again after the run).
KEEP=()
for f in "${OUTS[@]}"; do
  if [[ -e "$PAGES/$f" ]]; then
    if [[ "$f" == *_live.sql ]] && git ls-files --error-unmatch -- "$PAGES/$f" >/dev/null 2>&1; then
      KEEP+=("$PAGES/$f"); continue
    fi
    echo "REFUSED: $PAGES/$f exists already - page files are never overwritten. Make a new dated generator." >&2; exit 1
  fi
done

log "START $REL"
echo "== running $REL =="
if ! python3 -I "$REL"; then
  log "FAILED generator exited non-zero (nothing written, or see above)"
  echo "generator failed - read its message above. It writes nothing when the page has changed." >&2
  exit 1
fi

for f in "${KEEP[@]}"; do
  git diff --quiet -- "$f" || { echo "REFUSED: the generator changed the committed revert file $f - restore it (git checkout -- $f)" >&2; log "FAILED changed $f"; exit 1; }
done
NEW=(); LIVE=()
for f in "${OUTS[@]}"; do
  [[ -f "$PAGES/$f" ]] || { echo "REFUSED: the generator did not write $PAGES/$f" >&2; log "FAILED missing $f"; exit 1; }
  if [[ "$f" == *_live.sql ]]; then LIVE+=("$PAGES/$f"); else NEW+=("$PAGES/$f"); fi
done

# banners: install needs the generator's name; the human needs the schema
for f in "${NEW[@]}" "${LIVE[@]}"; do
  by="$(basename "$REL")"
  # a kept revert file was written by the first generator from that export
  [[ " ${KEEP[*]} " == *" $f "* ]] && by="gen_page"
  head -8 "$f" | grep -q "Written by $by" \
    || { echo "REFUSED: $f has no banner line 'Written by $by'" >&2; BAD=1; }
  head -8 "$f" | grep -qiE "install.* as [A-Za-z0-9_\$#]+" \
    || { echo "REFUSED: $f banner does not say which schema to install it as ('... as <SCHEMA>')" >&2; BAD=1; }
done

echo "== pagecheck $(basename "$PC") on the new page file(s) =="
if [[ -z "${BAD:-}" ]] && python3 -I "$PC" "${NEW[@]}"; then
  log "OK wrote ${NEW[*]} ${LIVE[*]}; pagecheck clean"
else
  rm -f "${NEW[@]}"
  for f in "${LIVE[@]}"; do [[ " ${KEEP[*]} " == *" $f "* ]] || rm -f "$f"; done
  log "FAILED pagecheck/banner; removed this run's output"
  echo "Fix the GENERATOR (never the output) and run page-build.sh again. This run's files were removed." >&2
  exit 1
fi

D="$REPO/$PAGES"
echo
echo "Built. Next:"
echo "  1. For each page, add the version to its page_<NNNNN>_versions.md (newest first): what changed"
echo "     and why, who asked, the Work Hub task, any migration it needs, then the two lines below."
for n in "${NEW[@]}"; do
  b="$(basename "$n")"; pg="${b:5:5}"; lv=""
  for l in "${LIVE[@]}"; do [[ "$(basename "$l")" == page_${pg}_* ]] && lv="$(basename "$l")"; done
  echo "     $PAGES/page_${pg}_versions.md:"
  echo "       - Install: \`@$D/$b\`"
  echo "       - Revert:  \`@$D/$lv\`"
done
echo "  2. Commit the generator, the page files and the versions file(s)."
echo "  3. Install each page file:"
for n in "${NEW[@]}"; do
  echo "       scripts/page-import.sh install $PAGES/$(basename "$n")"
  echo "       (agent: scripts/agent-run.sh pages-install $PAGES/$(basename "$n"))"
done
