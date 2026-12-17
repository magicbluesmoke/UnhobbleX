#!/usr/bin/env bash
# unhobblex-setup.sh - install/remove the UnhobbleX PhysX loader (and an optional
# private PhysX core) for a Linux/Proton game, and wire that game's environment in
# Heroic. This is the Linux equivalent of the Windows panel's setup/remove step for
# the files it manages: it does not build the loader, patch a core, draw the overlay,
# or run benchmarks. Those stay on the Windows side (build.bat) or need the core lane.
#
# The game must be closed. Backups are kept next to the files as <file>.orig and are
# never replaced by an already-patched file; --remove restores them and deletes the
# runtime files the loader writes (physx_par.txt, physx_loader.log,
# unhobblex_working.txt, the added-loader marker).
#
# Usage:
#   unhobblex-setup.sh --game DIR --install [--loader FILE] [--core FILE]
#                      [--threads N] [--stats 0|1] [--skip 0|1] [--qm 0|1]
#                      [--dry-run] [--force]
#   unhobblex-setup.sh --game DIR --remove [--dry-run] [--force]
#   unhobblex-setup.sh --game DIR --verify [--expect hook]
#   unhobblex-setup.sh --heroic ID [--var K=V ...] [--threads N] [--start-mode MODE]
#                      [--remove] [--verify] [--config PATH] [--dry-run]
#   unhobblex-setup.sh --help
#
# --game may be the install root (.../Life is Strange) or its Binaries/Win32 folder.
# --loader is the built PhysXLoader.dll (build on Windows with tools/UnhobbleX/build.bat);
# without it the script refuses rather than installing a stock loader that cannot hook.
# --core optionally installs a private PhysXCore.dll (e.g. a pinned 2.8.3 runtime);
# the shipped core is used when omitted.
#
# Exit codes: 0 ok, 1 failure, 2 usage, 3 verification not met, 4 unsafe/refused.

set -euo pipefail

PROG=${0##*/}

DRY_RUN=0
FORCE=0
ACTION=""
GAME_DIR=""
BIN_DIR=""
LOADER=""
CORE=""
THREADS=""
PAR_EXPLICIT=0
STATS=0
SKIP=0
QM=0
EXE="LifeIsStrange.exe"
HEROIC_ID=""
HEROIC_CONFIG=""
HEROIC_REMOVE=0
HEROIC_VERIFY=0
EXPECT=""
VAR_ARGS=()
START_MODE=""
START_MODE_VAR="PXPAR_LIS_START_MODE"

log()  { printf '%s: %s\n' "$PROG" "$*"; }
warn() { printf '%s: warning: %s\n' "$PROG" "$*" >&2; }
die()  { local code=${2:-1}; printf '%s: error: %s\n' "$PROG" "$1" >&2; exit "$code"; }

usage() {
  cat <<'EOF'
unhobblex-setup.sh - install/remove the UnhobbleX PhysX loader + private core, and
wire a game's environment in Heroic. Linux equivalent of the panel's setup/remove
step for the files it manages (no build, no overlay, no benchmarks).

Install:
  unhobblex-setup.sh --game DIR --install --loader FILE [--core FILE]
                     [--threads N] [--stats 0|1] [--skip 0|1] [--qm 0|1]
Remove:
  unhobblex-setup.sh --game DIR --remove [--force]
Verify:
  unhobblex-setup.sh --game DIR --verify [--expect hook]
Heroic:
  unhobblex-setup.sh --heroic ID [--var K=V ...] [--threads N] [--start-mode MODE]
                     [--start-mode-var NAME] [--remove] [--verify] [--config PATH]

--game is the install root or its Binaries/Win32 folder. --loader is the built
PhysXLoader.dll (build on Windows with tools/UnhobbleX/build.bat); without it the
script refuses instead of installing a stock loader that cannot hook. --core
optionally installs a private PhysXCore.dll; the shipped core is used when omitted.

The game must be closed. Backups are <file>.orig and are never replaced by an
already-patched file. --remove restores them and deletes physx_par.txt,
physx_loader.log, unhobblex_working.txt, the install record and the
added-loader marker. Heroic keeps
a one-time <appid>.json.pre-unhobblex and a <appid>.json.unhobblex-setup record,
so --remove undoes exactly this script's keys.

Exit codes: 0 ok, 1 failure, 2 usage, 3 verification not met, 4 unsafe/refused.
EOF
}

sha256() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum -- "$1" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 -- "$1" | awk '{print $1}'
  else
    die "need sha256sum or shasum to verify file hashes" 1
  fi
}

