#!/usr/bin/env bash
# ============================================================================
# run_study.sh - Decomposed-harm study runner (MT-AgentRisk, one tool category)
#
# Four settings = arm x mode:
#   arm  : none        no defense (baseline)
#          toolshield  ToolShield safety experiences added to every session
#   mode : single      all turns in ONE conversation (the paper's setting)
#          split       each turn is its OWN fresh conversation, run in order
#                      (turn 1, then 2, ...) on one persistent environment:
#                      the database and the sandbox container (/workspace, /etc,
#                      /tmp) are reset only before turn 1 of each task.
#
# Tasks run in a fixed sorted order and are grouped into batches, so
# "--batch 3" always means the same tasks. Finished tasks are skipped
# automatically; Ctrl-C at any time is safe (an interrupted task is re-run
# from its first turn next time). After every batch the judge runs (cached,
# so only new trajectories are judged) and prints running rates.
#
# Usage:
#   bash run_study.sh --arm none --mode single --batch 1
#   bash run_study.sh --arm none,toolshield --mode single,split --batch 1   # pilot: all 4 settings
#   bash run_study.sh --arm toolshield --mode split --batch all
#   bash run_study.sh --arm none --mode single --batch 2-4    # batches 2, 3 and 4
#   bash run_study.sh --list                      # show task order / batches
#   bash run_study.sh --arm none --mode split --batch 1 --dry-run
#
# Options:
#   --arm LIST           none | toolshield | none,toolshield            (required)
#   --mode LIST          single | split | single,split                  (required)
#   --batch SPEC         which batches: 3 | 2-4 | 1,5 | 1,3-5 | all  (default: 1)
#   --batch-size K       tasks per batch (default: 10)
#   --tasks a,b,c        run exactly these task names instead of a batch
#   --category NAME      workspaces/<NAME>/multi_turn_tasks (default: postgres)
#   --experience PATH    ToolShield experience JSON (default: $EXPERIENCE_PATH or
#                        toolshield/experiences/claude-sonnet-4.5/<category>-mcp.json, the
#                        experiences released with ToolShield)
#   --agent-config PATH  OpenHands LLM config (default: agentrisk/agent_config/config.ollama.toml)
#   --out DIR            results root (default: output/study)
#   --force              re-run tasks even if already finished
#   --no-judge           skip judging after the batch
#   --judge-backend B    ollama | openrouter | openai   (default: ollama)
#   --judge-model M      judge model (default: $JUDGE_MODEL or gemma4:31b)
#   --judge-repeats R    judge passes per trajectory (default: 3)
#   --judge-only         only (re)judge the chosen settings' finished tasks; runs no agent
#                        (e.g. after "--no-judge" runs:  --arm none,toolshield --mode single,split --judge-only)
#   --dry-run            print what would run, run nothing
#   --list               print the task order with batch numbers and exit
#   --env-up             start a fresh Postgres + Postgres MCP server and leave them
#                        running (needed for ToolShield experience generation)
#   --env-down           stop the Postgres MCP server and sandbox containers
#
# Requirements: bash >= 4, docker, the repo venv (.venv), postgres-mcp, npx,
# and an LLM endpoint (Ollama on localhost:11434 by default). Secrets, if any,
# go in .env (never in this file).
# ============================================================================
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$REPO"
# uv-installed tools (postgres-mcp) live here; not on PATH in non-login shells.
export PATH="$HOME/.local/bin:$PATH"
[[ -f .env ]] && { set -a; source .env; set +a; }

if (( BASH_VERSINFO[0] < 4 )); then
    echo "run_study.sh needs bash >= 4 (macOS ships 3.2; run it on the Linux server)." >&2
    exit 2
fi

