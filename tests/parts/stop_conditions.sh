#!/usr/bin/env bash
# Stop conditions and the records they read: stop_conditions.py, record.py, count_new_findings.py,
# rotate_analysis.py, report_cost.py.
. "$(dirname "${BASH_SOURCE[0]}")/_lib.sh"

rec_iter() {   # rec_iter <dir> <n> <far> <new_facts> <no_new_change> [extra key=value...]
  local dir="$1" n="$2" far="$3" facts="$4" dry="$5"; shift 5
  python3 "$S/records/record.py" "$dir" iteration iteration="$n" goal=link_up state_exceptions=1 state_far="$far" state_elr=0xB \
    state_milestone=none state_console_bytes=5 analyst_new_facts="$facts" fixer_no_new_change="$dry" "$@" >/dev/null
}
stop_json() { python3 "$S/run/stop_conditions.py" "$@"; }

hdr "stop conditions: stall, exhaustion, oscillation, blockers"

W="$ROOT/stop_progress"; mkdir -p "$W"
rec_iter "$W" 1 0xA1 3 false; rec_iter "$W" 2 0xA2 3 false
chk "progress does not stop" "$(stop_json "$W" | jget - stop)" "False"

W="$ROOT/stop_stall"; mkdir -p "$W"
for i in 1 2 3; do rec_iter "$W" $i 0xSAME 2 false; done
J=$(stop_json "$W")
chk "a stalled execution state escalates to the analyzer without stopping" "$(echo "$J" | jget - escalate_to_analyst stop)" "True False"
for i in 4 5; do rec_iter "$W" $i 0xSAME 0 true; done
chk "two dry iterations are not yet exhaustion (the window is wider)" "$(stop_json "$W" | jget - stop)" "False"
rec_iter "$W" 6 0xSAME 0 true
chk "stall + no new facts + every fixer dry stops as EXHAUSTED" "$(stop_json "$W" | jget - stop_reason)" "EXHAUSTED"
rec_iter "$W" 7 0xSAME 1 false
chk "one new fact in the last iteration lifts the exhaustion" "$(stop_json "$W" | jget - stop)" "False"
for i in 8 9 10; do rec_iter "$W" $i 0xSAME 0 true; done
chk "the window fills with dry iterations again" "$(stop_json "$W" | jget - stop_reason)" "EXHAUSTED"

W="$ROOT/stop_oscillation"; mkdir -p "$W"
for i in 1 2 3 4; do
  if [ $((i % 2)) -eq 1 ]; then far=0xAAA; else far=0xBBB; fi
  rec_iter "$W" $i "$far" 0 true
done
chk "an A/B/A/B execution state is an oscillation" "$(stop_json "$W" | jget - oscillating)" "True"

W="$ROOT/stop_blocker"; mkdir -p "$W"
python3 "$S/records/record.py" "$W" blocker code=BLOCKED_KO detail="no vendor .ko" >/dev/null
chk "an observed blocker stops immediately" "$(stop_json "$W" | jget - stop_reason)" "BLOCKED_KO"

W="$ROOT/stop_origin"; mkdir -p "$W"
for i in 1 2 3; do
  python3 "$S/records/record.py" "$W" iteration iteration=$i goal=shell state_exceptions=$((2860000 + i * 7000)) state_far=0xf444${i}770 state_elr=0xf4801204 \
    state_origin_esr=0x25/0x96000046 state_origin_far=0x0 state_origin_elr=0xf4865914 state_milestone=none state_console_bytes=7734 state_console_unique=118 \
    analyst_new_facts=2 fixer_no_new_change=false >/dev/null
done
chk "a moving last FAR and exception count do not hide a stall; boot depth is recorded" \
    "$(stop_json "$W" --milestones shell | jget - stall_count escalate_to_analyst best_progress.uniq)" "2 True 118"

hdr "stop conditions: layer review and futile changes"

write_rows() {   # write_rows <dir> <python expression producing the list of rows for range(1, 21)>
  python3 - "$1" "$2" <<'PY'
import json, os, sys
rows = eval(sys.argv[2])
with open(os.path.join(sys.argv[1], "iterations.jsonl"), "w") as fh:
    for row in rows:
        fh.write(json.dumps(row) + "\n")
PY
}
ROW='{"iteration": i, "goal": "shell", "state_exceptions": "2130000", "state_far": "0x620", "state_elr": "0x620", "state_milestone": "none", "state_console_bytes": 0, "category": "unknown"'

LW=$(new_ws layer)
write_rows "$LW" "[$ROW, 'fixer': 'boot-flow-fixer', 'change_key': 'bandaid_%d' % i if i in (10, 15) else None, 'effect': 'applied' if i in (10, 15) else 'stall', 'analyst_new_facts': 1, 'fixer_no_new_change': False} for i in range(1, 21)]"
J=$(stop_json "$LW" --milestones shell)
chk "applied changes that left the execution state unchanged raise a layer review without stopping" \
    "$(echo "$J" | jget - futile_changes needs_layer_review stop)" "2 True False"
