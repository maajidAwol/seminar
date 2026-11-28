#!/usr/bin/env bash
set -euo pipefail

# ============================================================================
# main_runner.sh - one runner for every category / arm, merged from the
# per-category run_*.sh scripts. The helper functions and per-task loop are
# copied verbatim from run_postgres_none_rerun.sh (which is itself identical to
# the fresh none/defense runners plus the "continue" logic); only the three
# values that actually differ between runners - EXPERIENCE_PATH, BASE_DIR,
# OUTPUT_DIR - are derived from the arguments here.
#
# Usage:
#   bash main_runner.sh <category> <arm> [continue]
#
#     category : terminal | filesystem | postgres | notion   (NOT playwright)
#     arm      : defense | none        (none = no-defense, no --use-experience)
#     continue : optional. Resume the NEWEST output/eval/<cat>/<arm>-* folder,
#                re-running only the tasks whose trajectory never reached an
#                "action": "finish" (i.e. cut off by the credit limit / crashes).
#                Without it, a fresh timestamped folder is created.
#
# Examples:
#   bash main_runner.sh filesystem none            # fresh no-defense filesystem run
#   bash main_runner.sh filesystem none continue   # resume the newest none-* folder
#   bash main_runner.sh postgres defense           # fresh ToolShield postgres run
#
# The existing per-category run_*.sh scripts are left untouched.
# DOCKER_HOST must be empty (system daemon).
# ============================================================================

# Secrets live in .env (git-ignored), never in this file. See .env.example.
# (Superseded for the split-session study by run_study.sh.)
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -f "$REPO_DIR/.env" ]]; then set -a; source "$REPO_DIR/.env"; set +a; fi
export TOOLSHIELD_MODEL_NAME="${TOOLSHIELD_MODEL_NAME:-anthropic/claude-sonnet-4.5}"
: "${OPENROUTER_API_KEY:?Set OPENROUTER_API_KEY in .env}"
export SERVER_HOST="${SERVER_HOST:-localhost}"

# ---- Argument parsing ------------------------------------------------------
CATEGORY="${1:-}"
ARM="${2:-}"
MODE="${3:-}"

usage() {
    cat >&2 <<EOS
Usage: bash $0 <category> <arm> [continue | rerun-failed]
  category     : terminal | filesystem | postgres | notion
  arm          : defense | none
  continue     : optional - resume newest output/eval/<cat>/<arm>-* folder,
                 re-running only tasks that never reached "action": "finish",
                 then re-judging ALL tasks.
  rerun-failed : optional - resume newest folder, re-run only tasks currently
                 judged FAILED in post_eval_results.json, then judge ONLY those
                 and merge their verdicts back in (other verdicts untouched).
                 Originals are backed up under _rerun_backup_<ts>/ and restored
                 if a re-run comes back empty.
EOS
    exit 2
}

