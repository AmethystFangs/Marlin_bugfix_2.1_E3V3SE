#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROFILES_JSON="$ROOT/buildroot/share/e3v3se/build_profiles.json"
BUILD_CONFIG="$ROOT/buildroot/share/e3v3se/build_config.py"

PROFILE="Production"
ENV_NAME=""
JOBS="$(nproc 2>/dev/null || echo 4)"
DRY_RUN=0
KEEP_CONFIG=0
CLEAN_BUILD=0
LIST_FLAGS=0

WORKFLOW_PAIRS=()
MACRO_ARGS=()

usage() {
  cat <<'EOF'
Usage: ./build_e3v3se.sh [options] [FLAG=VALUE ...]

Streamlined C13/E3V3SE firmware builder backed by buildroot/share/e3v3se/build_config.py
and PlatformIO. Supports both workflow flags (lowercase, e.g. aura=true, power_loss_recovery=true)
and Marlin macro flags (uppercase, e.g. AURA=true, BLTOUCH_HS_MODE=false).

Options:
  --profile <Production|Diagnostic|Development>   Build preset (default: Production)
  --env <pio_env>                                 PlatformIO env (default from build_profiles.json)
  -j, --jobs <N>                                  Parallel build jobs (default: nproc)
  --flag <NAME=VALUE>                             Set workflow flag or Marlin macro
  --list-flags                                    Show all presets and flags from build_profiles.json
  --dry-run                                       Resolve and print config without editing/compiling
  --keep-config                                   Keep modified Configuration*.h after build
  --clean                                         Run PlatformIO clean before building
  -h, --help                                      Show this help

Shorthand workflow flags:
  --aura / --no-aura                              Enable/disable AURA
  --aura-diag <Auto|On|Off>                       AURA_DIAGNOSTICS
  --driver-debug <Auto|On|Off>                    TMC_DEBUG
  --resonance-test <Auto|On|Off>                  RESONANCE_TEST
  --plr / --no-plr                                POWER_LOSS_RECOVERY + DWIN_PLR_MENU
  --ft-motion / --no-ft-motion                    FT_MOTION
  --input-shaping-menu                            DWIN_INPUT_SHAPING_MENU (requires --no-ft-motion)
  --one-click / --no-one-click                    ONE_CLICK_PRINT
  --thumbnail / --no-thumbnail                    DWIN_RENDER_THUMBNAIL
  --d-offset / --x-offset                         D_ROUTINE_AUTO_OFFSET / X_ROUTINE_AUTO_OFFSET
  --bed-viz                                       BED_LEVEL_VISUALIZER
  --custom-extrude                                DWIN_CUSTOM_EXTRUDE
  --dimm-menu                                     DWIN_DIMM_MENU
  --zhome-menu                                    DWIN_ZHOME_MENU
  --extra-preheat                                 EXTRA_PREHEAT_LABELS
  --ignore-bed-mintemp                            E3V3SE_IGNORE_BED_MINTEMP
  --print-done-sound                              DWIN_PRINT_DONE_SOUND
  --preheat-alert                                 PREHEAT_ALERT
  --skew / --skew-menu                            SKEW_CORRECTION / DWIN_SKEW_MENU

Examples:
  ./build_e3v3se.sh
  ./build_e3v3se.sh --profile Diagnostic --aura --ignore-bed-mintemp
  ./build_e3v3se.sh --plr --print-done-sound
  ./build_e3v3se.sh --no-ft-motion --input-shaping-menu
  ./build_e3v3se.sh --dry-run aura=true driver_debug=On
EOF
}

find_python() {
  if [[ -n "${PIO_PYTHON:-}" ]] && "$PIO_PYTHON" -c "import platformio" >/dev/null 2>&1; then
    echo "$PIO_PYTHON"
    return 0
  fi
  local candidates=(
    "python3"
    "$HOME/venv/bin/python"
    "$HOME/.platformio/penv/bin/python"
  )
  local py
  for py in "${candidates[@]}"; do
    if command -v "$py" >/dev/null 2>&1 && "$py" -c "import platformio" >/dev/null 2>&1; then
      command -v "$py"
      return 0
    elif [[ -x "$py" ]] && "$py" -c "import platformio" >/dev/null 2>&1; then
      echo "$py"
      return 0
    fi
  done
  return 1
}

