#!/usr/bin/env bash
# soc_profile.py: reads a family profile (flat keys) and lists the SoC profile (boot-hang table, runbook) as JSON.
. "$(dirname "${BASH_SOURCE[0]}")/_lib.sh"

SOC_PROFILE="$S/analysis/soc_profile.py"
SP="$ROOT/soc_profile"; rm -rf "$SP"; mkdir -p "$SP"

hdr "soc_profile.py: shipped profiles"

for profile in "$REPO"/profiles/*.yaml; do
  family=$(basename "$profile" .yaml)
  OUT=$(cd / && python3 "$SOC_PROFILE" "$family"); RC=$?
  chk "$family: exit 0, family and relative profile path" "$RC $(echo "$OUT" | jget - family profile)" "0 $family profiles/$family.yaml"
  chk "$family: every file the profile points at exists" "$(echo "$OUT" | jeval - '"missing" not in d')" "True"
  chk "$family: the SoC profile has the documented shapes (list of tables, runbook string)" \
      "$(echo "$OUT" | jeval - 'isinstance(d["boot_hangs"], list) and isinstance(d["runbook"], str)')" "True"
  chk "$family: reading the profile by path gives the same family" "$(python3 "$SOC_PROFILE" "$profile" | jget - family)" "$family"
done

hdr "soc_profile.py: synthetic profiles, fallback and errors"

printf 'name: bare\ndescription: no SoC profile keys\nchain:\n  container_format: flat\n' > "$SP/bare.yaml"
OUT=$(python3 "$SOC_PROFILE" "$SP/bare.yaml"); RC=$?
chk "a profile without SoC profile keys gives empty lists and the name as family" "$RC $(echo "$OUT" | jeval - '(d["boot_hangs"], d["runbook"], d["family"])')" "0 ([], '', 'bare')"
cat > "$SP/full.yaml" <<'YAML'
name: synth
boot_hangs: ["rules/a.md", 'rules/b.md' ,rules/c.md]   # trailing comment
runbook: "rules/r.md"   # trailing comment
kernel:
  boot_hangs: [decoy.md]
  runbook: decoy_runbook.md
YAML
OUT=$(python3 "$SOC_PROFILE" "$SP/full.yaml")
chk "quotes and comments are handled and indented keys of the same name are ignored" \
    "$(echo "$OUT" | jeval - '(d["boot_hangs"], d["runbook"], len(d["missing"]))')" "(['rules/a.md', 'rules/b.md', 'rules/c.md'], 'rules/r.md', 4)"
printf 'name: crlf\r\nboot_hangs: [rules/x.md]\r\nrunbook: rules/y.md\r\n' > "$SP/crlf.yaml"
chk "a CRLF profile reads the same" "$(python3 "$SOC_PROFILE" "$SP/crlf.yaml" | jget - runbook)" "rules/y.md"
OUT=$(python3 "$SOC_PROFILE" no_such_family); RC=$?
chk "an unknown family falls back to generic with a note" "$RC $(echo "$OUT" | jeval - '(d["family"], "note" in d)')" "0 ('generic', True)"
chk "a strange name falls back to generic without escaping the profile folder" "$(python3 "$SOC_PROFILE" "bad name" | jget - family)" "generic"
OUT=$(python3 "$SOC_PROFILE" "$SP/none.yaml" 2>/dev/null); RC=$?
chk "a missing profile exits 2 and the JSON carries an error" "$RC $(echo "$OUT" | jeval - '"error" in d')" "2 True"
mkdir -p "$SP/adir.yaml"; python3 "$SOC_PROFILE" "$SP/adir.yaml" >/dev/null 2>&1
DIR_RC=$?
printf '\xff\xfe\x00bad' > "$SP/bad_utf8.yaml"; python3 "$SOC_PROFILE" "$SP/bad_utf8.yaml" >/dev/null 2>&1
UTF8_RC=$?
python3 "$SOC_PROFILE" >/dev/null 2>&1
chk "a directory, bad encoding and no argument fail with 2, 2 and 1" "$DIR_RC $UTF8_RC $?" "2 2 1"

parts_finish