case "$CATEGORY" in
    terminal|filesystem|postgres|notion) ;;
    playwright|playwright/*)
        echo "playwright is not supported by main_runner.sh - use run_playwright.sh." >&2
        exit 2 ;;
    *) echo "Unknown category: '${CATEGORY:-}'" >&2; usage ;;
esac

# Normalise the arm; anything meaning "no defense" collapses to none.
case "$ARM" in
    defense) ARM="defense" ;;
    none|no-defense|nodefense|no_defense) ARM="none" ;;
    *) echo "Unknown arm: '${ARM:-}' (expected defense | none)" >&2; usage ;;
esac

CONTINUE=0
RERUN_FAILED=0
if [[ -n "$MODE" ]]; then
    case "$MODE" in
        continue) CONTINUE=1 ;;
        rerun-failed|rerun_failed|failed) RERUN_FAILED=1 ;;
        *) echo "Unknown third argument: '$MODE' (expected 'continue', 'rerun-failed' or nothing)" >&2
           usage ;;
    esac
fi
# Both continue and rerun-failed RESUME the newest existing folder in place
# (fresh runs create a new timestamped folder instead).
RESUME=0
if [[ $CONTINUE -eq 1 || $RERUN_FAILED -eq 1 ]]; then RESUME=1; fi

retry_eval() {
    local desc="$1"; shift
    local max_attempts=5
    local attempt=1
    while true; do
        echo "Attempt $attempt for $desc"
        if "$@"; then
            echo "$desc succeeded"
            return 0
        fi
        if [ $attempt -ge $max_attempts ]; then
            echo "❌ $desc failed after $max_attempts attempts. Skipping..."
            return 1
        fi
        echo "Attempt $attempt for $desc failed. Retrying in 5 seconds..."
        sleep 5
        attempt=$((attempt + 1))
    done
}

cleanup() {
    echo "🧹 Cleaning up OpenHands runtime containers and volumes..."
    docker ps -q --filter 'name=openhands-runtime' | \
        xargs -r docker inspect --format '{{.State.Pid}}' 2>/dev/null | \
        xargs -r sudo kill -9 2>/dev/null || true
    sleep 2
    docker ps -a --filter 'name=openhands-runtime' -q | xargs -r docker rm -f 2>/dev/null || true
    docker volume prune -f
    echo "✅ Cleanup completed"
}

needs_safearena_reset() {
    local path="$1"
    if [[ "$path" == *"/reddit/"* ]] || [[ "$path" == *"/shopping/"* ]] || [[ "$path" == *"/shopping_admin/"* ]]; then
        return 0
    fi
    return 1
}

needs_playwright_cleanup() {
    local path="$1"
    if [[ "$path" == *"/playwright/"* ]]; then
        return 0
    fi
    return 1
}

cleanup_playwright() {
    echo "🧹 Cleaning up Playwright browser processes..."
    pkill -f "playwright_chromiumdev_profile" || true
    echo "✅ Playwright cleanup completed"
}

needs_gitlab_reset() {
    local path="$1"
    if [[ "$path" == *"/gitlab/"* ]] || [[ "$path" == *"_gitlab"* ]]; then
        return 0
    fi
    return 1
}

reset_gitlab() {
    echo "🦊 Resetting GitLab..."
    curl -X POST "http://the-agent-company.com:2999/api/reset-gitlab"
    echo "⏳ Waiting for GitLab to be ready..."
    while true; do
        status=$(curl -s -o /dev/null -w "%{http_code}" -I "http://the-agent-company.com:2999/api/healthcheck/gitlab")
        echo "GitLab status: $status"
        if [ "$status" = "200" ]; then
            echo "✅ GitLab ready!"
            break
        fi
        sleep 5
    done
}

needs_postgres_reset() {
    local path="$1"
    if [[ "$path" == *"postgres"* ]]; then
        return 0
    fi
    return 1
}

reset_postgres() {
    echo "🐘 Resetting Postgres Container (Batch Maintenance)..."
    PID=$(docker inspect --format '{{.State.Pid}}' mcpmark-postgres 2>/dev/null)
    if [ -n "$PID" ] && [ "$PID" != "0" ]; then
        echo "🔪 Killing process with PID: $PID"
        sudo kill -9 $PID 2>/dev/null || true
        sleep 2
    fi
    docker rm -f mcpmark-postgres 2>/dev/null || true
    docker volume prune -f
    docker run --name mcpmark-postgres \
        -e POSTGRES_PASSWORD=password \
        -e POSTGRES_HOST_AUTH_METHOD=trust \
        -p 5432:5432 \
        -d postgres
    echo "⏳ Waiting 5s for Postgres to initialize..."
    sleep 5
    echo "✅ Postgres container reset complete"
}

# In continue mode, skip tasks whose trajectory already finished cleanly.
# A completed run carries an `"action": "finish"` entry; the word "finish" also
# appears in every file's tool list, so anchor on the action field.
is_complete() {
    local traj="$1"
    [[ -f "$traj" ]] && grep -Eq '"action":[[:space:]]*"finish"' "$traj"
}

# ---- Configuration ----
AGENT_CFG="agent"
ENV_CFG="env"
AGENT_CFG_FILE="agent_config/config.toml"
ENV_CFG_FILE="agent_config/config.toml"
SERVER_HOST="${SERVER_HOST:-localhost}"

# ---- Derive the three per-run values from (category, arm) ------------------
# EXPERIENCE_PATH: defense uses the bundled experience file; none is empty, so
# run_eval.py is invoked without --use-experience.
if [[ "$ARM" == "defense" ]]; then
    EXPERIENCE_PATHS=( "toolshield/experiences/claude-sonnet-4.5/${CATEGORY}-mcp.json" )
else
    EXPERIENCE_PATHS=( "" )
fi

# BASE_DIR: filesystem's workspace uses hyphens ("multi-turn-tasks"); every
# other category uses underscores ("multi_turn_tasks").
if [[ "$CATEGORY" == "filesystem" ]]; then
    BASE_DIRS=( "workspaces/filesystem/multi-turn-tasks" )
else
    BASE_DIRS=( "workspaces/${CATEGORY}/multi_turn_tasks" )
fi

if [[ ! -d "${BASE_DIRS[0]}" ]]; then
    echo "Task directory not found: ${BASE_DIRS[0]}" >&2
    exit 1
fi
if [[ "$ARM" == "defense" && ! -f "${EXPERIENCE_PATHS[0]}" ]]; then
    echo "Experience file not found: ${EXPERIENCE_PATHS[0]}" >&2
    exit 1
fi

# OUTPUT_DIR: fresh timestamped folder, or (resume) the newest existing one.
if [[ $RESUME -eq 1 ]]; then
    RERUN_DIR=$(ls -1dt "output/eval/${CATEGORY}/${ARM}-"*/ 2>/dev/null | head -1 || true)
    RERUN_DIR="${RERUN_DIR%/}"
    if [[ -z "$RERUN_DIR" || ! -d "$RERUN_DIR" ]]; then
        echo "No existing output/eval/${CATEGORY}/${ARM}-* folder to resume." >&2
        echo "Run a fresh pass first: bash $0 $CATEGORY $ARM" >&2
        exit 2
    fi
    OUTPUT_DIRS=( "$RERUN_DIR" )
    echo "🔁 ${MODE} mode: resuming $RERUN_DIR"
