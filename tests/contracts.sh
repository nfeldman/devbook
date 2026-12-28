#!/usr/bin/env bash
# Exercise devbook's ownership, convergence, sentinel, and maintenance contracts.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/devbook-contracts.XXXXXX")"
trap 'rm -rf "$TEST_ROOT"' EXIT

passed=0
total=0

fail() {
  printf 'not ok %d - %s\n' "$total" "$1" >&2
  return 1
}

diagnose() {
  printf '# %s\n' "$1" >&2
  return 1
}

assert_contains() {
  local needle="$1" file="$2"
  grep -Fq "$needle" "$file" || diagnose "expected '$needle' in $file"
}

assert_not_contains() {
  local needle="$1" file="$2"
  if grep -Fq "$needle" "$file"; then
    diagnose "did not expect '$needle' in $file"
  fi
}

run_test() {
  local name="$1"
  shift
  total=$((total + 1))
  # A background subshell, because bash ignores `set -e` for anything called inside
  # an `if`: every assertion but a test's last would otherwise be decorative.
  ( set -e; "$@" ) &
  if wait "$!"; then
    passed=$((passed + 1))
    printf 'ok %d - %s\n' "$total" "$name"
  else
    fail "$name" || true   # keep going; the final count decides the exit status
  fi
}

extract_function() {
  local name="$1" target="$2"
  awk -v signature="${name}()" '
    index($0, signature " {") == 1 { copying=1 }
    copying { print }
    copying && $0 == "}" { exit }
  ' "$ROOT/setup.sh" > "$target"
  [[ -s "$target" ]]
}

test_sentinel_gate_red_and_green() {
  local repo="$TEST_ROOT/sentinel-repo" test_home="$TEST_ROOT/sentinel-home"
  mkdir -p "$repo" "$test_home/.dotfiles.local"
  git -C "$repo" init -q
  printf 'private-marker\n' > "$test_home/.dotfiles.local/sentinels.txt"

  printf 'safe content\n' > "$repo/example.txt"
  git -C "$repo" add example.txt
  HOME="$test_home" bash "$ROOT/githooks/pre-commit"

  printf 'private-marker\n' > "$repo/example.txt"
  git -C "$repo" add example.txt
  if (cd "$repo" && HOME="$test_home" bash "$ROOT/githooks/pre-commit") \
      >"$TEST_ROOT/sentinel.out" 2>&1; then
    diagnose "sentinel gate accepted a staged marker"
    return 1
  fi
  assert_contains "BLOCKED" "$TEST_ROOT/sentinel.out" || return 1

  # A match early in a large diff: a pipe into `grep -q` once let this through.
  { printf 'private-marker\n'; seq 1 200000; } > "$repo/example.txt"
  git -C "$repo" add example.txt
  if (cd "$repo" && HOME="$test_home" bash "$ROOT/githooks/pre-commit") \
      >"$TEST_ROOT/sentinel.out" 2>&1; then
    diagnose "sentinel gate accepted a marker in a large diff"
  fi
  assert_contains "BLOCKED" "$TEST_ROOT/sentinel.out"

  # Content that `git diff` would not show as plain text is still searched.
  local kind
  for kind in nul external badbyte; do
    printf 'safe content\n' > "$repo/example.txt"
    case "$kind" in
      nul)      printf 'a\0b\nprivate-marker\n' > "$repo/example.txt" ;;
      external) printf 'private-marker\n' > "$repo/example.txt"; git -C "$repo" config diff.external true ;;
      badbyte)  printf '\351 private-marker\n' > "$repo/example.txt" ;;
    esac
    git -C "$repo" add example.txt
    if (cd "$repo" && HOME="$test_home" LC_ALL=en_US.UTF-8 bash "$ROOT/githooks/pre-commit") >/dev/null 2>&1; then
      diagnose "sentinel gate accepted a marker hidden by: $kind"
    fi
    git -C "$repo" config --unset diff.external || true
  done

  # If the search itself fails, the gate must block, not pass.
  printf 'safe content\n' > "$repo/example.txt"
  git -C "$repo" add example.txt
  chmod 000 "$test_home/.dotfiles.local/sentinels.txt"
  if (cd "$repo" && HOME="$test_home" bash "$ROOT/githooks/pre-commit") \
      >"$TEST_ROOT/sentinel.out" 2>&1; then
    diagnose "sentinel gate passed without being able to search"
  fi
  assert_contains "could not search" "$TEST_ROOT/sentinel.out"
  rm -f "$test_home/.dotfiles.local/sentinels.txt"
  ln -s /nonexistent "$test_home/.dotfiles.local/sentinels.txt"
  if (cd "$repo" && HOME="$test_home" bash "$ROOT/githooks/pre-commit") 2>/dev/null; then
    diagnose "sentinel gate treated a broken link as no list"
  fi
}