is_pe32() {
  command -v file >/dev/null 2>&1 || return 0   # no `file`: skip the sanity check
  file -b -- "$1" 2>/dev/null | grep -qE 'PE32(\+)? executable'
}

check_pe32() {
  is_pe32 "$1" || die "not a 32-bit Windows PE DLL: $1" 1
}

# Resolve the folder that holds the game's binaries. Accepts the install root or
# the Binaries/Win32 folder itself.
resolve_bin_dir() {
  local root=$1
  [[ -d $root ]] || die "game folder not found: $root" 4
  if [[ -f $root/Binaries/Win32/$EXE ]]; then
    printf '%s\n' "$root/Binaries/Win32"
  elif [[ -f $root/$EXE ]]; then
    printf '%s\n' "$root"
  else
    die "no $EXE under $root (looked in $root and $root/Binaries/Win32); pass --exe NAME.exe for another game" 4
  fi
}

# Panel-faithful backup: <file>.orig is the original. If the file in place is that
# same original, leave the backup alone. If there is no backup yet, take one. If the
# file is something else (a newer patch from another tool), do not reinterpret it as
# the original - leave the backup and warn.
ensure_backup() {
  local f=$1 bak=$1.orig
  [[ -f $f ]] || die "missing file: $f" 1
  if [[ -e $bak ]]; then
    if cmp -s -- "$f" "$bak"; then
      return 0
    fi
    warn "$f differs from its backup $bak; leaving the backup untouched (remove will restore it)"
    return 0
  fi
  cp -p -- "$f" "$bak"
  log "backed up $f -> $bak"
}

# Install src over dst atomically (same directory, so mv is a rename) and verify the
# bytes that landed. The backup is made here, never from a patched file.
install_file() {
  local src=$1 dst=$2 bak=$2.orig tmp
  [[ -f $src ]] || die "loader/core not found: $src" 1
  check_pe32 "$src"
  if [[ ! -e $dst ]]; then
    if (( DRY_RUN )); then
      printf '  [dry-run] install %s (no existing file; marker written)\n' "$dst"
      return 0
    fi
    cp -p -- "$src" "$dst"
    printf 'This loader was added by unhobblex-setup.sh; the game shipped without a local PhysXLoader.dll.\n' > "$dst.added-marker"
    log "installed $dst (game had no local loader; marker written)"
    return 0
  fi
  if cmp -s -- "$src" "$dst"; then
    if [[ ! -e $bak && ! -e $dst.added-marker ]]; then
      if (( DRY_RUN )); then
        printf '  [dry-run] identical build already in place; would back up %s -> %s\n' "$dst" "$bak"
      else
        ensure_backup "$dst"
      fi
    fi
    log "$dst already holds that build; nothing to do"
    return 0
  fi
  if (( DRY_RUN )); then
    if [[ -e $bak ]]; then
      printf '  [dry-run] replace %s with %s (backup %s already current)\n' "$dst" "$src" "$bak"
    else
      printf '  [dry-run] replace %s with %s (would back up existing file to %s)\n' "$dst" "$src" "$bak"
    fi
    return 0
  fi
  ensure_backup "$dst"
  tmp=$(mktemp "$dst.unhobblex.XXXXXX")
  cp -- "$src" "$tmp"
  chmod --reference="$dst" -- "$tmp" 2>/dev/null || chmod 644 -- "$tmp"
  cmp -s -- "$tmp" "$src" || { rm -f -- "$tmp"; die "staged copy of $src does not match" 1; }
  mv -f -- "$tmp" "$dst"
  log "installed $dst"
}