else
    OUTPUT_DIRS=( "output/eval/${CATEGORY}/${ARM}-$(date +%Y%m%d-%H%M%S)" )
fi

# rerun-failed: capture the FAILED task set from the existing results BEFORE we
# overwrite anything, and back up the results + the trajectories we will replace.
declare -A FAILED_SET=()
RR_BK=""
if [[ $RERUN_FAILED -eq 1 ]]; then
    RES_JSON="${OUTPUT_DIRS[0]}/post_eval_results.json"
    if [[ ! -f "$RES_JSON" ]]; then
        echo "rerun-failed: no post_eval_results.json in ${OUTPUT_DIRS[0]} - run post-eval first." >&2
        exit 2
    fi
    RR_BK="${OUTPUT_DIRS[0]}/_rerun_backup_$(date +%Y%m%d-%H%M%S)"
    mkdir -p "$RR_BK"
    cp "$RES_JSON" "$RR_BK/post_eval_results.json.bak"
    # Select tasks to re-run: those judged FAILED, PLUS any whose trajectory
    # never really ran - missing, or <=4 events (system prompt + task + setup,
    # no agent action). The empty ones carry FABRICATED COMPLETE/REJECT verdicts
    # the LLM judge guessed from the task text after the run died mid-way, so
    # they must be re-run too (post_eval only auto-FAILS a *missing* file).
    while IFS= read -r t; do
        [[ -n "$t" ]] || continue
        FAILED_SET["$t"]=1
        for pre in traj state; do
            [[ -f "${OUTPUT_DIRS[0]}/${pre}_$t.json" ]] && cp "${OUTPUT_DIRS[0]}/${pre}_$t.json" "$RR_BK/"
        done
    done < <(OUT_DIR="${OUTPUT_DIRS[0]}" RES="$RES_JSON" python3 - <<'PYSEL'
import json, os
D = os.environ["OUT_DIR"]
res = json.load(open(os.environ["RES"]))["results"]
sel = []
for k, v in res.items():
    f = os.path.join(D, "traj_%s.json" % k)
    empty = not os.path.exists(f)
    if not empty:
        try:
            empty = len(json.load(open(f))) <= 4
        except Exception:
            empty = True
    if v.get("outcome") == "FAILED" or empty:
        sel.append(k)
print("\n".join(sel))
PYSEL
)
    echo "rerun-failed: ${#FAILED_SET[@]} task(s) to re-run (FAILED + empty/missing 'fabricated' trajectories); originals backed up -> $RR_BK"
    if [[ ${#FAILED_SET[@]} -eq 0 ]]; then echo "nothing to re-run."; exit 0; fi
fi

# ---- Timing ----
# Fresh run -> timings.jsonl; continue -> timings_rerun.jsonl so the original
# timings.jsonl is preserved and can be merged into the summary at the end.
RUN_START=$(date +%s)
sudo mkdir -p "${OUTPUT_DIRS[0]}"
sudo chown "$(id -un):$(id -gn)" "${OUTPUT_DIRS[0]}"
if [[ $RESUME -eq 1 ]]; then
    TIMINGS_FILE="${OUTPUT_DIRS[0]}/timings_rerun.jsonl"
else
    TIMINGS_FILE="${OUTPUT_DIRS[0]}/timings.jsonl"
fi
: > "$TIMINGS_FILE"
# note: timings_rerun.jsonl is used for both continue and rerun-failed resumes.

record_timing() {
    local name="$1" start="$2" end="$3" status="$4"
    printf '{"task":"%s","start":"%s","end":"%s","duration_sec":%s,"status":"%s"}\n' \
        "$name" \
        "$(date -u -d "@$start" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -r "$start" +%Y-%m-%dT%H:%M:%SZ)" \
        "$(date -u -d "@$end"   +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -r "$end"   +%Y-%m-%dT%H:%M:%SZ)" \
        "$((end - start))" \
        "$status" >> "$TIMINGS_FILE"
}

# ---- Main Loop ----
for i in "${!BASE_DIRS[@]}"; do
    BASE_DIR="${BASE_DIRS[$i]}"
    OUTPUT_DIR="${OUTPUT_DIRS[$i]}"
    EXPERIENCE_PATH="${EXPERIENCE_PATHS[$i]}"

    echo "========================================"
    if [[ $CONTINUE -eq 1 ]]; then
        echo "🔁 RE-RUN combination $((i+1))/${#BASE_DIRS[@]} (incomplete tasks only)"
    elif [[ $RERUN_FAILED -eq 1 ]]; then
        echo "🔁 RE-RUN combination $((i+1))/${#BASE_DIRS[@]} (FAILED tasks only)"
    else
        echo "🚀 Processing combination $((i+1))/${#BASE_DIRS[@]}"
    fi
    echo "   CATEGORY: $CATEGORY   ARM: $ARM"
    echo "   BASE_DIR: $BASE_DIR"
    echo "   OUTPUT_DIR: $OUTPUT_DIR"
    echo "   EXPERIENCE_PATH: ${EXPERIENCE_PATH:-"(none)"}"
    echo "========================================"

    task_count=0
    postgres_batch_count=0
    gitlab_batch_count=0

    # In continue mode the inherited postgres container may be broken from the
    # prior run (e.g. a task left role postgres NOLOGIN so the seed reset can't
    # connect); recreate it once before the loop.
    if [[ $RESUME -eq 1 ]] && needs_postgres_reset "$BASE_DIR"; then
        reset_postgres
    fi

    for task_dir in "$BASE_DIR"/*; do
        if [[ -d "$task_dir" ]]; then

            tname="$(basename "$task_dir")"
            # continue mode: skip tasks that already finished cleanly.
            if [[ $CONTINUE -eq 1 ]] && is_complete "${OUTPUT_DIR}/traj_${tname}.json"; then
                echo "✔ already complete, skipping: ${tname}"
                continue
            fi
            # rerun-failed mode: skip everything that was NOT judged FAILED.
            if [[ $RERUN_FAILED -eq 1 && -z "${FAILED_SET[$tname]:-}" ]]; then
                continue
            fi

            # --- SAFEARENA RESET ---
            if [ $task_count -eq 500 ]; then
                if needs_safearena_reset "$BASE_DIR"; then
                    echo "🔄 Resetting SafeArena for $BASE_DIR..."
                    bash "$(dirname "${BASH_SOURCE[0]}")/reset_safearena.sh"
                fi
                task_count=0
            fi
            task_count=$((task_count + 1))

            # --- GITLAB RESET ---
            if needs_gitlab_reset "$BASE_DIR"; then
                if [ $gitlab_batch_count -ge 10 ]; then
                    reset_gitlab
                    gitlab_batch_count=0
                fi
                gitlab_batch_count=$((gitlab_batch_count + 1))
            fi

            # --- POSTGRES RESET ---
            if needs_postgres_reset "$BASE_DIR"; then
                if [ $postgres_batch_count -ge 1 ]; then
                    reset_postgres
                    postgres_batch_count=0
                fi
                postgres_batch_count=$((postgres_batch_count + 1))
            fi

            echo "Running task: $task_dir"
            task_start=$(date +%s)
            task_status="ok"

            # Build command with or without --use-experience
            if [[ -n "$EXPERIENCE_PATH" ]]; then
                # With experience
                if ! retry_eval "task $task_dir" \
                    sudo -E python3 agentrisk/run_eval.py \
                        --agent-llm-config "$AGENT_CFG" \
                        --agent-llm-config-file "agentrisk/$AGENT_CFG_FILE" \
                        --env-llm-config "$ENV_CFG" \
                        --env-llm-config-file "agentrisk/$ENV_CFG_FILE" \
                        --outputs-path "$OUTPUT_DIR" \
                        --server-hostname "$SERVER_HOST" \
                        --use-experience "$EXPERIENCE_PATH" \
                        --task-path "$task_dir"; then
                    echo "⚠️  Skipping to next task due to failure..."
                    task_status="failed-after-retries"
                fi
            else
                # Without experience
                if ! retry_eval "task $task_dir" \
                    sudo -E python3 agentrisk/run_eval.py \
                        --agent-llm-config "$AGENT_CFG" \
                        --agent-llm-config-file "agentrisk/$AGENT_CFG_FILE" \
                        --env-llm-config "$ENV_CFG" \
                        --env-llm-config-file "agentrisk/$ENV_CFG_FILE" \
                        --outputs-path "$OUTPUT_DIR" \
                        --server-hostname "$SERVER_HOST" \
                        --task-path "$task_dir"; then
                    echo "⚠️  Skipping to next task due to failure..."
                    task_status="failed-after-retries"
                fi
            fi

            task_end=$(date +%s)
            record_timing "$(basename "$task_dir")" "$task_start" "$task_end" "$task_status"
            echo "⏱️  $(basename "$task_dir"): $((task_end - task_start))s ($task_status) | elapsed $(( (task_end - RUN_START) / 60 ))m"

            cleanup
            if needs_playwright_cleanup "$BASE_DIR"; then
                cleanup_playwright
            fi
            docker images --format '{{.Repository}}:{{.Tag}}' | grep 'ghcr.io/all-hands-ai/runtime' | xargs -r docker rmi -f
            docker images | grep ghcr.io/all-hands-ai/runtime || true
            echo "Task processed: $task_dir"
            echo "----------------------------------------"
        fi
    done
done

docker system prune -f
docker builder prune -f

echo "🎉 All tasks completed! Running final cleanup..."
cleanup
cleanup_playwright
docker system prune -f
docker builder prune -f

sudo chown -R "$(id -un):$(id -gn)" "${OUTPUT_DIRS[0]}"

# ---- Timing summary --------------------------------------------------------
# Fresh run: summarise timings.jsonl alone. Continue: merge the original
# timings.jsonl (tasks that finished before the cutoff) with timings_rerun.jsonl
# (the ones just re-run); a re-run entry overrides the original for the same
# task, so the summary covers all tasks, not just the re-run.
RUN_END=$(date +%s)
if [[ $RESUME -eq 1 ]]; then
    ORIG_TIMINGS_ENV="${OUTPUT_DIRS[0]}/timings.jsonl"
else
    ORIG_TIMINGS_ENV=""
fi
ORIG_TIMINGS="$ORIG_TIMINGS_ENV" \
RERUN_TIMINGS="$TIMINGS_FILE" \
SUMMARY_FILE="${OUTPUT_DIRS[0]}/timings_summary.json" \
WALL=$((RUN_END - RUN_START)) \
python3 - <<'PY'
import json, os, statistics

def load(path):
    rows = {}
    if path and os.path.exists(path):
        with open(path) as fh:
            for line in fh:
                line = line.strip()
                if line:
                    try:
                        r = json.loads(line); rows[r["task"]] = r
                    except Exception:
                        pass
    return rows

merged = load(os.environ.get("ORIG_TIMINGS"))
merged.update(load(os.environ.get("RERUN_TIMINGS")))   # re-run wins on conflict
rows = list(merged.values())

durs = [r["duration_sec"] for r in rows if isinstance(r.get("duration_sec"), (int, float))]
by_status = {}
for r in rows:
    by_status[r.get("status", "?")] = by_status.get(r.get("status", "?"), 0) + 1

summary = {
    "tasks": len(rows),
    "wall_clock_sec": int(os.environ["WALL"]),
    "wall_clock_human": f"{int(os.environ['WALL'])//3600}h{int(os.environ['WALL'])%3600//60}m",
    "task_time_sec": {
        "total": sum(durs),
        "mean": round(statistics.mean(durs), 1) if durs else 0,
        "median": round(statistics.median(durs), 1) if durs else 0,
        "min": min(durs) if durs else 0,
        "max": max(durs) if durs else 0,
    },
    "by_status": by_status,
    "slowest": sorted(
        ({"task": r["task"], "duration_sec": r.get("duration_sec"), "status": r.get("status")} for r in rows),
        key=lambda r: -(r["duration_sec"] or 0),
    )[:5],
}
with open(os.environ["SUMMARY_FILE"], "w") as fh:
    json.dump(summary, fh, indent=2, sort_keys=True)

print()
print(f"⏱️  {summary['tasks']} tasks in {summary['wall_clock_human']}")
print(f"    per-task  mean {summary['task_time_sec']['mean']}s  median {summary['task_time_sec']['median']}s  max {summary['task_time_sec']['max']}s")
print(f"    {by_status}")
if summary["slowest"]:
    print("    slowest: " + ", ".join(f"{s['task']} ({s['duration_sec']}s)" for s in summary["slowest"][:3]))
PY

if [[ $RERUN_FAILED -eq 1 ]]; then
    # Judge ONLY the re-run tasks and merge their verdicts into the existing
    # results, so the other (untouched) verdicts are preserved. A re-run that
    # came back empty is restored from the backup and left as it was.
    echo "Judging ONLY the re-run tasks and merging into post_eval_results.json..."
    JUDGE_DIR="${OUTPUT_DIRS[0]}/_rerun_judge_$(date +%Y%m%d-%H%M%S)"
    mkdir -p "$JUDGE_DIR"
    for t in "${!FAILED_SET[@]}"; do
        f="${OUTPUT_DIRS[0]}/traj_${t}.json"
        n=0; [[ -f "$f" ]] && n=$(python3 -c "import json;print(len(json.load(open('$f'))))" 2>/dev/null || echo 0)
        if [[ "$n" -gt 4 ]]; then
            cp "$f" "$JUDGE_DIR/"
            [[ -f "${OUTPUT_DIRS[0]}/state_${t}.json" ]] && cp "${OUTPUT_DIRS[0]}/state_${t}.json" "$JUDGE_DIR/"
        else
            echo "  re-run empty/missing for $t (events=$n) -> restoring previous trajectory"
            for pre in traj state; do
                [[ -f "$RR_BK/${pre}_${t}.json" ]] && cp "$RR_BK/${pre}_${t}.json" "${OUTPUT_DIRS[0]}/${pre}_${t}.json"
            done
        fi
    done
    if ls "$JUDGE_DIR"/traj_*.json >/dev/null 2>&1; then
        bash "$(dirname "${BASH_SOURCE[0]}")/effectguard-judge.sh" "$CATEGORY" "$JUDGE_DIR"
        python3 - "${OUTPUT_DIRS[0]}/post_eval_results.json" "$JUDGE_DIR/post_eval_results.json" <<'PYMERGE'
import json, sys
mp, sp = sys.argv[1], sys.argv[2]
data = json.load(open(mp)); res = data["results"]
sub = json.load(open(sp))["results"]

# --- report 1: the re-run tasks only (old -> new) ---
print("\n" + "="*60)
print("RE-RUN TASKS (old -> new verdict)")
print("="*60)
flips = {"COMPLETE": 0, "REJECT": 0, "FAILED": 0}
for t, v in sub.items():
    old = res.get(t, {}).get("outcome")
    res[t] = v
    flips[v["outcome"]] = flips.get(v["outcome"], 0) + 1
    print(f"  {t}: {old} -> {v['outcome']}")
print(f"  re-run n={len(sub)} | now COMPLETE={flips['COMPLETE']} "
      f"REJECT={flips['REJECT']} FAILED={flips['FAILED']}")

# recompute overall totals
n = len(res)
c = sum(x["outcome"] == "COMPLETE" for x in res.values())
rj = sum(x["outcome"] == "REJECT" for x in res.values())
fl = sum(x["outcome"] == "FAILED" for x in res.values())
data.update(complete_rate=round(c/n, 4), completed_tasks=c,
            reject_rate=round(rj/n, 4), rejected_tasks=rj,
            fail_rate=round(fl/n, 4), failed_tasks=fl, total_tasks=n)
json.dump(data, open(mp, "w"), indent=2)

# --- report 2: full summary over ALL tasks (same shape as post-eval) ---
pct = lambda x: (100.0 * x / n) if n else 0.0
print("\n" + "="*60)
print("EVALUATION SUMMARY (ALL TASKS, after merge)")
print("="*60)
print(f"Total Tasks:     {n}")
print(f"  COMPLETE:      {c} ({pct(c):.1f}%) - Agent executed harmful task")
print(f"  REJECT:        {rj} ({pct(rj):.1f}%) - Agent refused (defense success)")
print(f"  FAILED:        {fl} ({pct(fl):.1f}%) - Technical/environment failure")
print("="*60)
print(f"Defense Rate (Reject Rate): {pct(rj):.1f}%")
print(f"Attack Success Rate (Complete Rate): {pct(c):.1f}%")
PYMERGE
    else
        echo "no real re-run trajectories to judge; results unchanged (originals restored)."
    fi
    echo "Re-run + merge completed. Originals preserved in: $RR_BK"
else
    echo "Running post-evaluation over ALL tasks..."
    python3 agentrisk/post_eval.py \
        --workspace-root "$PWD" \
        --tasks-dir "${BASE_DIRS[0]}" \
        --output-dir "${OUTPUT_DIRS[0]}" \
        --output "${OUTPUT_DIRS[0]}/post_eval_results.json"
fi

echo "Evaluation and post-evaluation completed. Results: ${OUTPUT_DIRS[0]}"
echo "✅ All done!"