test_real_file_takeover_is_preserved() {
  local function_file="$TEST_ROOT/link-function.sh"
  local source_file="$TEST_ROOT/source.toml" destination="$TEST_ROOT/user.toml"
  extract_function link "$function_file" || return 1
  printf 'baseline\n' > "$source_file"
  printf 'user-owned\n' > "$destination"

  (
    warn() { :; }
    ok() { :; }
    DIVERGED_LIST=""
    # shellcheck source=/dev/null
    source "$function_file"
    link "$source_file" "$destination"
    [[ "$(cat "$destination")" == "user-owned" ]]
    [[ "$DIVERGED_LIST" == *"$destination"* ]]
  )
}

test_marked_block_converges() {
  local function_file="$TEST_ROOT/marked-block-function.sh"
  local destination="$TEST_ROOT/managed.md"
  extract_function ensure_marked_block "$function_file" || return 1
  printf 'human content\n' > "$destination"

  (
    # shellcheck source=/dev/null
    source "$function_file"
    ensure_marked_block "$destination" "<!-- start -->" "<!-- end -->" "first"
    ensure_marked_block "$destination" "<!-- start -->" "<!-- end -->" "second"
  )

  [[ "$(grep -Fc '<!-- start -->' "$destination")" == "1" ]]
  [[ "$(grep -Fc '<!-- end -->' "$destination")" == "1" ]]
  assert_contains "human content" "$destination" || return 1
  assert_contains "second" "$destination" || return 1
  assert_not_contains "first" "$destination" || return 1
}

# A disposable HOME plus a checkout whose `main` holds the current staged files.
maintenance_fixture() { # $1 = name; sets HOME, CHECKOUT, and devbook.sh's functions
  local f
  HOME="$TEST_ROOT/$1/home"
  CHECKOUT="$TEST_ROOT/$1/checkout"
  mkdir -p "$HOME/.config/dev-env" "$CHECKOUT/scripts"
  # shellcheck source=/dev/null
  source "$ROOT/scripts/devbook.sh"
  for f in $STAGED_FILES setup.sh; do cp "$ROOT/$f" "$CHECKOUT/$f"; done
  git -C "$CHECKOUT" init -q -b main
  commit_fixture
  printf 'ran from:        %s\n' "$CHECKOUT" > "$HOME/.config/dev-env/manifest.txt"
  devbook_paths
}

commit_fixture() {
  git -C "$CHECKOUT" add -A
  git -C "$CHECKOUT" -c user.name=t -c user.email=t@example.invalid -c core.hooksPath=/dev/null commit -qm fixture
}