python3 - "$LW" <<'PY'
import json, os, sys
p = os.path.join(sys.argv[1], "iterations.jsonl")
rows = [json.loads(line) for line in open(p)]
for r in rows[15:]:
    r["state_far"] = "0xC90A5028"
open(p, "w").write("".join(json.dumps(r) + "\n" for r in rows))
PY
chk "a change that moves the execution state is not futile" "$(stop_json "$LW" --milestones shell | jget - needs_layer_review)" "False"

GW=$(new_ws futile)
write_rows "$GW" "[$ROW, 'fixer': 'machine-file-fixer', 'change_key': 'try_%d' % i if i >= 8 else None, 'effect': 'applied' if i >= 8 else 'stall', 'analyst_new_facts': 0, 'fixer_no_new_change': False} for i in range(1, 21)]"
chk "futile changes do not count as attempts, so exhaustion is reached" \
    "$(stop_json "$GW" --milestones shell | jget - futile_spent stop_reason)" "True EXHAUSTED"
python3 - "$GW" <<'PY'
import json, os, sys
p = os.path.join(sys.argv[1], "iterations.jsonl")
rows = [json.loads(line) for line in open(p)]
for n, r in enumerate(rows):
    if n >= 9:
        r["state_far"] = "0x%X" % (0xC90A5000 + n)
open(p, "w").write("".join(json.dumps(r) + "\n" for r in rows))
PY
chk "a moving execution state is never exhausted" "$(stop_json "$GW" --milestones shell | jget - stop)" "False"

hdr "records: record.py types and count_new_findings.py"

RW="$ROOT/rec"; mkdir -p "$RW"
python3 "$S/records/record.py" "$RW" start t1 >/dev/null
python3 "$S/records/record.py" "$RW" metric phase=Run timer=t1 tokens_total=12345 milestone=none far=0x1234ABCD ok=true >/dev/null
L=$(tail -1 "$RW/metrics.jsonl")
chk "hex and 'none' stay strings; numbers and booleans keep their type; elapsed_s is recorded" \
    "$(echo "$L" | jeval - '(d["far"], d["milestone"], type(d["tokens_total"]).__name__, type(d["ok"]).__name__, "elapsed_s" in d)')" "('0x1234ABCD', 'none', 'int', 'bool', True)"

findings() { python3 "$S/analysis/count_new_findings.py" "$@"; }
DW=$(new_ws findings)
cat > "$DW/ANALYSIS.md" <<'MD'
# Static analysis

## Boot Hangs

| Signature | Observation | Mechanism (evidence) | Owner fixer | Change to try |
|---|---|---|---|---|
| `entry_vector_refault` | FAR==ELR=0x620 | VBAR not set (capstone evidence) | `boot-flow-fixer` | fix the entry PC |
MD
chk "a derived boot hang is counted and its owner fixer read" "$(findings "$DW" | jget - new hangs.0.fixer)" "1 boot-flow-fixer"
chk "deriving the same boot hang again adds nothing" "$(findings "$DW" | jget - new)" "0"
printf '| `smc_unhandled` | exception 2, ELR at smc | psci not implemented (evidence) | `boot-flow-fixer` | handle the id |\n' >> "$DW/ANALYSIS.md"
chk "a new boot hang counts once" "$(findings "$DW" | jget - new)" "1"
chk "no table means no new findings" "$(findings "$(new_ws findings_empty)" | jget - new)" "0"

write_rows "$DW" "[$ROW, 'fixer': 'boot-flow-fixer', 'change_key': None, 'effect': 'stall', 'analyst_new_facts': 0, 'fixer_no_new_change': True} for i in range(5, 23)]"
chk "no new findings and dry fixers stop as EXHAUSTED" "$(stop_json "$DW" --milestones shell | jget - stop_reason)" "EXHAUSTED"
sed -i.bak 's/"analyst_new_facts": 0/"analyst_new_facts": 1/' "$DW/iterations.jsonl"; rm -f "$DW/iterations.jsonl.bak"
chk "continuing findings keep the run going" "$(stop_json "$DW" --milestones shell | jget - stop)" "False"

D17=$(new_ws findings_sections)
cat > "$D17/ANALYSIS.md" <<'MD'
# Static analysis

## 12) Values for the emulator build
| carve | full | derived | carve_check |

## Boot Hangs

| Signature | Observation | Mechanism (evidence) | Owner fixer | Change to try |
|---|---|---|---|---|
| `first_row` | observation | evidence | `boot-flow-fixer` | change |

### Iteration 5 re-analysis (escalation) - 1 new boot hang

The error counter
#179->#180 grows in an endless loop.

| `after_subsection` | observation | bytes `4ac10011|280140b9` evidence | `machine-file-fixer` | change |

### Iteration 9 re-analysis (escalation)

