#!/usr/bin/env bash
# The optional home-private config/post-spawn hook (docs/configuration.md
# "Post-spawn hook"). These drive the real spawn path with a fake terminal: a
# successful ship or scout spawn runs the hook with the task id, and a hook that
# is invalid, fails, or hangs is reported without undoing the spawn.
# Hook bodies are single-quoted on purpose: they expand inside the hook.
# shellcheck disable=SC2016
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"
# shellcheck source=tests/secondmate-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/secondmate-helpers.sh"

TMP_ROOT=$(fm_test_tmproot fm-spawn-post-spawn)
SPAWNED_IDS=

# A spawn leaves its per-task temp root /tmp/fm-<id> and the sibling staging
# directory /tmp/fm-<id>+<home-hash>; teardown would remove both.
cleanup_spawn_roots() {
  local id
  for id in $SPAWNED_IDS; do
    rm -rf "/tmp/fm-$id" "/tmp/fm-$id+"*
  done
}
trap cleanup_spawn_roots EXIT

# make_case <name>: a home, a project worktree, a fakebin, and a scout brief.
# Sets CASE_DIR, HOME_DIR, PROJECT_DIR, WT_DIR, FAKEBIN_DIR, CASE_ID, HOOK, HOOK_LOG.
make_case() {
  local name=$1
  CASE_DIR="$TMP_ROOT/$name"
  HOME_DIR="$CASE_DIR/home"
  PROJECT_DIR="$CASE_DIR/project"
  WT_DIR="$CASE_DIR/wt"
  CASE_ID="postspawn${name//-/}$$"
  SPAWNED_IDS="$SPAWNED_IDS $CASE_ID"
  HOOK="$HOME_DIR/config/post-spawn"
  HOOK_LOG="$CASE_DIR/hook.log"
  FAKEBIN_DIR=$(make_spawn_fakebin "$CASE_DIR/fake" codex)
  fm_test_spawn_home "$HOME_DIR" codex
  fm_git_worktree "$PROJECT_DIR" "$WT_DIR" "wt-$name"
  fm_test_spawn_brief "$HOME_DIR" "$CASE_ID"
}

# write_hook <body>: an executable config/post-spawn running <body>.
write_hook() {
  printf '#!/usr/bin/env bash\n%s\n' "$1" > "$HOOK"
  chmod +x "$HOOK"
}

run_scout_spawn() {
  HOOK_LOG="$HOOK_LOG" fm_test_run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" \
    "$CASE_ID" "$PROJECT_DIR" --scout
}

assert_spawned() {  # <out> <status> <label>
  expect_code 0 "$2" "$3: the spawn should still succeed"$'\n'"$1"
  assert_contains "$1" "spawned $CASE_ID " "$3: the spawn did not report success"
  [ -e "$HOME_DIR/state/$CASE_ID.meta" ] || fail "$3: the task record was not kept"
}

test_hook_runs_with_task_id_and_home() {
  local out status
  make_case runs
  write_hook 'printf "%s|%s|%s\n" "$#" "$1" "$FM_HOME" >> "$HOOK_LOG"'
  out=$(run_scout_spawn); status=$?
  assert_spawned "$out" "$status" "a passing hook"
  [ -s "$HOOK_LOG" ] || fail "the post-spawn hook did not run"$'\n'"$out"
  assert_equals "1|$CASE_ID|$(cd "$HOME_DIR" && pwd -P)" "$(cat "$HOOK_LOG")" \
    "the hook did not run exactly once with the task id as its only argument and this home's FM_HOME"
  assert_not_contains "$out" "warning" "a passing hook printed a warning"
  pass "post-spawn hook: runs once with the task id as its only argument and FM_HOME exported"
}

test_absent_hook_is_a_silent_no_op() {
  local out status
  make_case absent
  out=$(run_scout_spawn); status=$?
  assert_spawned "$out" "$status" "no hook"
  assert_not_contains "$out" "warning" "an absent hook printed a warning"
  pass "post-spawn hook: an absent config/post-spawn is a silent no-op"
}

test_failing_hook_warns_but_spawn_succeeds() {
  local out status
  make_case fails
  write_hook 'echo ran >> "$HOOK_LOG"; exit 7'
  out=$(run_scout_spawn); status=$?
  assert_spawned "$out" "$status" "a failing hook"
  [ -s "$HOOK_LOG" ] || fail "the failing hook did not run"
  assert_contains "$out" "warning: post-spawn hook $HOOK exited with status 7" \
    "a failing hook was not reported with its file and exit code"
  pass "post-spawn hook: a non-zero exit warns with the file and status and the spawn still succeeds"
}

