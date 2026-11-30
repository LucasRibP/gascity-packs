#!/usr/bin/env bash
set -euo pipefail

# Executed coverage for molecule-aware patrol health decisions
# (gastownhall/gascity-packs#gp-ddz, source coordination bead tc-vd1).
#
# A patrol wisp is ephemeral and stays `open` for its whole life: assigning it
# does not move it to `in_progress`. `gc bd list` also hides the wisps tier
# unless `--include-infra` is passed. Boot and the witness health checks used
# an in_progress-only, unflagged query, so a live patrol wisp never showed:
# Boot read a cycling deacon as stalled, and the witness could file a duplicate
# warrant against a polecat that was making progress.
#
# The fix is one measurement block, lifted out of each shipped asset and
# executed here against a stub `gc`. It must report `fresh` for a recent open
# or in_progress wisp, and `none` when the only wisps are closed, burned, or
# older than the window. Closed/burned/old wisps must never suppress a real
# stall, and no warrant follows a `fresh` verdict (pinned on the text).
#
# Point PATROL_HEALTH_ROOT at another tree to run this file byte-unmodified
# against it (the red control).

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
TREE="${PATROL_HEALTH_ROOT:-$ROOT}"
GASTOWN="$TREE/gastown"

command -v jq >/dev/null 2>&1 || {
    echo "FAIL: jq required (the lifted blocks parse the stub's JSON with real jq)" >&2
    exit 1
}

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

BIN="$tmp/bin"
STATE="$tmp/wisps.json"
GC_LOG="$tmp/gc.log"
export GC_LOG STATE

fail() {
    echo "FAIL: $*" >&2
    if [ -s "$GC_LOG" ]; then
        echo "--- gc calls ---" >&2
        tail -n 20 "$GC_LOG" >&2
    fi
    exit 1
}

# ---------------------------------------------------------------------------
# Stub gc: a JSON wisp ledger that behaves like the beads CLI where it matters.
# `gc bd list` hides ephemeral molecules unless --include-infra is passed, and
# filters on assignee and a comma-separated status list.
# ---------------------------------------------------------------------------

