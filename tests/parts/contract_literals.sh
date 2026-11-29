#!/usr/bin/env bash
# Contract literals: the strings that scripts, the verifier and tests match byte for byte must agree across
# three layers: (1) the table in CLAUDE.md, (2) the parsers that read them, (3) the instructions that tell an
# agent to write them. Rewording one in any layer empties that layer and the failure names it.
. "$(dirname "${BASH_SOURCE[0]}")/_lib.sh"

# One row = table literal | needle the parser uses (empty = same as the literal) | parser paths (files or
# directories, space separated) | agent fragments ("<file>=<fixed string>" joined by ";;", "-" = none)
LEDGER_FRAGMENT='workflows/orchestration.js=`Target / Reason / Method / Side effects`;;agents/boot-flow-fixer.md=Target / Reason / Method / **Side effects**'
META_FRAGMENT='workflows/orchestration.js=`- Meta: kind=…; mark=…; scope=…; derivation=…`;;agents/boot-flow-fixer.md=- Meta: kind=P; mark=F; scope=A; derivation=semi'
PROVENANCE=scripts/verify/provenance
LEDGER_PARSERS="scripts/repair/check_repair.sh $PROVENANCE scripts/verify/verify.py"
LITERAL_ROWS='Target||'"$LEDGER_PARSERS"'|'"$LEDGER_FRAGMENT"';;agents/boot-flow-fixer.md=Target / Reason / Method that talk about verification
Reason||scripts/repair/check_repair.sh '"$PROVENANCE"'|'"$LEDGER_FRAGMENT"';;agents/boot-flow-fixer.md=in the entry'"'"'s Reason
Method||'"$LEDGER_PARSERS"'|'"$LEDGER_FRAGMENT"';;agents/boot-flow-fixer.md=Target / Reason / Method that talk about verification
Side effects|[Ss]ide|'"$LEDGER_PARSERS"'|'"$LEDGER_FRAGMENT"';;workflows/orchestration.js=The Side effects field is never empty;;agents/boot-flow-fixer.md=the Side effects field names what
Known side effects|Known|'"$LEDGER_PARSERS"'|-
Meta||'"$PROVENANCE"'|'"$META_FRAGMENT"'
kind|"kind"|'"$PROVENANCE"'|'"$META_FRAGMENT"';;workflows/orchestration.js=a patch entry `kind=P`;;agents/boot-flow-fixer.md=or kind=M
mark|"mark"|'"$PROVENANCE"'|'"$META_FRAGMENT"';;agents/boot-flow-fixer.md=with **mark F**
scope|"scope"|'"$PROVENANCE"'|'"$META_FRAGMENT"'
derivation|"derivation"|'"$PROVENANCE"'|'"$META_FRAGMENT"'
basis|"basis"|'"$PROVENANCE"'|-
(none recorded)|none\s+recorded|'"$PROVENANCE"'|workflows/orchestration.js=never `(none recorded)`;;agents/boot-flow-fixer.md=never `(none recorded)`
## Boot Hangs|Boot Hangs|scripts/analysis/count_new_findings.py|-
Signature|"signature"|scripts/analysis/count_new_findings.py scripts/analysis/rotate_analysis.py|-
Change to try||workflows/orchestration.js|-
### Iteration N re-analysis|re-analysis|scripts/analysis/rotate_analysis.py|-
undetermined||'"$PROVENANCE"' scripts/analysis/boot_stages.py workflows/orchestration.js|-
Address windows||'"$PROVENANCE"' scripts/analysis/rotate_analysis.py scripts/verify/verify.py workflows/orchestration.js|-
VERIFIED (provenance checks passed)||'"$PROVENANCE"' workflows/orchestration.js|-
N verification bypasses|verification bypass%s|'"$PROVENANCE"'|-
verify_ok: reached_bypassed||'"$PROVENANCE"' workflows/orchestration.js|-
UNVERIFIED (provenance checks failed)||'"$PROVENANCE"'|-
early-kernel (verify_ok bypassed: N)|(verify_ok bypassed: ${|workflows/orchestration.js|-
banner not observed||scripts/run/memory_log_observer.py workflows/orchestration.js|-
not proven||scripts/verify/verify.py|-
firmware verification not proven||'"$PROVENANCE"' workflows/orchestration.js|-
Bypass withdrawn||scripts/repair/revert_repair.sh workflows/orchestration.js|-'

lit_path() {   # a repo-relative path, or the same path inside the mutated copy LIT_OVERLAY when it has one
  if [ -n "${LIT_OVERLAY:-}" ] && [ -e "$LIT_OVERLAY/$1" ]; then printf '%s' "$LIT_OVERLAY/$1"; else printf '%s' "$REPO/$1"; fi
}

lit_scan() {   # one line per row: "<literal><TAB><table>/<parser>/<agent>", each layer ok or naming what is missing
  local table literal needle parsers fragments file missing rest pair
  table=$(awk '/^\|.*\| Matched by \|[[:space:]]*$/{f=1} f && /^\|/{print; next} f{exit}' "$(lit_path CLAUDE.md)")
  while IFS='|' read -r literal needle parsers fragments; do
    [ -n "$literal" ] || continue
    [ -n "$needle" ] || needle="$literal"
    # Looked up as a code span so a word in another cell cannot stand in for this one.
    if printf '%s\n' "$table" | grep -qF -- "\`$literal\`"; then table_state=ok; else table_state=table_missing; fi
    missing=""
    for file in $parsers; do grep -rqF -- "$needle" "$(lit_path "$file")" 2>/dev/null || missing="$missing,$file"; done
    if [ -z "$missing" ]; then parser_state=ok; else parser_state="parser_missing:${missing#,}"; fi
    missing=""; rest="$fragments"; [ "$rest" = "-" ] && rest=""
    while [ -n "$rest" ]; do
      pair="${rest%%;;*}"
      if [ "$pair" = "$rest" ]; then rest=""; else rest="${rest#*;;}"; fi
      grep -qF -- "${pair#*=}" "$(lit_path "${pair%%=*}")" 2>/dev/null || missing="$missing,${pair%%=*}"
    done
    if [ -z "$missing" ]; then agent_state=ok; else agent_state="agent_missing:${missing#,}"; fi
    printf '%s\t%s/%s/%s\n' "$literal" "$table_state" "$parser_state" "$agent_state"
  done <<< "$LITERAL_ROWS"
}

hdr "contract literals: table, parsers and agent instructions agree"

SCAN=$(lit_scan)
chk "every table row was checked" "$(printf '%s\n' "$SCAN" | grep -c .)" "$(printf '%s\n' "$LITERAL_ROWS" | grep -c .)"
while IFS=$'\t' read -r literal state; do
  [ -n "$literal" ] || continue
  chk "contract literal [$literal]: table / parser / agent instruction" "$state" "ok/ok/ok"
done <<< "$SCAN"

# The check must notice a reworded literal in each layer: change one in a copy and expect exactly that row.
MUT="$ROOT/literal_mutation"; rm -rf "$MUT"; mkdir -p "$MUT/workflows" "$MUT/agents"
swap() {   # swap <source> <copy> <find> <replace>
  python3 -c 'import sys
text = open(sys.argv[1], encoding="utf-8").read()
assert sys.argv[3] in text, sys.argv[3]
sys.stdout.write(text.replace(sys.argv[3], sys.argv[4]))' "$@" > "$2.new" && mv "$2.new" "$2"
}
BASE=$(printf '%s\n' "$SCAN" | awk -F'\t' '$2 != "ok/ok/ok" {printf "%s;", $1}')
newly_flagged() {
  lit_scan | awk -F'\t' -v base="$BASE" 'BEGIN{n=split(base,b,";"); for(i=1;i<=n;i++) bad[b[i]]=1} $2 != "ok/ok/ok" && !($1 in bad) {printf "%s;", $1}'
}
swap "$REPO/workflows/orchestration.js" "$MUT/workflows/orchestration.js" 'banner not observed' 'banner unseen'
swap "$REPO/CLAUDE.md" "$MUT/CLAUDE.md" '`Address windows`' '`address window`'
chk "rewording a literal in the code or the table is caught as exactly those rows" "$(LIT_OVERLAY="$MUT" newly_flagged)" "Address windows;banner not observed;"
rm -rf "$MUT"; mkdir -p "$MUT/workflows" "$MUT/agents"
swap "$REPO/workflows/orchestration.js" "$MUT/workflows/orchestration.js" 'never `(none recorded)`' 'never `(no record)`'
swap "$REPO/agents/boot-flow-fixer.md" "$MUT/agents/boot-flow-fixer.md" '- Meta: kind=P; mark=F; scope=A; derivation=semi' '- meta: kind=P; mark=F; source=A; derivation=semi'
chk "rewording an agent instruction is caught down to the common words" "$(LIT_OVERLAY="$MUT" newly_flagged)" "Meta;kind;mark;scope;derivation;(none recorded);"
rm -rf "$MUT"

parts_finish