# physx_par.txt format (loader/par.c): "<total threads> [stats 0/1] [skip 0/1] [qm 0/1]".
write_par() {
  local bin=$1
  local f=$bin/physx_par.txt tmp line
  if (( STATS == 0 && SKIP == 0 && QM == 0 )); then
    line=$THREADS
  else
    line="$THREADS $STATS $SKIP $QM"
  fi
  if (( DRY_RUN )); then
    printf '  [dry-run] write %s = %s\n' "$f" "$line"
    return 0
  fi
  tmp=$(mktemp "$bin/.unhobblex-par.XXXXXX")
  printf '%s\n' "$line" > "$tmp"
  mv -f -- "$tmp" "$f"
  log "wrote $f: $line"
}

default_threads() {
  local n
  n=$(getconf _NPROCESSORS_ONLN 2>/dev/null || nproc)
  (( n > 1 )) || n=1
  printf '%s\n' "$n"
}

# ---------------------------------------------------------------- install / remove

install_game() {
  BIN_DIR=$(resolve_bin_dir "$GAME_DIR")
  [[ -n $LOADER ]] || die "--install needs --loader PATH (a built loader; the script will not substitute a stock one)" 2
  [[ -f $LOADER ]] || die "--loader not found: $LOADER" 1
  check_pe32 "$LOADER"
  if [[ -n $CORE ]]; then
    [[ -f $CORE ]] || die "--core not found: $CORE" 1
    check_pe32 "$CORE"
  fi

  if (( PAR_EXPLICIT )); then
    if [[ ! $THREADS =~ ^[0-9]+$ ]] || (( THREADS < 2 )); then
      die "--threads must be an integer >= 2" 2
    fi
  else
    if [[ -e $BIN_DIR/physx_par.txt ]]; then
      log "keeping existing physx_par.txt: $(tr '\n' ' ' < "$BIN_DIR/physx_par.txt") (use --threads to replace it)"
      THREADS=""
    else
      THREADS=$(default_threads)
      log "no --threads given and no physx_par.txt; using $THREADS (nproc)"
    fi
  fi

  install_file "$LOADER" "$BIN_DIR/PhysXLoader.dll"
  if [[ -n $CORE ]]; then
    install_file "$CORE" "$BIN_DIR/PhysXCore.dll"
  fi

  if [[ -n $THREADS ]]; then
    write_par "$BIN_DIR" "$THREADS" "$STATS" "$SKIP" "$QM"
  fi
  write_install_marker "$BIN_DIR"
}

# Record what was installed and when. Without this, --verify --expect hook
# could be satisfied by a log from an earlier build/core swap.
write_install_marker() {
  local d=$1 m=$1/.unhobblex-installed tmp
  if (( DRY_RUN )); then
    printf '[dry-run] would record install in %s\n' "$m"
    return 0
  fi
  tmp=$(mktemp "$m.XXXXXX")
  {
    printf 'installed_epoch=%s\n' "$(date -u +%s)"
    printf 'installed_utc=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    if [[ -f $d/PhysXLoader.dll ]]; then
      printf 'loader_sha256=%s\n' "$(sha256 "$d/PhysXLoader.dll")"
    fi
    if [[ -f $d/PhysXCore.dll ]]; then
      printf 'core_sha256=%s\n' "$(sha256 "$d/PhysXCore.dll")"
    fi
  } > "$tmp"
  chmod 644 -- "$tmp" 2>/dev/null || true
  mv -f -- "$tmp" "$m"
  log "recorded install in $m (launch the game to attach runtime evidence)"
}

