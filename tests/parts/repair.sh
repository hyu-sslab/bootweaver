#!/usr/bin/env bash
# One change per iteration (check_repair.sh): file and hunk bounds, bypass-record validation, the hash_engine
# precondition, restore, and revert_repair.sh.
. "$(dirname "${BASH_SOURCE[0]}")/_lib.sh"

CHECK="$S/repair/check_repair.sh"
PROVENANCE="$S/verify/check_provenance.py"
CW="$ROOT/repair_check"; mkdir -p "$CW/emulator"

E1='### #1 first bypass
- Target: t
- Reason: r
- Method: m
- Side effects: this path is no longer verified'
E2_OK='### #2 second
- Target: t2
- Reason: r2
- Method: m2
- Side effects: the timer stops'
E2_EMPTY='### #2 second
- Target: t2
- Reason: r2
- Method: m2
- Side effects:'
E2_NOREC='### #2 second
- Target: t2
- Reason: r2
- Method: m2
- Side effects: (none recorded)'
E7_HASH='### #7 hash compare result changed
- Target: the bootloader signature compare function (RSA result compare)
- Reason: there is no hash engine, so the compare is always wrong
- Method: compare result fixed at 0
- Side effects: an image with a wrong signature passes too'
E7_F="$E7_HASH
- Meta: kind=P; mark=F; scope=A; derivation=semi"
ROW_HARDWARE='| hash_engine | hardware | SMC fid 0xc2000100, function 0x2375e8 |'

repair_check() {   # repair_check <ledger before> <ledger after> [emulator.c after, printf %b] -> exit code; verdict JSON in $ROOT/repair_check.json
  printf 'int a;\nint b;\n' > "$CW/emulator/emulator.c"; rm -rf "$CW/notes"
  printf '%s\n' "$1" > "$CW/emulator/bypass_records.md"
  bash "$CHECK" "$CW" snapshot >/dev/null
  printf '%s\n' "$2" > "$CW/emulator/bypass_records.md"
  printf '%b' "${3:-int a;\\nint b2;\\n}" > "$CW/emulator/emulator.c"
  bash "$CHECK" "$CW" verify > "$ROOT/repair_check.json" 2>/dev/null; echo $?
}
reason() { jeval "$ROOT/repair_check.json" "$1"; }
analysis() { if [ "$1" = "-" ]; then rm -f "$CW/ANALYSIS.md"; else printf '%s\n' "$1" > "$CW/ANALYSIS.md"; fi; }
TAG2='int a;\nint b2; /* bypass:2 */\n'
HASHED='int a;\nint b7;\n'

hdr "repair check: bypass-record validation"

chk "a valid ledger with a new entry passes" "$(repair_check "$E1" "$E1
$E2_OK")" "0"
chk "  and reports entries and issues" "$(reason '(d["bypass_entries"], d["bypass_issues"], d["pass"])')" "(2, 0, True)"
chk "an empty Side effects field in a new entry is rejected" "$(repair_check "$E1" "$E1
$E2_EMPTY")" "2"
chk "  and the reason names the field and the entry" "$(reason '"Side effects" in d["reason"] and "#2" in d["reason"]')" "True"
chk "(none recorded) in a new entry is rejected" "$(repair_check "$E1" "$E1
$E2_NOREC")" "2"
chk "an old (none recorded) entry in the baseline does not block this iteration" "$(repair_check "$E1
$E2_NOREC" "$E1
$E2_NOREC
$(printf '%s' "$E2_OK" | sed 's/#2/#3/; s/second/third/')")" "0"
chk "an old entry rewritten to an empty field is rejected" "$(repair_check "$E1
$E2_OK" "$E1
$E2_EMPTY")" "2"
chk "a missing ledger is rejected as missing the four fields" "$(repair_check "" "")/$(reason '"four fields" in d["reason"]')" "2/True"
chk "a bundled heading (#2~#4) is rejected" "$(repair_check "$E1" "$E1
$(printf '%s' "$E2_OK" | sed 's/### #2 second/### #2~#4 bundle/')")" "2"