list_flags() {
  python3 - "$PROFILES_JSON" <<'PY'
import json, sys
data = json.load(open(sys.argv[1]))
target_name = data["target"]
target = data["targets"][target_name]
print(f"Active target: {target_name} (board={target['board']}, env={target['environment']})")
print("\nProfiles:")
for pname, pvals in data["profiles"].items():
    print(f"  {pname}: {pvals}")
print("\nWorkflow flags (lowercase):")
combined = dict(target["inputs"])
for k, v in data["new_inputs"].items():
    if k in ("aura", "aura_diagnostics") and not target["aura_supported"]:
        continue
    combined[k] = v
for k in sorted(combined):
    if k in ("env", "build_profile"):
        continue
    spec = combined[k]
    macros = ", ".join(data["input_macros"].get(k, []))
    opts = f" options={spec['options']}" if "options" in spec else ""
    print(f"  {k:<26} default={str(spec.get('default')):<5} macros=[{macros}]{opts}")
    print(f"      {spec.get('description', '')}")
PY
}

add_assignment() {
  local kv="$1"
  if [[ "$kv" != *=* ]]; then
    echo "Error: expected NAME=VALUE, got '$kv'" >&2
    exit 2
  fi
  local key="${kv%%=*}"
  if [[ "$key" =~ ^[A-Z][A-Z0-9_]*$ ]]; then
    MACRO_ARGS+=("$kv")
  else
    WORKFLOW_PAIRS+=("$kv")
  fi
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --profile) PROFILE="${2:?Missing profile}"; shift 2 ;;
    --env) ENV_NAME="${2:?Missing env}"; shift 2 ;;
    -j|--jobs) JOBS="${2:?Missing jobs}"; shift 2 ;;
    --flag) add_assignment "${2:?Missing NAME=VALUE}"; shift 2 ;;
    --list-flags) LIST_FLAGS=1; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    --keep-config) KEEP_CONFIG=1; shift ;;
    --clean) CLEAN_BUILD=1; shift ;;
    --aura) WORKFLOW_PAIRS+=("aura=true"); shift ;;
    --no-aura) WORKFLOW_PAIRS+=("aura=false"); shift ;;
    --aura-diag) WORKFLOW_PAIRS+=("aura_diagnostics=${2:?Missing Auto|On|Off}"); shift 2 ;;
    --driver-debug) WORKFLOW_PAIRS+=("driver_debug=${2:?Missing Auto|On|Off}"); shift 2 ;;
    --resonance-test) WORKFLOW_PAIRS+=("resonance_test=${2:?Missing Auto|On|Off}"); shift 2 ;;
    --plr) WORKFLOW_PAIRS+=("power_loss_recovery=true"); shift ;;
    --no-plr) WORKFLOW_PAIRS+=("power_loss_recovery=false"); shift ;;
    --ft-motion) WORKFLOW_PAIRS+=("ft_motion=true"); shift ;;
    --no-ft-motion) WORKFLOW_PAIRS+=("ft_motion=false"); shift ;;
    --input-shaping-menu) WORKFLOW_PAIRS+=("dwin_input_shaping_menu=true"); shift ;;
    --one-click) WORKFLOW_PAIRS+=("one_click_print=true"); shift ;;
    --no-one-click) WORKFLOW_PAIRS+=("one_click_print=false"); shift ;;
    --thumbnail) WORKFLOW_PAIRS+=("dwin_render_thumbnail=true"); shift ;;
    --no-thumbnail) WORKFLOW_PAIRS+=("dwin_render_thumbnail=false"); shift ;;
    --d-offset) WORKFLOW_PAIRS+=("d_routine_auto_offset=true" "x_routine_auto_offset=false"); shift ;;
    --x-offset) WORKFLOW_PAIRS+=("x_routine_auto_offset=true" "d_routine_auto_offset=false"); shift ;;
    --bed-viz) WORKFLOW_PAIRS+=("bed_level_visualizer=true"); shift ;;
    --custom-extrude) WORKFLOW_PAIRS+=("dwin_custom_extrude=true"); shift ;;
    --dimm-menu) WORKFLOW_PAIRS+=("dwin_dimm_menu=true"); shift ;;
    --zhome-menu) WORKFLOW_PAIRS+=("dwin_zhome_menu=true"); shift ;;
    --extra-preheat) WORKFLOW_PAIRS+=("extra_preheat_labels=true"); shift ;;
    --ignore-bed-mintemp) WORKFLOW_PAIRS+=("e3v3se_ignore_bed_mintemp=true"); shift ;;
    --print-done-sound) WORKFLOW_PAIRS+=("print_done_sound=true"); shift ;;
    --preheat-alert) WORKFLOW_PAIRS+=("preheat_alert=true"); shift ;;
    --skew) WORKFLOW_PAIRS+=("skew_correction=true"); shift ;;
    --skew-menu) WORKFLOW_PAIRS+=("dwin_skew_menu=true"); shift ;;
    -h|--help) usage; exit 0 ;;
    *=*) add_assignment "$1"; shift ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