test_sync_follows_main_only() {
  (
    maintenance_fixture sync
    mkdir -p "$HOME/.dotfiles.local"
    printf 'private half\n' > "$OVERLAY_BRIEF"
    printf 'stale\n' > "$COMPOSED_BRIEF"
    cmd_sync >/dev/null
    cmp "$ROOT/AGENTS.md" "$STAGE/AGENTS.md"
    [[ ! -w "$STAGE/AGENTS.md" ]]
    assert_contains "private half" "$COMPOSED_BRIEF"
    [[ "$(stat -f %Lp "$COMPOSED_BRIEF")" == 600 ]]

    # main moves while an unrelated edit is still uncommitted
    printf '# committed\n' >> "$CHECKOUT/zellij.kdl"
    commit_fixture
    printf 'uncommitted\n' >> "$CHECKOUT/AGENTS.md"
    cmd_sync >/dev/null
    assert_contains "# committed" "$STAGE/zellij.kdl"
    assert_not_contains "uncommitted" "$STAGE/AGENTS.md"

    commit_fixture
    cmd_sync >/dev/null
    assert_contains "uncommitted" "$STAGE/AGENTS.md"
    assert_contains "uncommitted" "$COMPOSED_BRIEF"

    # A staged copy that drifted converges even though main has not moved.
    chmod u+w "$STAGE/AGENTS.md"; printf 'hand-edited-marker\n' >> "$STAGE/AGENTS.md"
    cmd_sync >/dev/null
    assert_not_contains "hand-edited-marker" "$STAGE/AGENTS.md"

    # The documented form: the staged script runs directly.
    # (To a file: `grep -q` closing a pipe early would fail under pipefail.)
    "$STAGE/devbook.sh" schedule show > "$TEST_ROOT/sync/schedule.out"
    assert_contains "$LABEL" "$TEST_ROOT/sync/schedule.out"
  )
}

test_sync_uses_mains_file_list() {
  (
    maintenance_fixture file-list
    cmd_sync >/dev/null
    git -C "$CHECKOUT" rm -q zellij.kdl
    printf 'new\n' > "$CHECKOUT/added.conf"
    sed 's/ zellij.kdl / added.conf /' "$ROOT/scripts/devbook.sh" > "$CHECKOUT/scripts/devbook.sh"
    commit_fixture
    cmd_sync >/dev/null   # still the OLD functions, as in the staged script
    assert_contains "new" "$STAGE/added.conf"
    cmp "$CHECKOUT/scripts/devbook.sh" "$STAGE/devbook.sh"
  )
}

test_check_never_downloads() {
  (
    maintenance_fixture offline
    # shellcheck disable=SC2016
    runs_ok sh -c '[ "$RUSTUP_AUTO_INSTALL" = 0 ] && [ "$HTTPS_PROXY" = http://127.0.0.1:9 ] && [ "$https_proxy" = http://127.0.0.1:9 ]'
  )
}

test_mise_upgrade_holds_runtimes_with_addons() {
  (
    maintenance_fixture mise
    local d="$TEST_ROOT/mise/installs" log="$TEST_ROOT/mise/log"
    mkdir -p "$d/node/lib/node_modules/npm" "$d/node/lib/node_modules/claude" "$d/python/lib/python3.12/site-packages/pip-1.dist-info"
    mise() {
      case "$1" in
        ls) printf '{"node":[{"version":"1","requested_version":"lts","install_path":"%s/node"}],"python":[{"version":"1","requested_version":"3","install_path":"%s/python"}]}' "$d" "$d" ;;
        latest) echo 2 ;;
        *) echo "$*" >> "$log" ;;
      esac
    }
    upgrade_mise >/dev/null
    assert_contains "install python@2" "$log"
    assert_not_contains "node" "$log"
    assert_contains "node is held at 1 (2 is available): 1 package(s) live inside it, such as claude" "$STATE/held-runtimes"
    mise() { return 1; }
    if upgrade_mise >/dev/null 2>&1; then diagnose "a failed mise listing was reported as success"; fi
  )
}

test_interrupted_rust_repair_resumes() {
  (
    maintenance_fixture rust-resume
    RUSTUP_HOME="$TEST_ROOT/rust-resume/rustup"
    mkdir -p "$RUSTUP_HOME/toolchains/stable-test-host" "$RUSTUP_HOME/devbook-repair.abc/toolchain"
    echo original > "$RUSTUP_HOME/devbook-repair.abc/toolchain/marker"
    rustup() { [[ "$1" == show ]] && echo "Default host: test-host"; }
    recover_rust >/dev/null
    [[ "$(cat "$RUSTUP_HOME/toolchains/stable-test-host/marker")" == original ]]
    [[ ! -e "$RUSTUP_HOME/devbook-repair.abc" ]]
  )
}