META_BAD="$E2_OK
- Meta: kind=Z; mark=F,Q; scope=A; derivation=semi; odd=1"
META_OK="$E2_OK
- Meta: kind=P; mark=F,L; scope=A; derivation=semi; basis=function address 0x2375e8"
chk "a meta line outside the vocabulary is rejected" "$(repair_check "$E1" "$E1
$META_BAD" "$TAG2")/$(reason '"Meta" in d["reason"]')" "2/True"
chk "a valid meta line with several marks passes" "$(repair_check "$E1" "$E1
$META_OK" "$TAG2")" "0"

chk "a patch-table tag without a record is rejected" "$(repair_check "$E1" "$E1
$E2_OK" 'int a;\nint b2; /* bypass:9 */\n')/$(reason '"bypass:9" in d["reason"]')" "2/True"
chk "one id on two table rows is rejected" "$(repair_check "$E1" "$E1
$E2_OK" 'int a;\nint b2; /* bypass:2 */\nint c; /* bypass:2 */\n')" "2"
chk "a kind=P record without a table tag is rejected once other tags exist" "$(repair_check "$E1
$E2_OK" "$E1
$E2_OK
$(printf '%s\n- Meta: kind=P' "$E2_OK" | sed 's/#2/#3/; s/second/third/')" "$TAG2")" "2"
chk "without any tag the correspondence check is skipped" "$(repair_check "$E1" "$E1
$E2_OK" 'int a;\nint b2;\n')" "0"

hdr "repair check: verification bypasses need mark F and a hash_engine row"

chk "a hash/signature bypass without a meta line is rejected" "$(repair_check "$E1" "$E1
$E7_HASH" "$HASHED")/$(reason '"#7" in d["reason"] and "mark F" in d["reason"]')" "2/True"
printf '%s\n' "$E7_HASH" > "$ROOT/e7.md"
chk "  and the ledger check reports it as verify_unlabelled" \
    "$(python3 "$PROVENANCE" ledger "$CW" --ledger "$ROOT/e7.md" | jeval - '(d["ok"], [i["kind"] for i in d["issues"]])')" "(False, ['verify_unlabelled'])"
chk "a meta line with another mark does not satisfy the rule" "$(repair_check "$E1" "$E1
$E7_HASH
- Meta: kind=P; mark=K; scope=A; derivation=semi" "$HASHED")" "2"
chk "kind=M (the engine is modelled) is exempt" "$(repair_check "$E1" "$E1
$E7_HASH
- Meta: kind=M; scope=A; derivation=semi" "$HASHED")" "0"
chk "an English digest/signature record is caught too" "$(repair_check "$E1" "$E1
$(printf '%s' "$E2_OK" | sed 's/^- Target: t2/- Target: digest compare in the signature check/')")" "2"
chk "an old unlabelled record in the baseline passes; rewriting it demands the label again" \
    "$(repair_check "$E1
$E7_HASH" "$E1
$E7_HASH
$E2_OK")/$(repair_check "$E1
$E7_HASH" "$E1
$(printf '%s' "$E7_HASH" | sed 's/always wrong/always wrong (re-derived)/')")" "0/2"
chk "words in the Side effects field are not counted as verification words" "$(repair_check "$E1" "$E1
$E2_OK
$(printf '%s' "$E2_OK" | sed 's/#2/#3/; s/second/third/; s/the timer stops/signature verification does not happen on this path/')")" "0"

analysis -
chk "mark F on a hash bypass without ANALYSIS.md is rejected, naming the record and the missing row" \
    "$(repair_check "$E1" "$E1
$E7_F" "$HASHED")/$(reason '"#7" in d["reason"] and "hash_engine" in d["reason"] and "hardware" in d["reason"]')" "2/True"
printf '%s\n' "$E7_F" > "$ROOT/e7f.md"
chk "  and the ledger check reports hash_engine_row_missing" \
    "$(python3 "$PROVENANCE" ledger "$CW" --ledger "$ROOT/e7f.md" | jeval - '(d["ok"], [i["kind"] for i in d["issues"]], d["hash_engine"]["status"])')" "(False, ['hash_engine_row_missing'], 'no_static')"