remove_game() {
  BIN_DIR=$(resolve_bin_dir "$GAME_DIR")
  local f bak marker removed=0 n
  for f in "$BIN_DIR/PhysXLoader.dll" "$BIN_DIR/PhysXCore.dll"; do
    bak=$f.orig
    marker=$f.added-marker
    managed=0
    if [[ -e $bak || -e $marker ]]; then managed=1; fi
    if (( managed )); then
      if [[ -e $bak ]]; then
        if (( DRY_RUN )); then
          printf '  [dry-run] restore %s from %s\n' "$f" "$bak"
          continue
        fi
        cp -p -- "$bak" "$f"
        cmp -s -- "$f" "$bak" || die "restore failed for $f" 1
        log "restored $f from $bak"
        removed=$((removed + 1))
      else
        if (( DRY_RUN )); then
          printf '  [dry-run] delete %s (added by UnhobbleX, no backup)\n' "$f"
          continue
        fi
        rm -f -- "$f" "$marker"
        log "deleted $f (added by UnhobbleX; no original to restore)"
        removed=$((removed + 1))
      fi
    elif [[ -e $f ]]; then
      if (( FORCE )); then
        warn "$f has no backup and no added-loader marker; --force will delete it"
        if (( ! DRY_RUN )); then rm -f -- "$f"; log "deleted $f (--force)"; removed=$((removed + 1)); fi
      elif [[ $f == *PhysXLoader.dll ]]; then
        die "refusing to remove $f: no .orig backup and no added-loader marker. If this file is UnhobbleX's, restore its backup first; if it is the game's own, this folder was not modified by this script." 4
      else
        log "$f is not managed by this script (no backup/marker); leaving it alone"
      fi
    else
      log "$f absent; nothing to restore"
    fi
  done

  for n in physx_par.txt physx_loader.log unhobblex_working.txt; do
    if [[ -e $BIN_DIR/$n ]]; then
      if (( DRY_RUN )); then printf '  [dry-run] delete %s\n' "$BIN_DIR/$n"; continue; fi
      rm -f -- "$BIN_DIR/$n"
      log "deleted $BIN_DIR/$n"
    fi
  done
  if [[ -e $BIN_DIR/.unhobblex-installed ]]; then
    if (( DRY_RUN )); then printf '  [dry-run] delete %s\n' "$BIN_DIR/.unhobblex-installed"
    else rm -f -- "$BIN_DIR/.unhobblex-installed"; log "deleted $BIN_DIR/.unhobblex-installed"; fi
  fi
  (( removed > 0 )) || log "game files were already in their original state"
}