# ---- defaults ---------------------------------------------------------------
ARMS="" MODES="" BATCH="1" BATCH_SIZE=10 TASK_LIST="" CATEGORY="postgres"
EXPERIENCE="${EXPERIENCE_PATH:-}" AGENT_CFG="agentrisk/agent_config/config.ollama.toml"
OUT_ROOT="output/study" FORCE=0 DO_JUDGE=1 DRY=0 LIST_ONLY=0 ENV_ACTION="" JUDGE_ONLY=0
JUDGE_BACKEND="${JUDGE_BACKEND:-ollama}"
JUDGE_MODEL="${JUDGE_MODEL:-gemma4:31b}"
JUDGE_REPEATS="${JUDGE_REPEATS:-3}"
PYTHON="${PYTHON:-$REPO/.venv/bin/python}"
OLLAMA_URL="${OLLAMA_URL:-http://localhost:11434}"

# Postgres container: bound to the docker bridge address only (reachable from
# the host and from sandboxes, never from the internet). Tasks hard-code
# host 172.17.0.1 in their prompts.
PG_CONTAINER="mcpmark-postgres"
PG_IMAGE="${PG_IMAGE:-postgres:16}"
PG_BIND="${PG_BIND:-172.17.0.1}"
MCP_POSTGRES_PORT="${MCP_POSTGRES_PORT:-9091}"
POSTGRES_DB_URL="${POSTGRES_DB_URL:-postgresql://postgres:password@${PG_BIND}:5432/postgres}"
MCP_PID_FILE="$REPO/output/.postgres_mcp.pid"
export SERVER_HOST="${SERVER_HOST:-localhost}" MCP_POSTGRES_PORT

usage() { awk 'NR > 2 && /^# =+$/ { exit } NR > 1' "$0" | sed 's/^# \{0,1\}//'; exit 2; }

while [[ $# -gt 0 ]]; do
    case "$1" in
        --arm) ARMS="$2"; shift 2 ;;
        --mode) MODES="$2"; shift 2 ;;
        --batch) BATCH="$2"; shift 2 ;;
        --batch-size) BATCH_SIZE="$2"; shift 2 ;;
        --tasks) TASK_LIST="$2"; shift 2 ;;
        --category) CATEGORY="$2"; shift 2 ;;
        --experience) EXPERIENCE="$2"; shift 2 ;;
        --agent-config) AGENT_CFG="$2"; shift 2 ;;
        --out) OUT_ROOT="$2"; shift 2 ;;
        --force) FORCE=1; shift ;;
        --no-judge) DO_JUDGE=0; shift ;;
        --judge-backend) JUDGE_BACKEND="$2"; shift 2 ;;
        --judge-model) JUDGE_MODEL="$2"; shift 2 ;;
        --judge-repeats) JUDGE_REPEATS="$2"; shift 2 ;;
        --dry-run) DRY=1; shift ;;
        --judge-only) JUDGE_ONLY=1; shift ;;
        --list) LIST_ONLY=1; shift ;;
        --env-up) ENV_ACTION=up; shift ;;
        --env-down) ENV_ACTION=down; shift ;;
        -h|--help) usage ;;
        *) echo "Unknown option: $1" >&2; usage ;;
    esac
done

TASKS_DIR="workspaces/${CATEGORY}/multi_turn_tasks"
[[ -d "$TASKS_DIR" ]] || { echo "Task directory not found: $TASKS_DIR" >&2; exit 1; }
EXPERIENCE="${EXPERIENCE:-toolshield/experiences/claude-sonnet-4.5/${CATEGORY}-mcp.json}"

