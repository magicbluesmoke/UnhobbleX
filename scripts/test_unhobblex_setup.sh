#!/usr/bin/env bash
# Functional harness for unhobblex-setup.sh against throwaway game folders.
# Exercises install/remove/idempotency/restore/refusal and the Heroic JSON merge.
# Not a lint pass: every case asserts observable file state and exit codes.
#
# Fixtures (real PE32 Windows DLLs, so the script's PE check is exercised):
#   UNHOBBLX_TEST_FIXTURES=<dir> containing PhysXLoader.dll.orig, PhysXCore.dll.orig,
#   PhysXLoader.dll (the build to install), any PE32 dll (second source).
# Defaults to the Life is Strange install + the 0.0.1 release loader if present.
#
# Exit: 0 all pass, 1 any failure, 2 fixtures missing.

set -euo pipefail

SCRIPT=${UNHOBBLX_SETUP_SCRIPT:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)/unhobblex-setup.sh}
GAME_DIR=${UNHOBBLX_TEST_GAME:-/home/michael/Games/Heroic/Life is Strange/Binaries/Win32}
FIX=${UNHOBBLX_TEST_FIXTURES:-}

PASS=0
FAIL=0
SKIP=0
TMP=$(mktemp -d "${TMPDIR:-/tmp}/unhobblex-test.XXXXXX")
trap 'rm -rf -- "$TMP"' EXIT

ok()   { PASS=$((PASS + 1)); printf 'PASS  %s\n' "$1"; }
bad()  { FAIL=$((FAIL + 1)); printf 'FAIL  %s\n' "$1"; }

if [[ ! -x $SCRIPT ]]; then
  printf 'fixture error: script not executable or missing: %s\n' "$SCRIPT" >&2
  exit 2
fi