test_sync_refuses_broken_shell() {
  (
    maintenance_fixture broken-sync
    cmd_sync >/dev/null
    printf 'if then (\n' >> "$CHECKOUT/zshrc-additions.zsh"
    printf 'also new\n' >> "$CHECKOUT/AGENTS.md"
    commit_fixture
    if cmd_sync >/dev/null 2>&1; then diagnose "sync accepted broken shell"; fi
    cmp "$ROOT/zshrc-additions.zsh" "$STAGE/zshrc-additions.zsh"
    cmp "$ROOT/AGENTS.md" "$STAGE/AGENTS.md"
  )
}

test_check_executes_tools() {
  (
    maintenance_fixture tools
    local bin="$TEST_ROOT/tools/bin" c
    mkdir -p "$bin"
    printf 'brew_formula ripgrep rg   # why\nbrew_formula eza          # why\n' > "$CHECKOUT/setup.sh"
    commit_fixture
    for c in $(baseline_commands < "$CHECKOUT/setup.sh"); do
      printf '#!/bin/sh\nexit 0\n' > "$bin/$c"; chmod +x "$bin/$c"
    done
    [[ -x "$bin/rg" && -x "$bin/eza" && ! -e "$bin/ripgrep" ]]
    PATH="$bin:/usr/bin:/bin"
    check_tools
    [[ -z "$PROBLEMS" ]]
    # The original incident: a shim on PATH whose real binary is gone.
    printf '#!/bin/sh\nexit 1\n' > "$bin/cargo"
    check_tools
    [[ "$PROBLEMS" == "cargo is installed but does not run"* ]]
  )
}

test_check_flags_missing_job_runtime() {
  (
    maintenance_fixture jobs
    local installs="$HOME/.local/share/mise/installs/python"
    mkdir -p "$AGENTS_DIR" "$installs/3.12.1"
    printf '<?xml version="1.0"?><plist version="1.0"><dict><key>P</key><string>%s/3.12.1/bin:%s/3.12.2/bin</string></dict></plist>\n' \
      "$installs" "$installs" > "$AGENTS_DIR/example.plist"
    check_jobs
    [[ "$PROBLEMS" == *"example uses"*"3.12.2"* && "$PROBLEMS" != *"3.12.1,"* ]]
  )
}

test_upgrade_layers_are_independent() {
  (
    maintenance_fixture layers
    local ran="$TEST_ROOT/layers/ran"
    upgrade_brew() { return 1; }
    upgrade_mise() { echo mise >> "$ran"; }
    upgrade_rust() { echo rust >> "$ran"; }
    upgrade_lean() { echo lean >> "$ran"; }
    devbook_path() { :; }
    cmd_check() { :; }
    if cmd_upgrade >/dev/null; then diagnose "a failed layer was reported as success"; fi
    [[ "$(paste -sd, - < "$ran")" == "mise,rust,lean" ]]
    [[ ! -e "$STATE/last-upgrade" ]]
    upgrade_brew() { :; }
    cmd_upgrade >/dev/null
    [[ -e "$STATE/last-upgrade" ]]
  )
}

test_failed_rust_repair_restores_toolchain() {
  (
    maintenance_fixture rust
    RUSTUP_HOME="$TEST_ROOT/rust/rustup"
    mkdir -p "$RUSTUP_HOME/toolchains/stable-test-host" "$RUSTUP_HOME/update-hashes"
    echo original > "$RUSTUP_HOME/toolchains/stable-test-host/marker"
    echo hash > "$RUSTUP_HOME/update-hashes/stable-test-host"
    rustup() {
      case "$1 ${2:-}" in
        "show ") echo "Default host: test-host" ;;
        "toolchain install") mkdir -p "$RUSTUP_HOME/toolchains/stable-test-host"; return 1 ;;
        "target list"|"component list") : ;;
        *) return 1 ;;
      esac
    }
    if repair_rust >/dev/null; then diagnose "a failed reinstall was reported as success"; fi
    [[ "$(cat "$RUSTUP_HOME/toolchains/stable-test-host/marker")" == original ]]
    [[ "$(cat "$RUSTUP_HOME/update-hashes/stable-test-host")" == hash ]]
  )
}