if [[ $LIST_FLAGS -eq 1 ]]; then
  list_flags
  exit 0
fi

if [[ -z "$ENV_NAME" ]]; then
  ENV_NAME="$(python3 -c "import json; d=json.load(open('$PROFILES_JSON')); print(d['targets'][d['target']]['environment'])")"
fi

TMP_DIR="$(mktemp -d)"
INPUTS_JSON="$TMP_DIR/inputs.json"
CFG_BACKUP="$TMP_DIR/cfg_backup"
mkdir -p "$CFG_BACKUP"
cp "$ROOT/Marlin/Configuration.h" "$CFG_BACKUP/Configuration.h"
cp "$ROOT/Marlin/Configuration_adv.h" "$CFG_BACKUP/Configuration_adv.h"

cleanup() {
  if [[ $DRY_RUN -eq 0 && $KEEP_CONFIG -eq 0 ]]; then
    cp "$CFG_BACKUP/Configuration.h" "$ROOT/Marlin/Configuration.h"
    cp "$CFG_BACKUP/Configuration_adv.h" "$ROOT/Marlin/Configuration_adv.h"
  fi
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

python3 - "$PROFILES_JSON" "$PROFILE" "$ENV_NAME" "$INPUTS_JSON" "${WORKFLOW_PAIRS[@]}" <<'PY'
import json, sys

profiles_path, profile, env_name, out_path, *pairs = sys.argv[1:]
data = json.load(open(profiles_path))
target = data["targets"][data["target"]]
schema = dict(target["inputs"])
for k, v in data["new_inputs"].items():
    if k in ("aura", "aura_diagnostics") and not target["aura_supported"]:
        continue
    schema[k] = v

payload = {"build_profile": profile, "env": env_name}
for item in pairs:
    k, _, v = item.partition("=")
    if k not in schema:
        raise SystemExit(f"Unknown workflow flag '{k}'. Run with --list-flags to inspect valid flags.")
    spec = schema[k]
    if spec["type"] == "boolean":
        low = v.strip().lower()
        if low in ("1", "true", "yes", "on"):
            payload[k] = True
        elif low in ("0", "false", "no", "off"):
            payload[k] = False
        else:
            raise SystemExit(f"Flag '{k}' expects a boolean (true/false/on/off), got '{v}'.")
    else:
        norm = v.strip().capitalize() if v.strip().lower() in ("auto", "on", "off") else v.strip()
        payload[k] = norm

open(out_path, "w").write(json.dumps(payload, indent=2) + "\n")
PY

CFG_ARGS=(--profile "$PROFILE" --env "$ENV_NAME" --inputs-json "$INPUTS_JSON")
if [[ $DRY_RUN -eq 1 ]]; then
  CFG_ARGS+=(--dry-run)
fi
if [[ ${#MACRO_ARGS[@]} -gt 0 ]]; then
  CFG_ARGS+=("${MACRO_ARGS[@]}")
fi

echo "==> Resolving configuration ($PROFILE / $ENV_NAME)"
python3 "$BUILD_CONFIG" "${CFG_ARGS[@]}"

if [[ $DRY_RUN -eq 1 ]]; then
  echo "==> Dry run complete (no files modified, build skipped)"
  exit 0
fi

PIO_PY="$(find_python || true)"
if [[ -z "$PIO_PY" ]]; then
  echo "Error: PlatformIO Python package not found. Install with: python3 -m pip install 'platformio==6.2.0' (or set PIO_PYTHON)." >&2
  exit 1
fi

cd "$ROOT"
if [[ $CLEAN_BUILD -eq 1 ]]; then
  echo "==> Cleaning $ENV_NAME"
  "$PIO_PY" -m platformio run -e "$ENV_NAME" -t clean
fi

echo "==> Building $ENV_NAME with $PIO_PY (-j $JOBS)"
E3V3SE_REQUIRE_REQUEST=1 "$PIO_PY" -m platformio run -e "$ENV_NAME" -j "$JOBS"

echo ""
echo "==> Build complete"
if [[ -d "$ROOT/.e3v3se-build/firmware" ]]; then
  ls -lh "$ROOT/.e3v3se-build/firmware"
fi
if [[ -f "$ROOT/.e3v3se-build/summary.md" ]]; then
  echo ""
  cat "$ROOT/.e3v3se-build/summary.md"
fi