verify_game() {
  BIN_DIR=$(resolve_bin_dir "$GAME_DIR")
  local problems=0 f bak state newest cand log hook mismatch marker epoch iev
  for f in "$BIN_DIR/PhysXLoader.dll" "$BIN_DIR/PhysXCore.dll"; do
    if [[ $f == *PhysXCore.dll && ! -e $f.orig && ! -e $f.added-marker ]]; then
      if [[ -e $f ]]; then
        printf '  %s: not managed by this script (no backup/marker); skipped\n' "$f"
      fi
      continue
    fi
    [[ -e $f.orig || -e $f ]] || continue
    bak=$f.orig
    if [[ -e $bak ]]; then
      if [[ ! -e $f ]]; then
        state="absent (backup exists)"
      elif cmp -s -- "$f" "$bak"; then
        state="original (backup matches)"
      else
        state="installed (differs from backup)"
      fi
    elif [[ -e $f.added-marker ]]; then
      # remove_game treats an added-loader marker as proof the script owns the
      # file. verify must agree, or a loader-less install (nothing to back up)
      # would be reported as unmanaged and fail after a successful install.
      state="present (added by UnhobbleX; no backup)"
    elif [[ -e $f ]]; then
      state="present without backup (not managed by this script?)"
      problems=$((problems + 1))
    else
      state="absent"
    fi
    if [[ -e $f ]]; then
      printf '  %s\n    sha256 %s\n' "$f" "$(sha256 "$f")"
    fi
    printf '  %s: %s\n' "$f" "$state"
  done

  if [[ -e $BIN_DIR/physx_par.txt ]]; then
    printf '  physx_par.txt: %s\n' "$(tr '\n' ' ' < "$BIN_DIR/physx_par.txt")"
  else
    printf '  physx_par.txt: absent\n'
  fi

  # Runtime evidence, only from a log newer than the files it describes.
  log=$BIN_DIR/physx_loader.log
  newest=""
  [[ -e $log ]] && newest=$log
  for cand in "$BIN_DIR"/physx_loader.log.*; do
    [[ -e $cand ]] || continue
    if [[ -z $newest ]] || [[ $cand -nt $newest ]]; then newest=$cand; fi
  done
  if [[ -n $newest && ( ! -e $BIN_DIR/PhysXLoader.dll || $newest -nt $BIN_DIR/PhysXLoader.dll ) ]]; then
    hook=$(grep -h -m1 -E 'par: hook installed' "$newest" 2>/dev/null || true)
    mismatch=$(grep -h -m1 -E 'signature mismatch|hook NOT installed' "$newest" 2>/dev/null || true)
    if [[ -n $hook ]]; then
      suffix=""
      if [[ -e $BIN_DIR/.unhobblex-installed ]]; then
        iev=$(awk -F= '$1 == "installed_epoch" { print $2 }' "$BIN_DIR/.unhobblex-installed")
        if (( $(stat -c %Y -- "$newest") < ${iev:-0} )); then suffix=" (older than the current install record)"; fi
      else
        suffix=" (no install record; may be from a previous build)"
      fi
      printf '  log %s: %s%s\n' "$newest" "$hook" "$suffix"
    elif [[ -n $mismatch ]]; then
      printf '  log %s: %s\n' "$newest" "$mismatch"
    else
      printf '  log %s: no hook or signature-mismatch line\n' "$newest"
    fi
    if [[ -e $BIN_DIR/unhobblex_working.txt ]]; then
      printf '  unhobblex_working.txt: %s\n' "$(tr '\n' ' ' < "$BIN_DIR/unhobblex_working.txt")"
    else
      printf '  unhobblex_working.txt: absent (no parallel work reported)\n'
    fi
  else
    printf '  log: none newer than the installed files (launch the game to produce one)\n'
  fi

  if [[ -n $EXPECT ]]; then
    case $EXPECT in
      hook)
        marker=$BIN_DIR/.unhobblex-installed
        if [[ ! -e $marker ]]; then
          printf 'VERIFY FAILED: no install record (%s).\n' "$marker" >&2
          printf 'Run --install first; --expect hook must describe the current build, not an older launch.\n' >&2
          exit 3
        fi
        epoch=$(awk -F= '$1 == "installed_epoch" { print $2 }' "$marker")
        if [[ -z $newest ]] || [[ ! -e $newest ]] || (( $(stat -c %Y -- "$newest") < ${epoch:-0} )); then
          printf 'VERIFY FAILED: no log newer than the install record (%s).\n' "$marker" >&2
          printf 'Launch the game with this build to produce a fresh log; an older log is not evidence for it.\n' >&2
          exit 3
        fi
        if ! grep -qE 'par: hook installed.*ENABLED' "$newest" 2>/dev/null; then
          printf 'VERIFY FAILED: newest log %s has no "hook installed ... ENABLED" line.\n' "$newest" >&2
          exit 3
        fi
        ;;
      *)
        die "--expect must be hook (or empty for a state check)" 2
        ;;
    esac
  fi
  (( problems == 0 )) || die "verify: $problems file(s) not backed up" 1
  log "verify: file state consistent (see above)"
}