write_gc_stub() {
    mkdir -p "$BIN"
    cat >"$BIN/gc" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "gc $*" >>"$GC_LOG"
case "${1:-}:${2:-}" in
"bd:list")
    if [ "${STUB_LIST_FAIL:-0}" = 1 ]; then
        echo "Error: database unavailable (stub)" >&2
        exit 1
    fi
    assignee="" statuses="" type="" infra=0
    shift 2
    for arg in "$@"; do
        case "$arg" in
            --assignee=*) assignee=${arg#--assignee=} ;;
            --status=*) statuses=${arg#--status=} ;;
            --type=*) type=${arg#--type=} ;;
            --include-infra) infra=1 ;;
        esac
    done
    jq -c --arg assignee "$assignee" --arg statuses ",$statuses," \
        --arg type "$type" --argjson infra "$infra" '
      [ .[]
        | select($assignee == "" or .assignee == $assignee)
        | . as $b
        | select($statuses == ",," or ($statuses | contains("," + $b.status + ",")))
        | select($type == "" or $b.issue_type == $type)
        | select($infra == 1 or (($b.ephemeral // false) | not)) ]' "$STATE"
    ;;
*) printf '{}\n' ;;
esac
SH
    chmod +x "$BIN/gc"
}

# ts_ago <seconds>: RFC3339 UTC timestamp that many seconds in the past.
ts_ago() {
    local secs=$1
    date -u -v-"${secs}S" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null \
        || date -u -d "@$(( $(date -u +%s) - secs ))" +%Y-%m-%dT%H:%M:%SZ
}

# wisp <id> <status> <age-seconds> [assignee]
wisp() {
    jq -nc --arg id "$1" --arg status "$2" --arg ts "$(ts_ago "$3")" \
        --arg assignee "${4:-testrig/polecat}" '
      {id: $id, title: "mol-test-patrol", status: $status,
       assignee: $assignee, issue_type: "molecule", ephemeral: true,
       created_at: $ts, updated_at: $ts}'
}

seed() {  # seed <row-json>...
    if [ "$#" -eq 0 ]; then
        printf '[]\n' >"$STATE"
    else
        printf '%s\n' "$@" | jq -s -c '.' >"$STATE"
    fi
}

# ---------------------------------------------------------------------------
# Extraction: the block an agent runs is read back from the shipped asset.
# Formula descriptions are decoded through tomllib exactly as gc decodes them.
# ---------------------------------------------------------------------------

extract_block() {  # extract_block <asset> <out-file>
    python3 - "$1" "$2" <<'PY'
import pathlib
import sys
import tomllib

src, out = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
if src.suffix == ".toml":
    doc = tomllib.loads(src.read_text())
    texts = [doc.get("description", "")] + [s.get("description", "") for s in doc.get("steps", [])]
else:
    texts = [src.read_text()]

subs = {"{{binding_prefix}}": "", "{{ .BindingPrefix }}": ""}
found = []
for text in texts:
    block, inside = [], False
    for line in text.split("\n"):
        if line.strip().startswith("```"):
            if inside:
                body = "\n".join(block) + "\n"
                if "MOLECULE_PROGRESS=" in body:
                    found.append(body)
                block, inside = [], False
            elif line.strip() == "```bash":
                inside = True
            continue
        if inside:
            block.append(line)

if len(found) != 1:
    sys.exit(f"{src}: expected exactly one health-progress block, found {len(found)}")
body = found[0]
for hole, value in subs.items():
    body = body.replace(hole, value)
if "{{" in body:
    sys.exit(f"{src}: unsubstituted template hole in the health-progress block")
out.write_text(body)
PY
}

run_block() {  # run_block <script> [VAR=value...]
    local script="$1"
    shift
    RC=0
    LAST_OUT="$tmp/last.out"
    : >"$GC_LOG"
    (
        cd "$tmp" || exit 99
        env -u TARGET_AGENT \
            PATH="$BIN:$PATH" GC_LOG="$GC_LOG" STATE="$STATE" \
            STUB_LIST_FAIL="${STUB_LIST_FAIL:-0}" \
            "$@" bash -c 'set +eu; . "$1"' bash "$script"
    ) >"$LAST_OUT" 2>&1 || RC=$?
}

expect() {  # expect <label> <needle>
    grep -q -F -- "$2" "$LAST_OUT" ||
        fail "$1: expected '$2' in output: $(tr '\n' ' ' <"$LAST_OUT")"
}

# ---------------------------------------------------------------------------
# Legs: one asset's measurement block must classify progress correctly.
# ---------------------------------------------------------------------------

leg_asset() {
    local asset="$1" label script
    label=$(basename "$asset")
    script="$tmp/$label.sh"
    extract_block "$asset" "$script" || fail "$label: could not extract the health-progress block"
    bash -n "$script" || fail "$label: the lifted health-progress block does not parse"

    grep -q -F -- '--status=open,in_progress' "$script" ||
        fail "$label: health query must ask for both live statuses (a patrol wisp is open, not in_progress)"
    grep -q -F -- '--include-infra' "$script" ||
        fail "$label: health query must pass --include-infra (gc bd list hides the wisps tier without it)"

    # A recent live wisp is verified progress.
    seed "$(wisp w-open open 30)"
    run_block "$script" TARGET_AGENT=testrig/polecat
    [ "$RC" -eq 0 ] || fail "$label: measuring a recent open wisp must succeed (rc=$RC)"
    expect "$label recent open wisp" 'MOLECULE_PROGRESS=fresh'

    seed "$(wisp w-progress in_progress 30)"
    run_block "$script" TARGET_AGENT=testrig/polecat
    [ "$RC" -eq 0 ] || fail "$label: measuring a recent in_progress wisp must succeed (rc=$RC)"
    expect "$label recent in_progress wisp" 'MOLECULE_PROGRESS=fresh'

    # gc emits the Go zero-time sentinel for a timestamp it never set. A fresh
    # created_at must still count even when updated_at is that sentinel.
    seed "$(wisp w-zero open 30 | jq -c '.updated_at = "0001-01-01T00:00:00Z"')"
    run_block "$script" TARGET_AGENT=testrig/polecat
    [ "$RC" -eq 0 ] || fail "$label: measuring a zero updated_at must succeed (rc=$RC)"
    expect "$label zero updated_at" 'MOLECULE_PROGRESS=fresh'

    # Older than the window is not progress.
    seed "$(wisp w-stale open 7200)"
    run_block "$script" TARGET_AGENT=testrig/polecat
    expect "$label stale open wisp" 'MOLECULE_PROGRESS=none'

    seed "$(wisp w-stale-progress in_progress 7200)"
    run_block "$script" TARGET_AGENT=testrig/polecat
    expect "$label stale in_progress wisp" 'MOLECULE_PROGRESS=none'

    # Closed and burned wisps do not count. A burned wisp is simply gone.
    seed "$(wisp w-closed closed 30)"
    run_block "$script" TARGET_AGENT=testrig/polecat
    expect "$label closed wisp" 'MOLECULE_PROGRESS=none'

    seed
    run_block "$script" TARGET_AGENT=testrig/polecat
    expect "$label no molecule work" 'MOLECULE_PROGRESS=none'

    # Another agent's fresh wisp is not this agent's progress.
    seed "$(wisp w-other open 30 testrig/other-polecat)"
    run_block "$script" TARGET_AGENT=testrig/polecat
    expect "$label another agent's wisp" 'MOLECULE_PROGRESS=none'

    # A failed list is not "no progress": report unknown and stop.
    seed "$(wisp w-open open 30)"
    run_block "$script" STUB_LIST_FAIL=1 TARGET_AGENT=testrig/polecat
    [ "$RC" -ne 0 ] || fail "$label: a failed wisp query must stop the health decision"
    expect "$label failed wisp query" 'MOLECULE_PROGRESS=unknown'

    # The window is configurable, and the flag is load-bearing: under bd's
    # tier rule an in_progress-only or unflagged query reads empty.
    seed "$(wisp w-open open 1800)"
    run_block "$script" TARGET_AGENT=testrig/polecat GASTOWN_WISP_PROGRESS_MAX_AGE=3600
    expect "$label configurable window" 'MOLECULE_PROGRESS=fresh'

    return 0
}

# ---------------------------------------------------------------------------
# Static: the surrounding health checks see molecule work and gate warrants.
# ---------------------------------------------------------------------------

leg_static_contracts() {
    local witness_formula witness_prompt boot_formula boot_prompt

    witness_formula="$GASTOWN/formulas/mol-witness-patrol.toml"
    witness_prompt="$GASTOWN/agents/witness/prompt.template.md"
    boot_formula="$GASTOWN/formulas/mol-boot-patrol.toml"
    boot_prompt="$GASTOWN/agents/boot/prompt.template.md"

    grep -F -q 'gc bd list --status=in_progress --include-infra --json --limit=0' "$witness_formula" ||
        fail "witness active-polecat listing must pass --include-infra"

    # Every deacon observation in boot's assets must ask for both live statuses.
    local asset line bad
    for asset in "$boot_formula" "$boot_prompt"; do
        bad=$(grep -- 'gc bd list --assignee=.*deacon' "$asset" |
            grep -v -- '--status=open,in_progress' || true)
        [ -z "$bad" ] ||
            fail "$(basename "$asset"): deacon observation must use --status=open,in_progress (a patrol wisp never enters in_progress): $bad"
    done

    # Warrant decisions are gated on verified progress, in Boot and witness.
    for asset in "$boot_formula" "$witness_formula"; do
        grep -q -F 'Never file a warrant when the measurement printed' "$asset" ||
            grep -q -F 'never file a warrant while the measurement printed' "$asset" ||
            fail "$(basename "$asset"): health decision must explicitly refuse a warrant while progress is fresh"
    done

    for asset in "$witness_prompt" "$witness_formula"; do
        grep -q -F 'MOLECULE_PROGRESS=fresh' "$asset" ||
            fail "$(basename "$asset"): must name the fresh-progress signal"
        grep -q -F 'Closed, burned, or old wisps do not suppress' "$asset" ||
            grep -q -F 'Closed, burned, and older' "$asset" ||
            grep -q -F 'Closed and burned wisps are not returned' "$asset" ||
            fail "$(basename "$asset"): must state that closed/burned/old wisps are not progress"
    done

    # The witness formula must keep the fresh gate next to the warrant snippet.
    awk '/^\*\*Step 3: For stuck polecats/{f=1} f && /MOLECULE_PROGRESS=fresh/{found=1} f && index($0, "gc bd create --type=task"){exit} END{exit !found}' \
        "$witness_formula" ||
        fail "witness warrant step must state the fresh-progress gate before filing"

    return 0
}

# ---------------------------------------------------------------------------

write_gc_stub

LEG_NAMES=()
LEG_RESULTS=()

run_leg() {
    local name="$1"
    shift
    LEG_NAMES+=("$name")
    if ( "$@" ); then
        LEG_RESULTS+=("PASS")
        echo "ok   $name"
    else
        LEG_RESULTS+=("FAIL")
        echo "FAIL $name" >&2
    fi
}

for asset in \
    "$GASTOWN/formulas/mol-boot-patrol.toml" \
    "$GASTOWN/agents/boot/prompt.template.md" \
    "$GASTOWN/formulas/mol-witness-patrol.toml" \
    "$GASTOWN/agents/witness/prompt.template.md"; do
    run_leg "health progress: $(basename "$asset")" leg_asset "$asset"
done

run_leg "static health-check contracts" leg_static_contracts

echo "--- leg summary (tree: $TREE) ---"
failed=0
for i in "${!LEG_NAMES[@]}"; do
    printf '%-4s %s\n' "${LEG_RESULTS[$i]}" "${LEG_NAMES[$i]}"
    [ "${LEG_RESULTS[$i]}" = "PASS" ] || failed=1
done

if [ "$failed" -ne 0 ]; then
    echo "FAIL: patrol health wisp progress" >&2
    exit 1
fi
echo "PASS: patrol health wisp progress (${#LEG_NAMES[@]} legs)"