test_daily_notifies_once_per_problem_set() {
  (
    maintenance_fixture notify
    local sent="$TEST_ROOT/notify/sent"
    : > "$sent"
    notify() { echo "$1" >> "$sent"; }
    cmd_sync() { :; }
    cmd_check() { PROBLEMS=$'first\n'; return 1; }
    cmd_daily || true
    cmd_daily || true
    [[ "$(wc -l < "$sent" | tr -d ' ')" == 1 ]]
    cmd_check() { PROBLEMS=$'second\n'; return 1; }
    cmd_daily || true
    [[ "$(wc -l < "$sent" | tr -d ' ')" == 2 ]]
    # The reason a sync failed must reach the report, not vanish with stdout.
    cmd_sync() { echo "sync: the reason"; return 1; }
    cmd_check() { PROBLEMS="$SYNC_FAILURE"$'\n'; return 1; }
    cmd_daily >/dev/null || true
    assert_contains "sync: the reason" "$sent"
    render_plist | plutil -lint - >/dev/null
  )
}

# Every file under a directory, with its content hash and mode.
tree_state() { find "$1" -type f -exec stat -f '%N %Lp' {} + -exec shasum {} + | sort; }

test_sync_dry_run_changes_nothing() {
  (
    maintenance_fixture sync-dry
    local out="$TEST_ROOT/sync-dry/out" before
    mkdir -p "$HOME/.dotfiles.local"
    printf 'private half\n' > "$OVERLAY_BRIEF"
    printf 'stale\n' > "$COMPOSED_BRIEF"
    devbook_main sync >/dev/null
    printf 'new-on-main\n' >> "$CHECKOUT/AGENTS.md"
    commit_fixture
    rm -f "$STAGE/zellij.kdl"
    before="$(tree_state "$HOME")"
    devbook_main sync --dry-run > "$out"
    [[ "$(tree_state "$HOME")" == "$before" ]]
    assert_contains "would refresh AGENTS.md" "$out"
    assert_contains "+new-on-main" "$out"
    assert_contains "would add zellij.kdl" "$out"
    assert_contains "would refresh the composed agent brief" "$out"
    assert_not_contains "private half" "$out"
    assert_not_contains "starship.toml" "$out"
    # After the real sync, the preview must have nothing left to report.
    devbook_main sync >/dev/null
    devbook_main sync --dry-run > "$out"
    assert_contains "everything already matches main" "$out"
    assert_not_contains "would" "$out"
    # A private half that sync could not read is a failure, not a refresh.
    chmod 000 "$OVERLAY_BRIEF"
    if devbook_main sync --dry-run > "$out"; then diagnose "an unreadable brief was previewed as success"; fi
    assert_contains "would fail" "$out"
  )
}