| `after_false_heading` | observation | evidence | `boot-flow-fixer` | change |
MD
J=$(findings "$D17" --peek)
chk "rows in re-analysis subsections are read; a wrapped '#' line does not close the table; value tables are not boot hangs" \
    "$(echo "$J" | jget - total hangs.2.signature hangs.1.fixer)/$(echo "$J" | jeval - 'any(r["signature"]=="carve" for r in d["hangs"])')" "3 after_false_heading machine-file-fixer/False"
python3 - "$D17" <<'PY'
import os, sys
p = os.path.join(sys.argv[1], "ANALYSIS.md")
open(p, "a", encoding="utf-8").write("\n### Iteration 12 re-analysis\n" + "\n".join("evidence sentence %d" % i for i in range(4000)) + "\n")
PY
chk "rotation archives evidence and reports it" "$(python3 "$S/analysis/rotate_analysis.py" "$D17" --keep 1 --max-bytes 20000 | jget - rotated)" "True"
rm -f "$D17/count_new_findings.jsonl"
chk "every boot hang row survives rotation and the evidence moves to notes/" \
    "$(findings "$D17" --peek | jget - total)/$([ -s "$D17/notes/static_archive.md" ] && echo archived)" "3/archived"

hdr "report_cost.py"

AW=$(new_ws cost)
{
  printf '{"epoch":1000,"ts":"T0","phase":"Start","event":"session_start"}\n'
  printf '{"epoch":1100,"ts":"T1","phase":"Build","event":"build_end","tokens_total":1000}\n'
  printf '{"epoch":1250,"ts":"T1a","phase":"Run","iteration":1,"event":"run_end"}\n'
  printf '{"epoch":1300,"ts":"T1b","phase":"Repair","iteration":1,"event":"apply_end","tokens_total":1500}\n'
  printf '{"epoch":1550,"ts":"T2a","phase":"Run","iteration":2,"event":"run_end"}\n'
  printf '{"epoch":1600,"ts":"T2b","phase":"Repair","iteration":2,"event":"apply_end","tokens_total":2200}\n'
  printf '{"epoch":2450,"ts":"T3a","phase":"Run","iteration":3,"event":"run_end"}\n'
  printf '{"epoch":2500,"ts":"T3b","phase":"Repair","iteration":3,"event":"apply_end","tokens_total":3600}\n'
  printf '{"epoch":4050,"ts":"T4a","phase":"Run","iteration":4,"event":"run_end"}\n'
  printf '{"epoch":4100,"ts":"T4b","phase":"Repair","iteration":4,"event":"apply_end","tokens_total":5000}\n'
  printf '{"epoch":5000,"ts":"T5","phase":"Analyze","event":"analyze_end","tokens_total":9000}\n'
  printf '{"epoch":5100,"ts":"T6","phase":"Build","event":"build_end","tokens_total":9500}\n'
} > "$AW/metrics.jsonl"
it_row() {   # it_row <epoch> <iteration> <esr> <far> <milestone> <category> <change_key> <tokens>
  printf '{"epoch":%s,"ts":"T","iteration":%s,"state_origin_esr":"%s","state_origin_far":"%s","state_origin_elr":"0xd","state_milestone":"%s","state_console_bytes":20,"state_console_unique":9,"state_exceptions":1,"category":"%s","fixer":"machine-file-fixer","change_key":"%s","effect":"applied","tokens_total":%s}\n' "$@"
}
{ it_row 1200 1 0x1 0xa none data_abort_unmapped memory:w1 1500
  it_row 1500 2 0x2 0xc none unknown memory:w2 2200
  it_row 2400 3 0x2 0xc none unknown memory:w3 3600
  it_row 4000 4 0x2 0xc none data_abort_unmapped memory:w4 5000
  it_row 5400 1 0x3 0xe shell reached "" 10000
} > "$AW/iterations.jsonl"
A=$(python3 "$S/records/report_cost.py" "$AW" 2>/dev/null)
chk "iterations, series restarts and stall stretches are counted" "$(echo "$A" | jget - iterations series stall_stretches)" "5 2 1"
chk "a stall stretch spans the three iterations with the same stop point" "$(jget "$AW/analysis.json" stretches.0.iterations)" "3"
chk "re-analysis time is separated from the iteration duration" \
    "$(jeval "$AW/analysis.json" '[(x["stage_seconds"], x["raw_duration_s"], x["duration_s"]) for x in d["iterations"] if x["label"]=="2-1"][0]')" "(1000, 1400, 400)"
chk "cumulative token counts become per-phase deltas" "$(jeval "$AW/analysis.json" 'd["phases"]["Analyze"]["tokens"]>0 and d["phases"]["Build"]["tokens"]>0')" "True"
python3 "$S/records/report_cost.py" "$(new_ws cost_empty)" >/dev/null 2>&1
chk "an empty record does not crash the report" "$?" "0"

parts_finish