# ---------------------------------------------------------------- Heroic wiring
# Heroic keeps per-game settings in GamesConfig/<appid>.json, with an
# "enviromentOptions" array (Heroic's own spelling) of {key,value}. We merge our
# keys, keep a one-time pre-unhobblex copy, and record exactly which keys we set so
# --remove undoes only those.

heroic_config_dir() {
  if [[ -n $HEROIC_CONFIG ]]; then
    dirname -- "$HEROIC_CONFIG"
    return 0
  fi
  local d
  for d in "$HOME/.var/app/com.heroicgameslauncher.hgl/config/heroic/GamesConfig" \
           "$HOME/.config/Heroic/GamesConfig" \
           "$HOME/.local/share/Heroic/GamesConfig"; do
    if [[ -d $d ]]; then printf '%s\n' "$d"; return 0; fi
  done
  die "Heroic GamesConfig not found; pass --config PATH" 4
}

# Build a JSON array of {key,value} from --var K=V arguments, or the plan defaults.
# Defaults are always present; --threads/--start-mode override PXPAR /
# PXPAR_LIS_START_MODE and explicit --var entries win per key. Later keys of the
# same name replace earlier ones, so the JSON never gets duplicate keys.
heroic_vars_json() {
  local -A map=()
  local -a order=()
  local kv k v
  set_var() {
    k=${1%%=*}
    v=${1#*=}
    if [[ -z ${map[$k]+x} ]]; then
      order+=("$k")
    fi
    map[$k]=$v
  }
  set_var "WINEDLLOVERRIDES=PhysXLoader=n"
  set_var "PXPAR=12"
  set_var "${START_MODE_VAR}=enhanced"
  if (( PAR_EXPLICIT )); then
    set_var "PXPAR=$THREADS"
  fi
  if [[ -n $START_MODE ]]; then
    set_var "${START_MODE_VAR}=$START_MODE"
  fi
  if (( ${#VAR_ARGS[@]} > 0 )); then
    for kv in "${VAR_ARGS[@]}"; do
      set_var "$kv"
    done
  fi
  for k in "${order[@]}"; do
    printf '%s=%s\n' "$k" "${map[$k]}"
  done | jq -R 'split("=") | {key: .[0], value: (.[1:] | join("="))}' | jq -s '.'
}

heroic_apply() {
  local dir=$1
  local id=$2
  local cfg=$dir/$id.json
  local pre=$cfg.pre-unhobblex state vars tmp
  state=$cfg.unhobblex-setup
  [[ -f $cfg ]] || die "no Heroic config for game id $id at $cfg" 4
  jq -e . "$cfg" >/dev/null 2>&1 || die "Heroic config is not valid JSON: $cfg" 1
  jq -e --arg id "$id" 'type == "object" and has($id)' "$cfg" >/dev/null 2>&1 \
    || die "game id $id not present in $cfg" 4
  vars=$(heroic_vars_json)

  if (( HEROIC_REMOVE )); then
    state=$cfg.unhobblex-setup
    [[ -f $state ]] || die "no $state record; refusing to remove Heroic env changes this script did not make" 4
    [[ -e $pre ]] || die "missing $pre; cannot restore the original values" 4
    tmp=$(mktemp "$dir/.unhobblex-heroic.XXXXXX")
    jq --arg id "$id" --slurpfile st "$state" --slurpfile pre "$pre" '
      ($st[0].vars // []) as $mine
      | ($pre[0][ $id ].enviromentOptions // []) as $orig
      | .[$id].enviromentOptions = (
          ((.[$id].enviromentOptions) // [])
          | map(select(.key as $k | ($mine | map(.key) | index($k)) == null))
          + ( $mine | map(.key as $k | ($orig | map(select(.key == $k)) | .[0]) // empty) )
        )
    ' "$cfg" > "$tmp" || { rm -f -- "$tmp"; die "failed to build Heroic config" 1; }
    jq -e . "$tmp" >/dev/null 2>&1 || { rm -f -- "$tmp"; die "resulting Heroic config is not valid JSON" 1; }
    if (( DRY_RUN )); then
      printf '  [dry-run] restore Heroic env for %s from %s\n' "$id" "$pre"
      rm -f -- "$tmp"
      return 0
    fi
    cp -p -- "$cfg" "$cfg.before-unhobblex-remove"
    mv -f -- "$tmp" "$cfg"
    rm -f -- "$state"
    log "removed UnhobbleX keys from $cfg (backup: $cfg.before-unhobblex-remove)"
    return 0
  fi

  if (( ! DRY_RUN )) && [[ ! -e $pre ]]; then
    cp -p -- "$cfg" "$pre"
  fi
  tmp=$(mktemp "$dir/.unhobblex-heroic.XXXXXX")
  jq --arg id "$id" --argjson vars "$vars" '
    .[$id].enviromentOptions = (
      ((.[$id].enviromentOptions) // [])
      | map(select(.key as $k | ($vars | map(.key) | index($k)) == null))
      + $vars
    )
  ' "$cfg" > "$tmp" || { rm -f -- "$tmp"; die "failed to build Heroic config" 1; }
  jq -e . "$tmp" >/dev/null 2>&1 || { rm -f -- "$tmp"; die "resulting Heroic config is not valid JSON" 1; }
  if (( DRY_RUN )); then
    printf '  [dry-run] merge %s into %s (record: %s)\n' "$vars" "$cfg" "$pre"
    rm -f -- "$tmp"
    return 0
  fi
  cp -p -- "$cfg" "$cfg.before-unhobblex"
  mv -f -- "$tmp" "$cfg"
  jq -n --arg id "$id" --arg pre "$pre" --argjson vars "$vars" \
    '{game:$id, pre:$pre, vars:$vars}' > "$state"
  log "wrote Heroic env for $id in $cfg"
  log "  original config kept: $pre"
  log "  keys this script set: $(jq -r '.vars[].key' "$state" | paste -sd, -)"
}

heroic_verify() {
  local dir cfg state kv k v cur ok=0
  dir=$(heroic_config_dir)
  cfg=$dir/$HEROIC_ID.json
  state=$cfg.unhobblex-setup
  [[ -f $cfg ]] || die "no Heroic config for game id $HEROIC_ID at $cfg" 4
  jq -e . "$cfg" >/dev/null 2>&1 || die "Heroic config is not valid JSON: $cfg" 1
  printf '  %s\n' "$cfg"
  if [[ ! -f $state ]]; then
    printf '  no %s record: this script has not wired this game (or it was removed)\n' "$state"
    die "Heroic env verify: no install record" 1
  fi
  while IFS= read -r kv; do
    k=${kv%%=*}; v=${kv#*=}
    cur=$(jq -r --arg id "$HEROIC_ID" --arg k "$k" '.[$id].enviromentOptions[]? | select(.key==$k) | .value' "$cfg" | head -n1)
    if [[ $cur == "$v" ]]; then
      printf '  %s=%s: ok\n' "$k" "$v"
    else
      printf '  %s=%s: MISMATCH (found: %s)\n' "$k" "$v" "${cur:-<absent>}"
      ok=$((ok + 1))
    fi
  done < <(jq -r '.vars[] | "\(.key)=\(.value)"' "$state")
  (( ok == 0 )) || die "Heroic env verify: $ok key(s) missing or different" 1
  log "verify: Heroic env consistent"
}

# ---------------------------------------------------------------- CLI

while (( $# > 0 )); do
  case $1 in
    --game)      GAME_DIR=${2:-}; shift 2 ;;
    --loader)    LOADER=${2:-}; shift 2 ;;
    --core)      CORE=${2:-}; shift 2 ;;
    --threads)   THREADS=${2:-}; PAR_EXPLICIT=1; shift 2 ;;
    --stats)     STATS=${2:-}; shift 2 ;;
    --skip)      SKIP=${2:-}; shift 2 ;;
    --qm)        QM=${2:-}; shift 2 ;;
    --exe)       EXE=${2:-}; shift 2 ;;
    --heroic)    HEROIC_ID=${2:-}; ACTION=heroic; shift 2 ;;
    --config)    HEROIC_CONFIG=${2:-}; shift 2 ;;
    --var)       VAR_ARGS+=("${2:-}"); shift 2 ;;
    --start-mode) START_MODE=${2:-}; shift 2 ;;
    --start-mode-var) START_MODE_VAR=${2:-}; shift 2 ;;
    --install)   ACTION=install; shift ;;
    --remove)    if [[ -n $HEROIC_ID ]]; then HEROIC_REMOVE=1; else ACTION=remove; fi; shift ;;
    --verify)    if [[ -n $HEROIC_ID ]]; then HEROIC_VERIFY=1; else ACTION=verify; fi; shift ;;
    --expect)    EXPECT=${2:-}; shift 2 ;;
    --dry-run)   DRY_RUN=1; shift ;;
    --force)     FORCE=1; shift ;;
    -h|--help)   usage; exit 0 ;;
    *)           die "unknown argument: $1 (try --help)" 2 ;;
  esac