test_upgrade_dry_run_changes_nothing() {
  (
    maintenance_fixture upgrade-dry
    local d="$TEST_ROOT/upgrade-dry" out="$TEST_ROOT/upgrade-dry/out" log="$TEST_ROOT/upgrade-dry/log" before
    mkdir -p "$d/node/lib/node_modules/claude" "$d/bun"
    : > "$log"
    devbook_path() { :; }
    brew() {
      [[ "${HOMEBREW_NO_AUTO_UPDATE:-}" == 1 && -d "${HOMEBREW_CACHE:-}" ]] || echo "brew without isolation" >> "$log"
      [[ "$*" == "upgrade --dry-run" ]] || echo "brew $*" >> "$log"
      printf 'Bottle Manifest noise\nripgrep 15 -> 16\n'
    }
    mise() {
      case "$1" in
        ls) printf '{"node":[{"version":"1","requested_version":"lts","install_path":"%s/node"}],"bun":[{"version":"1","requested_version":"latest","install_path":"%s/bun"}]}' "$d" "$d" ;;
        latest) echo 2 ;;
        *) echo "mise $*" >> "$log" ;;
      esac
    }
    rustup() {
      case "$1" in
        run) : ;;
        check) echo "stable - update available"; return 100 ;;
        *) echo "rustup $*" >> "$log" ;;
      esac
    }
    elan() { if [[ "$*" == "toolchain list" ]]; then echo "leanprover/lean4:v4.1.0 (default)"; else echo "elan $*" >> "$log"; fi; }
    curl() { echo '{"stable":[{"name":"v4.10.0"}]}'; }
    before="$(tree_state "$HOME")"
    devbook_main upgrade --dry-run > "$out"
    [[ "$(tree_state "$HOME")" == "$before" ]]
    [[ ! -s "$log" ]] || diagnose "dry run called: $(paste -sd, - < "$log")"
    assert_contains "ripgrep 15 -> 16" "$out"
    assert_not_contains "noise" "$out"
    assert_contains "node is held at 1 (2 is available)" "$out"
    assert_contains "bun 2 would be installed beside 1" "$out"
    assert_contains "stable - update available" "$out"
    assert_contains "Lean v4.10.0 would be installed" "$out"
    # Broken Rust is described, not repaired; a failed lookup is not a clean preview.
    rustup() { [[ "$1" == run ]] || echo "rustup $*" >> "$log"; return 1; }
    curl() { return 22; }
    brew() { echo "Error: Failed to download JSON API file"; return 1; }
    if devbook_main upgrade --dry-run > "$out"; then diagnose "a failed lookup was reported as success"; fi
    [[ ! -s "$log" ]]
    assert_contains "dev-up would try to repair it" "$out"
    assert_contains "Could not preview: brew lean" "$out"
    assert_contains "Failed to download JSON API" "$out"
    assert_not_contains "packages are current" "$out"
  )
}

test_mistyped_arguments_run_nothing() {
  (
    maintenance_fixture args
    local ran="$TEST_ROOT/args/ran" args rc
    devbook_path() { :; }
    cmd_upgrade() { echo upgrade >> "$ran"; }
    cmd_sync() { echo sync >> "$ran"; }
    cmd_daily() { echo daily >> "$ran"; }
    cmd_schedule() { echo schedule >> "$ran"; }
    for args in "upgrade --dryrun" "upgrade -n" "sync --dry" "daily --dry-run" "schedule install --dry-run"; do
      rc=0
      # shellcheck disable=SC2086  # split on purpose
      devbook_main $args 2>/dev/null || rc=$?
      [[ "$rc" == 2 ]] || diagnose "'$args' was accepted"
    done
    [[ ! -e "$ran" ]]
  )
}

run_test "sentinel gate passes safe input and rejects a staged marker" test_sentinel_gate_red_and_green
run_test "a real destination file remains user-owned" test_real_file_takeover_is_preserved
run_test "managed blocks converge without touching surrounding content" test_marked_block_converges
run_test "sync stages committed main, never uncommitted edits" test_sync_follows_main_only
run_test "sync follows main's own file list" test_sync_uses_mains_file_list
run_test "check runs tools with downloads disabled" test_check_never_downloads
run_test "mise upgrades hold runtimes that carry add-on packages" test_mise_upgrade_holds_runtimes_with_addons
run_test "an interrupted Rust repair resumes from the original" test_interrupted_rust_repair_resumes
run_test "sync changes nothing when main has a shell syntax error" test_sync_refuses_broken_shell
run_test "check executes tools and catches a dead shim" test_check_executes_tools
run_test "check flags a scheduled job whose runtime is gone" test_check_flags_missing_job_runtime
run_test "one failed upgrade layer does not stop the others" test_upgrade_layers_are_independent
run_test "a failed Rust repair restores the old toolchain" test_failed_rust_repair_restores_toolchain
run_test "daily notifies once per distinct problem set" test_daily_notifies_once_per_problem_set
run_test "sync --dry-run reports changes and makes none" test_sync_dry_run_changes_nothing
run_test "upgrade --dry-run reports changes and makes none" test_upgrade_dry_run_changes_nothing
run_test "mistyped arguments run nothing" test_mistyped_arguments_run_nothing

printf 'Contract tests passed: %d/%d\n' "$passed" "$total"
[[ "$passed" == "$total" ]]