test_hung_hook_is_stopped_and_spawn_succeeds() {
  local out status started elapsed
  make_case hangs
  write_hook 'echo started >> "$HOOK_LOG"; exec /bin/sleep 30'
  started=$SECONDS
  out=$(FM_POST_SPAWN_TIMEOUT=1 run_scout_spawn); status=$?
  elapsed=$((SECONDS - started))
  assert_spawned "$out" "$status" "a hung hook"
  [ -s "$HOOK_LOG" ] || fail "the hung hook did not start"
  [ "$elapsed" -lt 20 ] || fail "a hung hook held the spawn for ${elapsed}s despite a 1s bound"
  assert_contains "$out" "warning: post-spawn hook $HOOK was stopped after 1s" \
    "a hung hook was not reported with its file and bound"
  pass "post-spawn hook: a hung hook is stopped at its bound, warned about, and the spawn still succeeds"
}

# A TERM to the spawn while its hook runs (a caller's own timeout, say) comes
# after the worker was launched and recorded, so it must not turn that spawn
# into a reported failure. The hook signals the outermost fm-spawn.sh in its
# nearest run of fm-spawn.sh ancestors (a forked bounding subshell shows the
# same command line), then sleeps past its bound.
test_signal_during_hook_keeps_spawn_successful() {
  local out status
  make_case signal
  write_hook '
pid=$PPID spawn=
while [ "${pid:-1}" -gt 1 ]; do
  case "$(ps -o command= -p "$pid")" in
    *bin/fm-spawn.sh*) spawn=$pid ;;
    *) [ -z "$spawn" ] || break ;;
  esac
  pid=$(ps -o ppid= -p "$pid" | tr -d " ")
done
[ -z "$spawn" ] || { echo "$spawn" >> "$HOOK_LOG"; kill -TERM "$spawn"; }
exec /bin/sleep 30'
  out=$(FM_POST_SPAWN_TIMEOUT=5 run_scout_spawn); status=$?
  [ -s "$HOOK_LOG" ] || fail "the hook could not find and signal its spawn"$'\n'"$out"
  assert_spawned "$out" "$status" "a signal during the hook"
  assert_contains "$out" "warning: post-spawn hook $HOOK was interrupted by SIGTERM" \
    "the interrupted hook was not reported by name"
  pass "post-spawn hook: a signal to the spawn while its hook runs is warned about and the spawn still succeeds"
}

test_invalid_hook_is_not_run_and_warns() {
  local out status
  make_case notexec
  write_hook 'echo ran >> "$HOOK_LOG"'
  chmod -x "$HOOK"
  out=$(run_scout_spawn); status=$?
  assert_spawned "$out" "$status" "a non-executable hook"
  [ ! -e "$HOOK_LOG" ] || fail "a non-executable hook was run"
  assert_contains "$out" "warning: post-spawn hook $HOOK is not an executable regular file" \
    "a non-executable hook was not reported by name"

  make_case symlink
  printf '#!/usr/bin/env bash\necho ran >> "$HOOK_LOG"\n' > "$CASE_DIR/real-hook"
  chmod +x "$CASE_DIR/real-hook"
  ln -s "$CASE_DIR/real-hook" "$HOOK"
  out=$(run_scout_spawn); status=$?
  assert_spawned "$out" "$status" "a symlinked hook"
  [ ! -e "$HOOK_LOG" ] || fail "a symlinked hook was run"
  assert_contains "$out" "warning: post-spawn hook $HOOK is a symlink" \
    "a symlinked hook was not reported by name"
  pass "post-spawn hook: a non-executable or symlinked hook is not run, is warned about, and the spawn still succeeds"
}

# A secondmate is a persistent supervisor, not a task worker, so the per-worker
# hook is not run for its spawn even when the parent home has one.
test_secondmate_spawn_does_not_run_hook() {
  local out status sm_home sm_id=postspawnsm$$
  make_case secondmate
  SPAWNED_IDS="$SPAWNED_IDS $sm_id"
  write_hook 'echo ran >> "$HOOK_LOG"'
  sm_home="$CASE_DIR/fm-homes/$sm_id"
  mkdir -p "$sm_home"
  fm_git_init_commit "$sm_home"
  seed_secondmate_home_marker "$sm_home" "$sm_id"
  printf 'charter\n' > "$sm_home/data/charter.md"
  out=$(HOOK_LOG="$HOOK_LOG" fm_test_run_spawn "$HOME_DIR" "$sm_home" "$FAKEBIN_DIR" \
    "$sm_id" "$sm_home" codex --secondmate); status=$?
  expect_code 0 "$status" "the secondmate spawn should succeed"$'\n'"$out"
  assert_contains "$out" "spawned $sm_id " "the secondmate spawn did not report success"
  [ ! -e "$HOOK_LOG" ] || fail "a secondmate spawn ran the post-spawn hook"
  pass "post-spawn hook: a secondmate spawn does not run it"
}

test_hook_runs_with_task_id_and_home
test_secondmate_spawn_does_not_run_hook
test_hung_hook_is_stopped_and_spawn_succeeds
test_signal_during_hook_keeps_spawn_successful
test_invalid_hook_is_not_run_and_warns
test_absent_hook_is_a_silent_no_op
test_failing_hook_warns_but_spawn_succeeds

echo "# all fm-spawn-post-spawn tests passed"