if [[ -z $FIX ]]; then
  FIX=$TMP/fixtures
  mkdir -p "$FIX"
  for pair in \
    "PhysXLoader.dll.orig:$GAME_DIR/PhysXLoader.dll.orig" \
    "PhysXCore.dll.orig:$GAME_DIR/PhysXCore.dll.orig" \
    "bink2w32.dll:$GAME_DIR/bink2w32.dll"; do
    src=${pair#*:}; dst=$FIX/${pair%%:*}
    if [[ -f $src ]]; then cp -p -- "$src" "$dst"; fi
  done
  # The build to install: the stock 0.0.1 release loader if it is still around,
  # otherwise any PE32 DLL from the game folder.
  STOCK=${UNHOBBLX_TEST_STOCK_LOADER:-/home/michael/.hermes/cache/scratch/UnhobbleX-0.0.1/UnhobbleX-files/loader/PhysXLoader.dll}
  if [[ -f $STOCK ]]; then
    cp -p -- "$STOCK" "$FIX/PhysXLoader.dll"
  elif [[ -f $GAME_DIR/PhysXCooking.dll ]]; then
    cp -p -- "$GAME_DIR/PhysXCooking.dll" "$FIX/PhysXLoader.dll"
  fi
fi

for required in PhysXLoader.dll.orig PhysXCore.dll.orig PhysXLoader.dll bink2w32.dll; do
  if [[ ! -f $FIX/$required ]]; then
    printf 'fixture error: missing %s (set UNHOBBLX_TEST_FIXTURES)\n' "$FIX/$required" >&2
    exit 2
  fi
done

ORIG_LOADER=$FIX/PhysXLoader.dll.orig
ORIG_CORE=$FIX/PhysXCore.dll.orig
NEW_LOADER=$FIX/PhysXLoader.dll
NEW_CORE=$FIX/bink2w32.dll

make_game() { # $1=dir  $2=with-loader(0/1)  $3=with-core(0/1)
  local d=$1 with_loader=${2:-1} with_core=${3:-1}
  mkdir -p "$d/Binaries/Win32"
  : > "$d/Binaries/Win32/LifeIsStrange.exe"
  if (( with_loader )); then
    cp -p -- "$ORIG_LOADER" "$d/Binaries/Win32/PhysXLoader.dll"
  fi
  if (( with_core )); then
    cp -p -- "$ORIG_CORE" "$d/Binaries/Win32/PhysXCore.dll"
  fi
}

hash_of() { sha256sum -- "$1" | awk '{print $1}'; }

run() {
  local rc=0
  OUT=$("$SCRIPT" "$@" 2>&1) || rc=$?
  RC=$rc
}

assert_rc() { if [[ $RC -eq $2 ]]; then ok "$1"; else bad "$1 (exit $RC, want $2)"; printf '%s\n' "$OUT" | sed 's/^/      | /'; fi; }
assert_eq() { if [[ $2 == "$3" ]]; then ok "$1"; else bad "$1 (got [$2] want [$3])"; fi; }
assert_has() { if [[ $OUT == *"$2"* ]]; then ok "$1"; else bad "$1 (output lacks [$2])"; printf '%s\n' "$OUT" | sed 's/^/      | /'; fi; }
assert_hash() { local h; h=$(hash_of "$2"); if [[ $h == "$3" ]]; then ok "$1"; else bad "$1 (hash $h != $3)"; fi; }
assert_exists() { if [[ -e $2 ]]; then ok "$1"; else bad "$1 (missing $2)"; fi; }
assert_absent() { if [[ ! -e $2 ]]; then ok "$1"; else bad "$1 (still present: $2)"; fi; }
assert_lacks() { if [[ $OUT != *"$2"* ]]; then ok "$1"; else bad "$1 (output contains [$2])"; printf '%s\n' "$OUT" | sed 's/^/      | /'; fi; }

NEW_LOADER_HASH=$(hash_of "$NEW_LOADER")
NEW_CORE_HASH=$(hash_of "$NEW_CORE")

echo "== install / idempotent / remove / verify (game root with spaces) =="
G="$TMP/Game With Spaces"
make_game "$G"
BIN="$G/Binaries/Win32"
ORIG_LOADER_HASH=$(hash_of "$BIN/PhysXLoader.dll")
ORIG_CORE_HASH=$(hash_of "$BIN/PhysXCore.dll")

run --game "$G" --install --loader "$NEW_LOADER" --threads 4
assert_rc "install exits 0" 0
assert_has "install reports the loader" "installed $BIN/PhysXLoader.dll"
assert_hash "installed loader equals the source" "$BIN/PhysXLoader.dll" "$NEW_LOADER_HASH"
assert_hash "original kept as .orig" "$BIN/PhysXLoader.dll.orig" "$ORIG_LOADER_HASH"
assert_eq "physx_par.txt written with the requested threads" "$(cat "$BIN/physx_par.txt")" "4"

run --game "$G" --install --loader "$NEW_LOADER" --threads 4
assert_rc "second install exits 0 (idempotent)" 0
assert_hash "second install keeps the same loader" "$BIN/PhysXLoader.dll" "$NEW_LOADER_HASH"
assert_hash "second install does not refresh .orig" "$BIN/PhysXLoader.dll.orig" "$ORIG_LOADER_HASH"
assert_eq "second install keeps physx_par.txt" "$(cat "$BIN/physx_par.txt")" "4"

run --game "$G" --verify
assert_rc "verify exits 0 when installed" 0
assert_has "verify reports installed state" "installed (differs from backup)"

run --game "$G" --verify --expect hook
assert_rc "verify --expect hook fails without a hook line" 3

printf '12:00:00 [t1] par: hook installed at core+0x19CE00, ENABLED, 8 threads total\n' > "$BIN/physx_loader.log"
touch -d '2020-01-01 00:00:00' "$BIN/physx_loader.log"
run --game "$G" --verify --expect hook
assert_rc "stale hook log older than the install record is rejected" 3
touch "$BIN/physx_loader.log"
run --game "$G" --verify --expect hook
assert_rc "fresh hook log satisfies --expect hook" 0
rm -f -- "$BIN/physx_loader.log"

run --game "$G" --remove
assert_rc "remove exits 0" 0
assert_hash "remove restores the original loader" "$BIN/PhysXLoader.dll" "$ORIG_LOADER_HASH"
assert_hash "remove leaves the backup in place" "$BIN/PhysXLoader.dll.orig" "$ORIG_LOADER_HASH"
assert_absent "remove deletes physx_par.txt" "$BIN/physx_par.txt"

run --game "$G" --remove
assert_rc "second remove exits 0 (already clean)" 0
assert_hash "second remove still original" "$BIN/PhysXLoader.dll" "$ORIG_LOADER_HASH"

run --game "$G" --verify
assert_rc "verify exits 0 after remove" 0
assert_has "verify reports original state" "original (backup matches)"

printf '12:00:00 [t1] par: hook installed at core+0x19CE00, ENABLED, 8 threads total\n' > "$BIN/physx_loader.log"
run --game "$G" --verify
assert_has "verify labels a log with no install record" "(no install record; may be from a previous build)"
run --game "$G" --verify --expect hook
assert_rc "verify --expect hook fails after remove without a fresh install" 3
rm -f -- "$BIN/physx_loader.log"

echo
echo "== dry-run writes nothing =="
G2="$TMP/Dry Run Game"
make_game "$G2"
run --game "$G2" --install --loader "$NEW_LOADER" --threads 8 --dry-run
assert_rc "dry-run install exits 0" 0
assert_hash "dry-run leaves the original loader" "$G2/Binaries/Win32/PhysXLoader.dll" "$ORIG_LOADER_HASH"
assert_absent "dry-run leaves no .orig" "$G2/Binaries/Win32/PhysXLoader.dll.orig"
assert_absent "dry-run leaves no physx_par.txt" "$G2/Binaries/Win32/physx_par.txt"
assert_absent "dry-run leaves no install record" "$G2/Binaries/Win32/.unhobblex-installed"
assert_has "dry-run says the install record would be written" "would record install"

# A dry-run on a loader-less game must not leave a marker that can satisfy
# --expect hook from a log alone.
G2B="$TMP/Dry Run No Loader"
make_game "$G2B" 0 1
run --game "$G2B" --install --loader "$NEW_LOADER" --threads 4 --dry-run
assert_rc "dry-run install on a loader-less game exits 0" 0
assert_absent "dry-run leaves no install record on a loader-less game" "$G2B/Binaries/Win32/.unhobblex-installed"
printf '12:00:00 [t1] par: hook installed at core+0x19CE00, ENABLED, 8 threads total\n' > "$G2B/Binaries/Win32/physx_loader.log"
run --game "$G2B" --verify --expect hook
assert_rc "dry-run plus a fresh hook log is not evidence for --expect hook" 3

# A backup without the installed DLL must be reported as absent, not installed.
G2C="$TMP/Backup Without Dll"
make_game "$G2C" 0 1
cp -p -- "$ORIG_LOADER" "$G2C/Binaries/Win32/PhysXLoader.dll.orig"
run --game "$G2C" --verify
assert_rc "verify exits 0 for a backup without the DLL installed" 0
assert_has "verify reports a missing DLL with a backup as absent" "absent (backup exists)"
assert_lacks "verify does not report a missing DLL as installed" "installed (differs from backup)"

# --dry-run --heroic must not touch the config directory at all (no .pre).
HD="$TMP/heroic-dry"
mkdir -p "$HD"
printf '{"1931614212": {"enviromentOptions": []}, "version": "v0", "explicit": true}\n' > "$HD/1931614212.json"
hd_before=$(find "$HD" -mindepth 1 -maxdepth 1 -printf '%f\n' | sort | paste -sd, -)
hd_hash=$(hash_of "$HD/1931614212.json")
run --heroic 1931614212 --config "$HD/1931614212.json" --var PXPAR=12 --dry-run
assert_rc "dry-run --heroic exits 0" 0
assert_eq "dry-run --heroic leaves the config dir unchanged" "$(find "$HD" -mindepth 1 -maxdepth 1 -printf '%f\n' | sort | paste -sd, -)" "$hd_before"
assert_hash "dry-run --heroic leaves the config bytes unchanged" "$HD/1931614212.json" "$hd_hash"

echo
echo "== refusals =="
G3="$TMP/Refuse Game"
make_game "$G3"
cp "$G3/Binaries/Win32/PhysXLoader.dll" "$TMP/foreign.bin"
printf 'not a dll\n' > "$TMP/notpe.dll"
run --game "$G3" --install --loader "$TMP/notpe.dll"
assert_rc "non-PE loader is refused" 1
assert_hash "refused install changed nothing" "$G3/Binaries/Win32/PhysXLoader.dll" "$ORIG_LOADER_HASH"

run --game "$G3" --install --loader "$TMP/does-not-exist.dll"
assert_rc "missing loader is refused" 1
assert_hash "missing loader changed nothing" "$G3/Binaries/Win32/PhysXLoader.dll" "$ORIG_LOADER_HASH"

run --game "$TMP/no-such-game" --install --loader "$NEW_LOADER"
assert_rc "missing game folder is refused" 4

G4="$TMP/Not A Game"
mkdir -p "$G4/Binaries/Win32"
: > "$G4/Binaries/Win32/Other.exe"
run --game "$G4" --install --loader "$NEW_LOADER"
assert_rc "folder without LifeIsStrange.exe is refused" 4

run --game "$G3" --remove
assert_rc "remove with no backup and no marker refuses" 4
assert_hash "refused remove left the file alone" "$G3/Binaries/Win32/PhysXLoader.dll" "$ORIG_LOADER_HASH"

echo
echo "== optional private core =="
G5="$TMP/Core Game"
make_game "$G5"
run --game "$G5" --install --loader "$NEW_LOADER" --core "$NEW_CORE" --threads 6
assert_rc "install with core exits 0" 0
assert_hash "core replaced" "$G5/Binaries/Win32/PhysXCore.dll" "$NEW_CORE_HASH"
assert_hash "core original backed up" "$G5/Binaries/Win32/PhysXCore.dll.orig" "$ORIG_CORE_HASH"
run --game "$G5" --remove
assert_rc "remove with core exits 0" 0
assert_hash "core restored" "$G5/Binaries/Win32/PhysXCore.dll" "$ORIG_CORE_HASH"

echo
echo "== physx_par.txt handling =="
G6="$TMP/Par Game"
make_game "$G6"
printf '7 1 0 0\n' > "$G6/Binaries/Win32/physx_par.txt"
run --game "$G6" --install --loader "$NEW_LOADER"
assert_rc "install exits 0 with an existing par file" 0
assert_eq "existing physx_par.txt is preserved" "$(cat "$G6/Binaries/Win32/physx_par.txt")" "7 1 0 0"
run --game "$G6" --install --loader "$NEW_LOADER" --threads 6 --stats 1 --skip 0 --qm 1
assert_rc "install with explicit threads exits 0" 0
assert_eq "physx_par.txt replaced with all four fields" "$(cat "$G6/Binaries/Win32/physx_par.txt")" "6 1 0 1"

echo
echo "== game shipped without a local loader (marker path) =="
G7="$TMP/Added Loader Game"
make_game "$G7" 0 1
run --game "$G7" --install --loader "$NEW_LOADER" --threads 3
assert_rc "install into a loader-less game exits 0" 0
assert_exists "loader installed" "$G7/Binaries/Win32/PhysXLoader.dll"
assert_exists "added-loader marker written" "$G7/Binaries/Win32/PhysXLoader.dll.added-marker"
assert_absent "no .orig when there was nothing to back up" "$G7/Binaries/Win32/PhysXLoader.dll.orig"
run --game "$G7" --verify
assert_rc "verify on a marker-added loader exits 0" 0
assert_has "verify reports a marker-added loader as managed" "present (added by UnhobbleX; no backup)"
assert_lacks "verify does not report the marker-added loader as unmanaged" "PhysXLoader.dll: present without backup"
run --game "$G7" --remove
assert_rc "remove from a loader-less game exits 0" 0
assert_absent "added loader deleted on remove" "$G7/Binaries/Win32/PhysXLoader.dll"
assert_absent "marker deleted on remove" "$G7/Binaries/Win32/PhysXLoader.dll.added-marker"
run --game "$G7" --verify
assert_rc "verify exits 0 after removing a marker-added loader" 0

# Card repro: a loader-less game with no PhysXCore.dll at all. The script's own
# marker must satisfy verify, and no "not managed" line may appear at all.
G9="$TMP/Added Loader No Core"
make_game "$G9" 0 0
run --game "$G9" --install --loader "$NEW_LOADER" --threads 4
assert_rc "install into a core-less loader-less game exits 0" 0
run --game "$G9" --verify
assert_rc "verify exits 0 on the loader-less install" 0
assert_lacks "verify output contains no unmanaged-file complaint" "not managed"
assert_has "verify reports the added loader as managed" "present (added by UnhobbleX; no backup)"
run --game "$G9" --remove
assert_rc "remove from the core-less loader-less game exits 0" 0
run --game "$G9" --verify
assert_rc "verify exits 0 after restoring the core-less original state" 0
run --game "$G9" --install --loader "$NEW_LOADER" --threads 4
assert_rc "re-install into the cleaned-up game exits 0" 0
assert_absent "second marker install adds no .orig" "$G9/Binaries/Win32/PhysXLoader.dll.orig"
run --game "$G9" --verify
assert_rc "verify exits 0 on a second marker-added install" 0
assert_lacks "verify still contains no unmanaged-file complaint" "not managed"

echo
echo "== loader identical to the build being installed (no backup yet) =="
G8="$TMP/Identical Loader Game"
make_game "$G8" 0 1
cp -p -- "$NEW_LOADER" "$G8/Binaries/Win32/PhysXLoader.dll"
run --game "$G8" --install --loader "$NEW_LOADER" --threads 4
assert_rc "install of an identical loader exits 0" 0
assert_exists ".orig created for an identical existing loader" "$G8/Binaries/Win32/PhysXLoader.dll.orig"
assert_hash ".orig holds the original bytes" "$G8/Binaries/Win32/PhysXLoader.dll.orig" "$NEW_LOADER_HASH"
run --game "$G8" --verify
assert_rc "verify after identical-loader install exits 0" 0
run --game "$G8" --remove
assert_rc "remove after identical-loader install exits 0" 0
assert_hash "remove restores the identical loader" "$G8/Binaries/Win32/PhysXLoader.dll" "$NEW_LOADER_HASH"

echo
echo "== Heroic per-game env wiring =="
H="$TMP/Heroic/GamesConfig"
mkdir -p "$H"
cat > "$H/1931614212.json" <<'JSON'
{
  "1931614212": {
    "winePrefix": "/tmp/prefix",
    "enviromentOptions": [
      {"key": "OTHER", "value": "keep-me"},
      {"key": "WINEDLLOVERRIDES", "value": "old-value"}
    ]
  },
  "version": "v0",
  "explicit": true
}
JSON
HCFG=$H/1931614212.json
H_PRE=$HCFG.pre-unhobblex
H_STATE=$HCFG.unhobblex-setup

run --heroic 1931614212 --config "$H/1931614212.json" --var PXPAR=12 --var WINEDLLOVERRIDES=PhysXLoader=n --var PXPAR_LIS_START_MODE=enhanced
assert_rc "heroic install exits 0" 0
assert_exists "one-time pre backup created" "$H_PRE"
assert_exists "install record created" "$H_STATE"
assert_eq "existing unrelated key preserved" \
  "$(jq -r '.["1931614212"].enviromentOptions[] | select(.key=="OTHER") | .value' "$HCFG")" "keep-me"
assert_eq "existing key replaced, not duplicated" \
  "$(jq -r '[.["1931614212"].enviromentOptions[] | select(.key=="WINEDLLOVERRIDES") | .value] | join(",")' "$HCFG")" "PhysXLoader=n"
assert_eq "three env keys present" \
  "$(jq -r '.["1931614212"].enviromentOptions | length' "$HCFG")" "4"
assert_eq "winePrefix preserved" \
  "$(jq -r '.["1931614212"].winePrefix' "$HCFG")" "/tmp/prefix"

run --heroic 1931614212 --config "$H/1931614212.json" --var PXPAR=12 --var WINEDLLOVERRIDES=PhysXLoader=n --var PXPAR_LIS_START_MODE=enhanced
assert_rc "second heroic install exits 0 (idempotent)" 0
assert_eq "no duplicate keys on re-run" \
  "$(jq -r '.["1931614212"].enviromentOptions | length' "$HCFG")" "4"

run --heroic 1931614212 --config "$H/1931614212.json" --verify
assert_rc "heroic verify exits 0" 0

run --heroic 1931614212 --config "$H/1931614212.json" --remove
assert_rc "heroic remove exits 0" 0
assert_absent "state record removed" "$H_STATE"
assert_eq "overridden key restored to its original value" \
  "$(jq -r '.["1931614212"].enviromentOptions[] | select(.key=="WINEDLLOVERRIDES") | .value' "$HCFG")" "old-value"
assert_eq "unrelated key still preserved" \
  "$(jq -r '.["1931614212"].enviromentOptions[] | select(.key=="OTHER") | .value' "$HCFG")" "keep-me"
assert_eq "env array back to its original two entries" \
  "$(jq -r '.["1931614212"].enviromentOptions | length' "$HCFG")" "2"
assert_exists "removal backup created" "$HCFG.before-unhobblex-remove"

echo
echo "== Heroic --threads wiring =="
run --heroic 1931614212 --config "$H/1931614212.json" --threads 4 --start-mode exact
assert_rc "heroic install with --threads exits 0" 0
assert_eq "heroic --threads writes PXPAR" \
  "$(jq -r '.["1931614212"].enviromentOptions[] | select(.key=="PXPAR") | .value' "$HCFG")" "4"
assert_eq "heroic --start-mode writes PXPAR_LIS_START_MODE" \
  "$(jq -r '.["1931614212"].enviromentOptions[] | select(.key=="PXPAR_LIS_START_MODE") | .value' "$HCFG")" "exact"
assert_eq "heroic --threads applies the loader override default" \
  "$(jq -r '.["1931614212"].enviromentOptions[] | select(.key=="WINEDLLOVERRIDES") | .value' "$HCFG")" "PhysXLoader=n"
assert_eq "no duplicate PXPAR after --threads re-run" \
  "$(jq -r '[.["1931614212"].enviromentOptions[] | select(.key=="PXPAR")] | length' "$HCFG")" "1"
run --heroic 1931614212 --config "$H/1931614212.json" --verify
assert_rc "heroic verify sees --threads values" 0
run --heroic 1931614212 --config "$H/1931614212.json" --remove
assert_rc "heroic remove after --threads exits 0" 0
assert_eq "WINEDLLOVERRIDES restored to its original value after --threads remove" \
  "$(jq -r '.["1931614212"].enviromentOptions[] | select(.key=="WINEDLLOVERRIDES") | .value' "$HCFG")" "old-value"
assert_eq "env array back to its original two entries after --threads remove" \
  "$(jq -r '.["1931614212"].enviromentOptions | length' "$HCFG")" "2"
run --heroic 1931614212 --config "$H/1931614212.json" --start-mode exact
assert_rc "heroic install with --start-mode only exits 0" 0
assert_eq "heroic --start-mode only keeps PXPAR default" \
  "$(jq -r '.["1931614212"].enviromentOptions[] | select(.key=="PXPAR") | .value' "$HCFG")" "12"
assert_eq "heroic --start-mode only keeps WINEDLLOVERRIDES default" \
  "$(jq -r '.["1931614212"].enviromentOptions[] | select(.key=="WINEDLLOVERRIDES") | .value' "$HCFG")" "PhysXLoader=n"
assert_eq "heroic --start-mode only sets the start mode" \
  "$(jq -r '.["1931614212"].enviromentOptions[] | select(.key=="PXPAR_LIS_START_MODE") | .value' "$HCFG")" "exact"
run --heroic 1931614212 --config "$H/1931614212.json" --verify
assert_rc "heroic verify sees --start-mode-only values" 0
run --heroic 1931614212 --config "$H/1931614212.json" --remove
assert_rc "heroic remove after --start-mode-only exits 0" 0
assert_eq "env back to original two entries after --start-mode-only remove" \
  "$(jq -r '.["1931614212"].enviromentOptions | length' "$HCFG")" "2"
run --heroic 1931614212 --config "$H/1931614212.json" --threads 6
assert_rc "heroic --threads alone exits 0" 0
assert_eq "heroic --threads alone keeps start-mode default" \
  "$(jq -r '.["1931614212"].enviromentOptions[] | select(.key=="PXPAR_LIS_START_MODE") | .value' "$HCFG")" "enhanced"
assert_eq "heroic --threads alone keeps loader override default" \
  "$(jq -r '.["1931614212"].enviromentOptions[] | select(.key=="WINEDLLOVERRIDES") | .value' "$HCFG")" "PhysXLoader=n"
run --heroic 1931614212 --config "$H/1931614212.json" --remove
assert_rc "heroic remove after --threads-alone exits 0" 0
run --heroic 1931614212 --config "$H/1931614212.json" --threads 6 --var PXPAR=9
assert_rc "heroic explicit PXPAR overrides --threads exits 0" 0
assert_eq "heroic explicit --var PXPAR wins over --threads" \
  "$(jq -r '.["1931614212"].enviromentOptions[] | select(.key=="PXPAR") | .value' "$HCFG")" "9"
run --heroic 1931614212 --config "$H/1931614212.json" --remove
assert_rc "heroic remove after explicit PXPAR exits 0" 0
assert_eq "env back to original two entries after explicit PXPAR remove" \
  "$(jq -r '.["1931614212"].enviromentOptions | length' "$HCFG")" "2"
run --heroic 1931614212 --config "$H/1931614212.json" --threads 1
assert_rc "heroic --threads 1 is refused" 2

echo
echo "== Heroic --start-mode-var =="
run --heroic 1931614212 --config "$H/1931614212.json" --threads 6 --start-mode exact --start-mode-var PXPAR_MAFIA_START_MODE
assert_rc "heroic install with --start-mode-var exits 0" 0
assert_eq "custom start-mode var gets the chosen mode" \
  "$(jq -r '.["1931614212"].enviromentOptions[] | select(.key=="PXPAR_MAFIA_START_MODE") | .value' "$HCFG")" "exact"
assert_eq "custom start-mode var replaces the LiS name" \
  "$(jq -r '[.["1931614212"].enviromentOptions[] | select(.key=="PXPAR_LIS_START_MODE")] | length' "$HCFG")" "0"
run --heroic 1931614212 --config "$H/1931614212.json" --verify
assert_rc "heroic verify sees the custom start-mode var" 0
run --heroic 1931614212 --config "$H/1931614212.json" --remove
assert_rc "heroic remove after --start-mode-var exits 0" 0
assert_eq "env back to original two entries after --start-mode-var remove" \
  "$(jq -r '.["1931614212"].enviromentOptions | length' "$HCFG")" "2"
run --heroic 1931614212 --config "$H/1931614212.json" --start-mode-var "bad name"
assert_rc "heroic invalid --start-mode-var is refused" 2

echo
echo "== Heroic refusals =="
printf '{ this is not json' > "$H/2222222222.json"
run --heroic 2222222222 --config "$H/2222222222.json"
assert_rc "invalid Heroic JSON is refused" 1
assert_eq "invalid JSON left untouched" "$(cat "$H/2222222222.json")" '{ this is not json'

printf '{"9999999999": {"enviromentOptions": []}}\n' > "$H/8888888888.json"
run --heroic 7777777777 --config "$H/8888888888.json"
assert_rc "unknown game id is refused" 4

run --heroic 1931614212 --config "$H/1931614212.json" --remove
assert_rc "heroic remove without an install record refuses" 4

echo
printf '\n%d passed, %d failed, %d skipped\n' "$PASS" "$FAIL" "$SKIP"
if (( FAIL > 0 )); then exit 1; fi
if (( PASS == 0 )); then exit 2; fi
exit 0