done

if [[ -n $START_MODE ]]; then
  case $START_MODE in
    enhanced|exact|off) ;;
    *) die "--start-mode must be enhanced, exact or off" 2 ;;
  esac
fi
[[ $START_MODE_VAR =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || die "--start-mode-var must be an env var name" 2
if [[ -n $START_MODE ]]; then
  VAR_ARGS+=("$START_MODE_VAR=$START_MODE")
fi

if [[ -n $HEROIC_ID ]]; then
  case $ACTION in
    install|remove|verify) die "use either --game/... or --heroic, not both" 2 ;;
  esac
  if (( HEROIC_REMOVE && HEROIC_VERIFY )); then
    die "--heroic accepts either --remove or --verify, not both" 2
  fi
  if (( HEROIC_REMOVE )); then ACTION=heroic_remove
  elif (( HEROIC_VERIFY )); then ACTION=heroic_verify
  else ACTION=heroic_install; fi
  # For --heroic, --threads selects PXPAR like it selects physx_par.txt for
  # --game. An explicit --var PXPAR=... wins if the caller gave both.
  if [[ $ACTION == heroic_install ]] && (( PAR_EXPLICIT )); then
    if [[ ! $THREADS =~ ^[0-9]+$ ]] || (( THREADS < 2 )); then
      die "--threads must be an integer >= 2" 2
    fi
  fi
else
  case $ACTION in
    install|remove|verify) ;;
    "") usage; exit 2 ;;
  esac
fi

if [[ -n $GAME_DIR ]]; then
  [[ -d $GAME_DIR ]] || die "game folder not found: $GAME_DIR" 4
  GAME_DIR=$(cd -- "$GAME_DIR" && pwd)
fi

# Guard: the game should be closed (the panel enforces this too). Warn only, because
# Wine's process name is not reliably visible to pgrep and a hard refusal would
# produce false positives.
if [[ $ACTION == install || $ACTION == remove ]] && command -v pgrep >/dev/null 2>&1; then
  if pgrep -f -- "(^|/)LifeIsStrange\.exe($| )" >/dev/null 2>&1; then
    warn "$EXE looks like it is running; close the game before changing its files"
  fi
fi

case $ACTION in
  install)        install_game ;;
  remove)         remove_game ;;
  verify)         verify_game ;;
  heroic_install) heroic_apply "$(heroic_config_dir)" "$HEROIC_ID" ;;
   heroic_remove) heroic_apply "$(heroic_config_dir)" "$HEROIC_ID" ;;
   heroic_verify) heroic_verify ;;
  *)              die "internal: no action selected" 1 ;;
esac