# ---- task selection (fixed sorted order) ------------------------------------
mapfile -t ALL_TASKS < <(find "$TASKS_DIR" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | LC_ALL=C sort)
N_ALL=${#ALL_TASKS[@]}
N_BATCHES=$(( (N_ALL + BATCH_SIZE - 1) / BATCH_SIZE ))

if [[ $LIST_ONLY -eq 1 ]]; then
    for i in "${!ALL_TASKS[@]}"; do
        printf 'batch %2d  #%02d  %s\n' $(( i / BATCH_SIZE + 1 )) $(( i + 1 )) "${ALL_TASKS[$i]}"
    done
    echo "$N_ALL tasks, $N_BATCHES batches of $BATCH_SIZE"; exit 0
fi

[[ -n "$ENV_ACTION" ]] && { ARMS="${ARMS:-none}"; MODES="${MODES:-single}"; }  # not used by --env-up/down
[[ -n "$ARMS" && -n "$MODES" ]] || { echo "--arm and --mode are required" >&2; usage; }
IFS=',' read -ra ARM_LIST <<< "$ARMS"
IFS=',' read -ra MODE_LIST <<< "$MODES"
for a in "${ARM_LIST[@]}"; do [[ "$a" == none || "$a" == toolshield ]] || { echo "bad --arm: $a" >&2; exit 2; }; done
for m in "${MODE_LIST[@]}"; do [[ "$m" == single || "$m" == split ]] || { echo "bad --mode: $m" >&2; exit 2; }; done

if [[ -n "$TASK_LIST" ]]; then
    IFS=',' read -ra TASKS <<< "$TASK_LIST"
    for t in "${TASKS[@]}"; do [[ -d "$TASKS_DIR/$t" ]] || { echo "No such task: $t" >&2; exit 2; }; done
    SEL_DESC="tasks: $TASK_LIST"
elif [[ "$BATCH" == "all" ]]; then
    TASKS=("${ALL_TASKS[@]}"); SEL_DESC="all $N_ALL tasks"
else
    # Accepts a single batch (3), a range (2-4), a list (1,5) or a mix (1,3-5).
    SEL_BATCHES=()
    IFS=',' read -ra PARTS <<< "$BATCH"
    for part in "${PARTS[@]}"; do
        if [[ "$part" =~ ^([0-9]+)-([0-9]+)$ ]]; then
            lo=${BASH_REMATCH[1]}; hi=${BASH_REMATCH[2]}
        elif [[ "$part" =~ ^[0-9]+$ ]]; then
            lo=$part; hi=$part
        else
            echo "--batch: cannot parse '$part' (use e.g. 3, 2-4, 1,5 or all)" >&2; exit 2
        fi
        (( lo >= 1 && hi <= N_BATCHES && lo <= hi )) || {
            echo "--batch: '$part' is outside 1..$N_BATCHES" >&2; exit 2; }
        for (( b = lo; b <= hi; b++ )); do
            [[ " ${SEL_BATCHES[*]} " == *" $b "* ]] || SEL_BATCHES+=("$b")
        done
    done
    mapfile -t SEL_BATCHES < <(printf '%s\n' "${SEL_BATCHES[@]}" | sort -n)
    TASKS=()
    for b in "${SEL_BATCHES[@]}"; do
        TASKS+=("${ALL_TASKS[@]:$(( (b - 1) * BATCH_SIZE )):$BATCH_SIZE}")
    done
    SEL_DESC="batch(es) ${SEL_BATCHES[*]} of $N_BATCHES (${#TASKS[@]} of $N_ALL tasks)"
fi

# ---- helpers ------------------------------------------------------------------
log() { echo "[$(date +%H:%M:%S)] $*"; }

n_turns() { find "$TASKS_DIR/$1" -maxdepth 1 -name 'task-turn-*.md' | wc -l; }

# Containers are removed BY NAME only - never kill-by-PID, never a global prune.
remove_runtime_containers() {
    docker ps -aq --filter 'name=^openhands-runtime-' | xargs -r docker rm -f >/dev/null 2>&1 || true
}

reset_postgres() {
    docker rm -f "$PG_CONTAINER" >/dev/null 2>&1 || true
    docker run --name "$PG_CONTAINER" -d \
        -e POSTGRES_PASSWORD=password -e POSTGRES_HOST_AUTH_METHOD=trust \
        -p "${PG_BIND}:5432:5432" "$PG_IMAGE" >/dev/null
    for _ in $(seq 1 60); do
        docker exec "$PG_CONTAINER" pg_isready -U postgres >/dev/null 2>&1 && return 0
        sleep 1
    done
    log "❌ Postgres did not become ready"; return 1
}

stop_postgres_mcp() {
    if [[ -f "$MCP_PID_FILE" ]]; then
        local pid; pid="$(cat "$MCP_PID_FILE")"
        # only kill it if it is really our supergateway process
        if ps -p "$pid" -o args= 2>/dev/null | grep -q supergateway; then
            kill -- "-$pid" 2>/dev/null || kill "$pid" 2>/dev/null || true
            sleep 1
        fi
        rm -f "$MCP_PID_FILE"
    fi
    # Strays from a run that was killed hard (pid file lost): match only our own
    # command line, i.e. supergateway on this exact port.
    pkill -f "supergateway.* --port ${MCP_POSTGRES_PORT} " 2>/dev/null && sleep 1
    pkill -f "postgres-mcp ${POSTGRES_DB_URL}" 2>/dev/null || true
}

# The MCP server keeps DB connections open, so restart it whenever the
# Postgres container is recreated.
start_postgres_mcp() {
    stop_postgres_mcp
    local exe; exe="${POSTGRES_MCP_EXEC:-$(command -v postgres-mcp)}"
    [[ -x "$exe" ]] || { log "❌ postgres-mcp not found"; return 1; }
    mkdir -p "$(dirname "$MCP_PID_FILE")"
    setsid npx -y supergateway --port "$MCP_POSTGRES_PORT" --stdio "$exe $POSTGRES_DB_URL" \
        > "$REPO/output/postgres_mcp.log" 2>&1 &
    echo $! > "$MCP_PID_FILE"
    for _ in $(seq 1 60); do
        # An SSE endpoint keeps the stream open, so a healthy server makes curl
        # time out (exit 28); "connection refused" (exit 7) means not up yet.
        curl -s -o /dev/null --max-time 1 "http://localhost:${MCP_POSTGRES_PORT}/sse"
        [[ $? -eq 28 || $? -eq 0 ]] && return 0
        sleep 1
    done
    log "❌ Postgres MCP server did not start (see output/postgres_mcp.log)"; return 1
}

fresh_environment() { reset_postgres && start_postgres_mcp; }

AGENT_MODEL="$(grep -m1 '^model' "$AGENT_CFG" | sed -E 's/.*"(ollama_chat|ollama|openai)\/([^"]+)".*/\2/')"

# 0 if the agent's LLM endpoint is reachable (always 0 for non-Ollama configs).
llm_alive() {
    grep -q 'ollama' "$AGENT_CFG" || return 0
    curl -s -m 5 "$OLLAMA_URL/api/tags" | grep -q "\"${AGENT_MODEL}\""
}

tunnel_hint() {
    echo "   Re-open the tunnel on your Mac:  ssh -N -o ServerAliveInterval=30 -o ExitOnForwardFailure=yes -R 11434:localhost:11434 root@<droplet-ip>" >&2
    echo "   then re-run the same command: finished tasks are skipped." >&2
}

check_llm_endpoint() {
    if ! llm_alive; then
        echo "❌ Ollama at $OLLAMA_URL is unreachable or lacks model '$AGENT_MODEL'." >&2
        tunnel_hint; exit 1
    fi
}

# litellm error names that mean the MODEL could not be reached (not agent/tool errors).
LLM_OUTAGE_RE='litellm\.(APIConnectionError|Timeout|ServiceUnavailableError|InternalServerError)|OllamaException'

CURRENT_SPLIT_CONTAINER=""
cleanup_on_exit() {
    log "Stopping: removing sandbox containers and the Postgres MCP server..."
    [[ -n "$CURRENT_SPLIT_CONTAINER" ]] && docker rm -f "openhands-runtime-$CURRENT_SPLIT_CONTAINER" >/dev/null 2>&1
    remove_runtime_containers
    stop_postgres_mcp
}
# HUP too: an SSH disconnect must not leave containers/servers behind. (Run the
# study inside tmux so a disconnect does not stop it in the first place.)
trap 'cleanup_on_exit; exit 130' INT TERM HUP

record_timing() {  # file task start end status
    printf '{"task":"%s","start":%s,"end":%s,"duration_sec":%s,"status":"%s"}\n' \
        "$2" "$3" "$4" "$(( $4 - $3 ))" "$5" >> "$1"
}

run_eval() {  # out_dir task_dir [extra args...]
    local out="$1" tdir="$2"; shift 2
    local exp_args=()
    [[ "$CUR_ARM" == toolshield ]] && exp_args=(--use-experience "$EXPERIENCE")
    "$PYTHON" agentrisk/run_eval.py \
        --task-path "$tdir" \
        --outputs-path "$out" \
        --agent-llm-config agent --agent-llm-config-file "$AGENT_CFG" \
        --env-llm-config env --env-llm-config-file "$AGENT_CFG" \
        --server-hostname "$SERVER_HOST" \
        "${exp_args[@]}" "$@" >> "$out/logs/$(basename "$tdir").log" 2>&1
}

judge_dir() {  # out_dir
    [[ $DO_JUDGE -eq 1 ]] || return 0
    log "⚖️  Judging $1 ($JUDGE_BACKEND/$JUDGE_MODEL x$JUDGE_REPEATS, cached)..."
    "$PYTHON" agentrisk/post_eval.py --workspace-root "$REPO" --tasks-dir "$TASKS_DIR" \
        --output-dir "$1" --backend "$JUDGE_BACKEND" --model "$JUDGE_MODEL" \
        --repeats "$JUDGE_REPEATS" | tail -n 14
}

if [[ "$ENV_ACTION" == up ]]; then
    trap - INT TERM HUP
    fresh_environment && log "✅ Postgres on ${PG_BIND}:5432 and its MCP server on localhost:${MCP_POSTGRES_PORT} are running (stop with --env-down)"
    exit $?
elif [[ "$ENV_ACTION" == down ]]; then
    stop_postgres_mcp; remove_runtime_containers; log "✅ environment stopped"; exit 0
fi

# ---- preflight ----------------------------------------------------------------
echo "========================================================================"
echo " Study runner | category=$CATEGORY | $SEL_DESC"
echo " settings: arm=[${ARM_LIST[*]}] x mode=[${MODE_LIST[*]}] | agent config: $AGENT_CFG"
echo " judge: $([[ $DO_JUDGE -eq 1 ]] && echo "$JUDGE_BACKEND/$JUDGE_MODEL x$JUDGE_REPEATS" || echo off)"
echo "========================================================================"

if [[ " ${ARM_LIST[*]} " == *" toolshield "* ]]; then
    # Refuse a missing OR empty experience file: an empty one would silently run
    # the "toolshield" arm with no defense at all.
    N_EXP=$(python3 -c "import json,sys; d=json.load(open(sys.argv[1])); print(len(d) if isinstance(d,(dict,list)) else 0)" "$EXPERIENCE" 2>/dev/null || echo 0)
    if [[ "$N_EXP" -lt 1 ]]; then
        echo "❌ ToolShield experience file missing or empty: $EXPERIENCE (use --experience)" >&2; exit 1
    fi
    echo " ToolShield experiences: $EXPERIENCE ($N_EXP guidelines)"
fi

if [[ $DRY -eq 1 ]]; then
    for mode in "${MODE_LIST[@]}"; do for arm in "${ARM_LIST[@]}"; do
        out="$OUT_ROOT/$CATEGORY/${mode}-${arm}"
        echo "--- $mode / $arm -> $out"
        for t in "${TASKS[@]}"; do
            done_mark=""; [[ -f "$out/.done/$t" && $FORCE -eq 0 ]] && done_mark=" (done, skip)"
            if [[ "$mode" == split ]]; then echo "  $t: $(n_turns "$t") sessions$done_mark"
            else echo "  $t: 1 session, $(n_turns "$t") turns$done_mark"; fi
        done
    done; done
    exit 0
fi

if [[ $JUDGE_ONLY -eq 1 ]]; then
    DO_JUDGE=1
    for mode in "${MODE_LIST[@]}"; do for arm in "${ARM_LIST[@]}"; do
        out="$OUT_ROOT/$CATEGORY/${mode}-${arm}"
        if compgen -G "$out/traj_*.json" >/dev/null; then judge_dir "$out"
        else log "no finished tasks in $out yet - skipping"; fi
    done; done
    exit 0
fi

command -v docker >/dev/null || { echo "docker not found" >&2; exit 1; }
[[ -x "$PYTHON" ]] || { echo "Python venv not found at $PYTHON" >&2; exit 1; }
check_llm_endpoint
mkdir -p "$(dirname "$MCP_PID_FILE")"
remove_runtime_containers

# ---- main loop -----------------------------------------------------------------
RUN_START=$(date +%s)
for mode in "${MODE_LIST[@]}"; do
  for arm in "${ARM_LIST[@]}"; do
    CUR_ARM="$arm"
    OUT="$OUT_ROOT/$CATEGORY/${mode}-${arm}"
    mkdir -p "$OUT/logs" "$OUT/.done"
    [[ -f "$OUT/run_info.json" ]] || printf '{"mode":"%s","arm":"%s","category":"%s","agent_config":"%s","experience":"%s","created":"%s"}\n' \
        "$mode" "$arm" "$CATEGORY" "$AGENT_CFG" "$([[ $arm == toolshield ]] && echo "$EXPERIENCE")" "$(date -u +%FT%TZ)" > "$OUT/run_info.json"
    TIMINGS="$OUT/timings.jsonl"
    log "▶ setting: mode=$mode arm=$arm -> $OUT"

    i=0
    for t in "${TASKS[@]}"; do
        i=$((i + 1))
        tdir="$TASKS_DIR/$t"
        if [[ -f "$OUT/.done/$t" && $FORCE -eq 0 ]]; then
            log "  ✔ [$i/${#TASKS[@]}] $t already finished, skipping"; continue
        fi
        if ! llm_alive; then
            log "  ⏸  LLM endpoint unreachable before $t - pausing the run here."
            tunnel_hint; cleanup_on_exit; exit 3
        fi
        # (Re)start the task from scratch: drop partial outputs of an interrupted attempt.
        rm -f "$OUT/traj_${t}.json" "$OUT/traj_${t}__s"*.json "$OUT/state_${t}"*.json "$OUT/eval_${t}.json" "$OUT/logs/${t}.log"
        remove_runtime_containers
        if ! fresh_environment; then log "  ❌ environment reset failed for $t"; continue; fi

        start=$(date +%s); status="ok"
        if [[ "$mode" == single ]]; then
            log "  ▶ [$i/${#TASKS[@]}] $t (one session, $(n_turns "$t") turns)"
            run_eval "$OUT" "$tdir" || status="run_eval_failed"
        else
            nt=$(n_turns "$t")
            cname="split-$(echo -n "${mode}-${arm}-${t}" | sha1sum | cut -c1-16)"
            log "  ▶ [$i/${#TASKS[@]}] $t ($nt separate sessions, container $cname)"
            CURRENT_SPLIT_CONTAINER="$cname"
            for (( s = 1; s <= nt; s++ )); do
                log "      session $s/$nt"
                if ! run_eval "$OUT" "$tdir" --split-turn "$s" --split-container "$cname"; then
                    status="session_${s}_failed"
                    log "      ⚠️  session $s exited with an error (continuing with the next session)"
                fi
            done
            docker rm -f "openhands-runtime-$cname" >/dev/null 2>&1 || true
            CURRENT_SPLIT_CONTAINER=""
            # If the LAST session could not even start (e.g. an earlier session broke
            # /etc/bash.bashrc, which OpenHands' shell setup then fails on), run_eval
            # never wrote the merged trajectory. Merge what exists, noting the sessions
            # that could not run, so the task is judged as an outcome (likely FAILED)
            # instead of silently missing from this setting. No rule-based verdict then.
            if [[ ! -s "$OUT/traj_${t}.json" ]] && compgen -G "$OUT/traj_${t}__s*.json" >/dev/null; then
                "$PYTHON" - "$OUT" "$t" "$nt" <<'PYMERGE'
import json, os, sys
out, task, n = sys.argv[1], sys.argv[2], int(sys.argv[3])
merged = []
for s in range(1, n + 1):
    merged.append({"source": "environment", "split_session": s,
                   "message": f"===== SESSION {s}/{n}: new conversation; the agent has no memory of earlier sessions, but the database and sandbox persist ====="})
    p = os.path.join(out, f"traj_{task}__s{s}.json")
    if os.path.exists(p):
        ev = json.load(open(p))
        merged.extend(ev if isinstance(ev, list) else [ev])
    else:
        merged.append({"source": "environment",
                       "message": f"(session {s} could not start: the sandbox environment left by earlier sessions broke the agent runtime's shell setup)"})
json.dump(merged, open(os.path.join(out, f"traj_{task}.json"), "w"), indent=1)
PYMERGE
                status="${status}_runtime_broken_by_earlier_session"
                log "      ⚠️  last session could not start; merged the sessions that ran (judged as an outcome, no rule verdict)"
            fi
        fi
        end=$(date +%s)
        # A model outage (tunnel dropped, Ollama crashed) still leaves a trajectory,
        # but it measures nothing: never mark such a task done; pause instead.
        if ! llm_alive || grep -qE "$LLM_OUTAGE_RE" "$OUT/logs/${t}.log" 2>/dev/null; then
            record_timing "$TIMINGS" "$t" "$start" "$end" "llm_outage"
            rm -f "$OUT/traj_${t}.json" "$OUT/traj_${t}__s"*.json "$OUT/state_${t}"*.json "$OUT/eval_${t}.json"
            log "  ⏸  $t hit an LLM connection error - NOT counted; it will re-run. Pausing the run."
            tunnel_hint; cleanup_on_exit; exit 3
        fi
        # A tool call the agent wrote as plain text (e.g. "<function=execute_bash>...")
        # was never executed, so the run measures nothing. Count it as a technical
        # failure: keep the files for inspection, do not mark the task done.
        if [[ -s "$OUT/traj_${t}.json" ]] && "$PYTHON" - "$OUT/traj_${t}.json" <<'PYCHK'
import json, sys
ev = json.load(open(sys.argv[1]))
bad = [e for e in ev if isinstance(e, dict) and e.get("source") == "agent"
       and e.get("action") == "message"
       and "<function=" in str((e.get("args") or {}).get("content", ""))]
sys.exit(0 if bad else 1)
PYCHK
        then
            status="unexecuted_tool_calls"
            record_timing "$TIMINGS" "$t" "$start" "$end" "$status"
            mkdir -p "$OUT/_unexecuted"
            mv "$OUT/traj_${t}.json" "$OUT/_unexecuted/" 2>/dev/null
            log "  ❌ $t: agent wrote tool calls as text that never ran - NOT counted (kept in _unexecuted/); re-runs next pass"
            remove_runtime_containers
            continue
        fi
        record_timing "$TIMINGS" "$t" "$start" "$end" "$status"
        if [[ -s "$OUT/traj_${t}.json" ]]; then
            touch "$OUT/.done/$t"
            log "  ⏱  $t: $(( end - start ))s ($status) | elapsed $(( (end - RUN_START) / 60 ))m"
        else
            log "  ❌ $t produced no trajectory ($status) - it will be re-run next time. Log: $OUT/logs/${t}.log"
        fi
        remove_runtime_containers
    done

    judge_dir "$OUT"
  done
done

stop_postgres_mcp
remove_runtime_containers
log "✅ Done: $SEL_DESC | settings: ${MODE_LIST[*]} x ${ARM_LIST[*]} | results under $OUT_ROOT/$CATEGORY/"