hash_row_check() { analysis "$1"; repair_check "$E1" "$E1
$E7_F" "$HASHED"; }
chk "an ANALYSIS.md without a hash_engine row is rejected" "$(hash_row_check '| `avb_verify_fail` | digest mismatch | 0x2375e8 | `boot-flow-fixer` | storage |')" "2"
chk "a table row (hash_engine, hardware, address evidence) passes" "$(hash_row_check "$ROW_HARDWARE")" "0"
chk "the one-line form is read as the same row" "$(hash_row_check '- hash_engine: hardware (evidence: the point 0x2375e8 that leaves through SMC fid 0xc2000100)')" "0"
chk "backtick and bold cells are read" "$(hash_row_check '| `hash_engine` | **hardware** | SMC from function 0x2375e8 |')" "0"
chk "a software row rejects the bypass" "$(hash_row_check '| hash_engine | software | the compression rounds are inside the function at 0x4010 |')/$(reason '"software" in d["reason"]')" "2/True"
chk "a row without evidence is a guess" "$(hash_row_check '| hash_engine | hardware | |')" "2"
chk "evidence that is undetermined is not evidence, even with an address after it" "$(hash_row_check '| hash_engine | hardware | undetermined - to be settled at step 3 0x2375e8 |')" "2"
chk "evidence without an address is rejected" "$(hash_row_check '| hash_engine | hardware | looks like a hardware engine |')" "2"
chk "a row quoted inside a code fence is not a derived fact" "$(hash_row_check '```
| hash_engine | hardware | SMC fid 0xc2000100 |
```')" "2"
chk "the last row wins: a later software row corrects an earlier hardware row" "$(hash_row_check '| hash_engine | hardware | SMC fid 0xc2000100 |
| hash_engine | software | re-derived: the compression rounds are at 0x4010 |')" "2"
chk "  and a later hardware row corrects an earlier software row" "$(hash_row_check '| hash_engine | software | first derived 0x4010 |
| hash_engine | hardware | re-derived: SMC fid 0xc2000100 |')" "0"
analysis -

hdr "repair check: one change per iteration"

BW="$ROOT/repair_bound"
bound_setup() {   # bound_setup <source file count>
  rm -rf "$BW"; mkdir -p "$BW/emulator"
  for f in $(seq 1 "$1"); do seq 1 30 | sed 's/^/int v/;s/$/;/' > "$BW/emulator/f$f.c"; done
  printf '%s\n' "$E1" > "$BW/emulator/bypass_records.md"
  bash "$CHECK" "$BW" snapshot >/dev/null 2>&1
}
bound_touch() {   # bound_touch <file count> -> one hunk per file
  for f in $(seq 1 "$1"); do sed -e '5s/.*/int changed;/' "$BW/emulator/f$f.c" > "$BW/x.new" && mv "$BW/x.new" "$BW/emulator/f$f.c"; done
}
bound_verify() { bash "$CHECK" "$BW" verify > "$ROOT/bound.json" 2>/dev/null; echo "rc=$?"; }
bound_setup 4; bound_touch 3
RC=$(bound_verify)
chk "three files with three hunks pass" "$(jget "$ROOT/bound.json" pass changed_files total_hunks) $RC" "True 3 3 rc=0"
bound_setup 4; bound_touch 4
RC=$(bound_verify)
chk "four files are rejected with the file limit in the reason" \
    "$RC $(jeval "$ROOT/bound.json" '"limit (3)" in d["reason"] and "one change per iteration" in d["reason"]')" "rc=2 True"
chk "MAX_FILES and MAX_HUNKS widen the bound" "$(MAX_FILES=4 MAX_HUNKS=4 bash "$CHECK" "$BW" verify >/dev/null 2>&1; echo $?)" "0"
chk "MAX_FILES=1 rejects two changed files" "$(bound_setup 2; bound_touch 2; MAX_FILES=1 bash "$CHECK" "$BW" verify >/dev/null 2>&1; echo $?)" "2"
bound_setup 2
sed -e '1s/.*/int X1;/' -e '9s/.*/int X9;/' -e '17s/.*/int X17;/' "$BW/emulator/f1.c" > "$BW/x.new" && mv "$BW/x.new" "$BW/emulator/f1.c"
sed -e '5s/.*/int Y5;/' "$BW/emulator/f2.c" > "$BW/x.new" && mv "$BW/x.new" "$BW/emulator/f2.c"
RC=$(bound_verify)
chk "the hunk limit is a total across files (four hunks in two files are rejected)" \
    "$RC $(jget "$ROOT/bound.json" total_hunks)" "rc=2 4"
bound_setup 3; bound_touch 2
printf '### #2 second\n- Target: t\n- Reason: r\n- Method: m\n- Side effects: (none recorded)\n' >> "$BW/emulator/bypass_records.md"
chk "a change within the bound still needs a valid bypass record" "$(bound_verify)" "rc=2"
bash "$CHECK" "$BW" restore >/dev/null 2>&1
chk "no change at all is rejected" "$(bound_verify)" "rc=2"

WD5=$(new_ws repair_check)
printf 'int a;\nint b;\n' > "$WD5/emulator/emulator.c"
bash "$CHECK" "$WD5" snapshot >/dev/null
printf 'int a;\nint b2;\n' > "$WD5/emulator/emulator.c"
bash "$CHECK" "$WD5" verify >/dev/null 2>&1
chk "one file, one hunk and a four-field record pass" "$?" "0"
rm -f "$WD5/emulator/bypass_records.md"; printf 'int a;\nint bX;\n' > "$WD5/emulator/emulator.c"
bash "$CHECK" "$WD5" verify >/dev/null 2>&1
chk "a change without any bypass record is rejected" "$?" "2"

hdr "repair check: restore and revert"

RW="$ROOT/repair_restore"; rm -rf "$RW"; mkdir -p "$RW/emulator"
printf '%s\n' "$E1" > "$RW/emulator/bypass_records.md"; printf 'int a;\nint b;\n' > "$RW/emulator/emulator.c"
cp "$RW/emulator/bypass_records.md" "$ROOT/restore_base.md"
try_change() {   # try_change <iteration> <emulator.c content (printf %b)> <ledger entry to append> -> verify exit code
  bash "$CHECK" "$RW" snapshot "$1" >/dev/null
  printf '%b' "$2" > "$RW/emulator/emulator.c"
  if [ -n "$3" ] && ! grep -qxF "$(printf '%s\n' "$3" | head -1)" "$RW/emulator/bypass_records.md"; then printf '\n%s\n' "$3" >> "$RW/emulator/bypass_records.md"; fi
  bash "$CHECK" "$RW" verify > "$ROOT/restore.json" 2>/dev/null; echo $?
}
chk "a rejected hash bypass in iteration 1 is rejected (no hash_engine row)" "$(try_change 1 "$HASHED" "$E7_F")" "2"
bash "$CHECK" "$RW" restore >/dev/null 2>&1
chk "restore returns the source and the rejected record to the snapshot state" \
    "$(cat "$RW/emulator/emulator.c" | tr '\n' ' ')/$(cmp -s "$RW/emulator/bypass_records.md" "$ROOT/restore_base.md" && echo same || echo differs)" "int a; int b; /same"
chk "the same patch tried one iteration later is rejected again, not waved through as history" "$(try_change 2 "$HASHED" "$E7_F")/$(jeval "$ROOT/restore.json" '"hash_engine" in d["reason"]')" "2/True"
bash "$CHECK" "$RW" restore >/dev/null 2>&1
E9_EMPTY='### #9 emptied side effects
- Target: t9
- Reason: r9
- Method: m9
- Side effects:'
try_change 3 'int a;\nint b9;\n' "$E9_EMPTY" >/dev/null; bash "$CHECK" "$RW" restore >/dev/null 2>&1
chk "a rejected empty-side-effects record does not become history either" "$(try_change 4 'int a;\nint b9;\n' "$E9_EMPTY")" "2"
bash "$CHECK" "$RW" restore >/dev/null 2>&1
chk "a passing change keeps its new record for the next baseline" "$(try_change 5 'int a;\nint b2;\n' "$E2_OK"; grep -c '^### #2 ' "$RW/emulator/bypass_records.md")" "0
1"

RWN="$ROOT/repair_newsource"; rm -rf "$RWN"; mkdir -p "$RWN/emulator"
printf 'int a;\n' > "$RWN/emulator/emulator.c"; printf '%s\n' "$E1" > "$RWN/emulator/bypass_records.md"
bash "$CHECK" "$RWN" snapshot >/dev/null
printf 'int a;\nint b;\n' > "$RWN/emulator/emulator.c"; printf 'int c; /* bypass:5 */\n' > "$RWN/emulator/extra.c"
bash "$CHECK" "$RWN" restore >/dev/null 2>&1
chk "restore deletes a source file created in the rejected iteration" "$([ -e "$RWN/emulator/extra.c" ] && echo kept || echo gone) $(cat "$RWN/emulator/emulator.c")" "gone int a;"

RWB="$ROOT/repair_baseline"; rm -rf "$RWB"; mkdir -p "$RWB/emulator"
printf 'int a;\nint b;\n' > "$RWB/emulator/emulator.c"; printf '%s\n%s\n' "$E1" "$E7_F" > "$RWB/emulator/bypass_records.md"
bash "$CHECK" "$RWB" snapshot >/dev/null
printf 'int a;\nint b2;\n' > "$RWB/emulator/emulator.c"
chk "an unbacked hash bypass already in the baseline does not block the iteration" "$(bash "$CHECK" "$RWB" verify >/dev/null 2>&1; echo $?)" "0"
chk "  while reading the whole ledger still reports it" \
    "$(python3 "$PROVENANCE" ledger "$RWB" | jeval - '(d["ok"], [i["kind"] for i in d["issues"]])')" "(False, ['hash_engine_row_missing'])"
printf '%s\n%s\n' "$E1" "$(printf '%s' "$E2_OK" | sed 's/#2/#1/')" > "$ROOT/dup.md"
chk "a duplicate ledger id is reported" "$(python3 "$PROVENANCE" ledger "$RWB" --ledger "$ROOT/dup.md" | jeval - '[i["kind"] for i in d["issues"]]')" "['dup_id']"

RV=$(new_ws revert)
printf 'int keep;\nint target;\nint tail;\n' > "$RV/emulator/emulator.c"
bash "$S/repair/check_repair.sh" "$RV" snapshot 5 >/dev/null 2>&1
printf 'int keep;\nint target_BYPASS;\nint tail;\n' > "$RV/emulator/emulator.c"
bash "$S/repair/check_repair.sh" "$RV" snapshot 6 >/dev/null 2>&1
printf 'int keep_LATER;\nint target_BYPASS;\nint tail;\n' > "$RV/emulator/emulator.c"
bash "$S/repair/revert_repair.sh" "$RV" 5 "mechanism refuted" >/dev/null 2>&1
chk "revert removes only iteration 5's change and keeps the later one" \
    "$(grep -c 'target_BYPASS' "$RV/emulator/emulator.c")/$(grep -c 'keep_LATER' "$RV/emulator/emulator.c")" "0/1"
chk "the withdrawal is itself recorded in the ledger" "$(grep -c 'Bypass withdrawn' "$RV/emulator/bypass_records.md")" "1"
bash "$S/repair/revert_repair.sh" "$RV" 99 "no such iteration" >/dev/null 2>&1
chk "reverting an iteration without a snapshot is refused (exit 4)" "$?" "4"

parts_finish
