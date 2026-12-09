#!/bin/bash
# MLflow startup script for devcontainer
# Ensures MLflow UI starts cleanly and validates connectivity
# Works in both local dev containers and GitHub Codespaces

set -e

cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.."
WORKSPACE_DIR="$PWD"

MLFLOW_PORT=8885
MLFLOW_LOG="/tmp/mlflow.log"
MLFLOW_PID_FILE="/tmp/mlflow.pid"
BACKEND_URI="sqlite:///mlruns.db"

exec 9>"${MLFLOW_PID_FILE}.lock"
flock -x 9

# Detect if running in GitHub Codespaces
if [ -n "$CODESPACES" ]; then
    # In Codespaces, allow the domain
    MLFLOW_HOST="0.0.0.0"
    MLFLOW_ALLOWED_HOSTS="*.github.dev,localhost:$MLFLOW_PORT,127.0.0.1:$MLFLOW_PORT"
else
    # VS Code can forward the container's loopback interface.
    MLFLOW_HOST="127.0.0.1"
    MLFLOW_ALLOWED_HOSTS="localhost:$MLFLOW_PORT,127.0.0.1:$MLFLOW_PORT"
fi

api_ready() {
    curl --fail --silent --show-error --connect-timeout 2 --max-time 5 \
        --header "Content-Type: application/json" \
        --data '{"max_results":1}' \
        "http://127.0.0.1:$MLFLOW_PORT/api/2.0/mlflow/experiments/search" \
        > /dev/null
}

# Track process identity as well as PID so a reused PID is never signalled.
declare -A PROCESS_STARTS
track_process_tree() {
    local pid="$1" child started
    if [[ -v PROCESS_STARTS[$pid] ]]; then
        return
    fi
    if ! started=$(ps -p "$pid" -o lstart=); then
        return
    fi
    PROCESS_STARTS[$pid]="$started"
    while read -r child; do
        track_process_tree "$child"
    done < <(ps -u "$(id -u)" -o pid=,ppid= | awk -v parent="$pid" '$2 == parent {print $1}')
}

same_process() {
    local pid="$1" started state
    started=$(ps -p "$pid" -o lstart=)
    state=$(ps -p "$pid" -o stat=)
    [[ -n "$started" && "$started" == "${PROCESS_STARTS[$pid]}" && "$state" != Z* ]]
}

cleanup_old_process() {
    local pid command cwd attempt remaining
    while read -r pid command; do
        if [[ "$command" =~ (^|/|[[:space:]])mlflow[[:space:]]+(ui|server)[[:space:]] ||
              "$command" == *"mlflow.server.fastapi_app:app"* ]]; then
            if [[ ! "$command" =~ [[:space:]]--port(=|[[:space:]]+)$MLFLOW_PORT([[:space:]]|$) ]]; then
                continue
            fi
            cwd=$(readlink "/proc/$pid/cwd") || continue
            if [ "$cwd" = "$WORKSPACE_DIR" ]; then
                track_process_tree "$pid"
            fi
        fi
    done < <(ps -u "$(id -u)" -o pid=,args=)

    for pid in "${!PROCESS_STARTS[@]}"; do
        if same_process "$pid"; then
            echo "Stopping unhealthy workspace MLflow process (PID: $pid)"
            if ! kill -TERM "$pid"; then
                echo "Could not signal MLflow PID $pid; checking whether it exited." >&2
            fi
        fi
    done
    for ((attempt=0; attempt<15; attempt++)); do
        remaining=0
        for pid in "${!PROCESS_STARTS[@]}"; do
            if same_process "$pid"; then
                remaining=1
            fi
        done
        if [ "$remaining" -eq 0 ]; then
            return
        fi
        sleep 1
    done
    for pid in "${!PROCESS_STARTS[@]}"; do
        if same_process "$pid"; then
            echo "MLflow PID $pid did not stop after 15 seconds; force-killing." >&2
            kill -KILL "$pid"
        fi
    done
}

port_is_listening() {
    local listeners
    if ! listeners=$(ss -H -ltn "sport = :$MLFLOW_PORT"); then
        echo "Cannot inspect port $MLFLOW_PORT; aborting startup." >&2
        exit 1
    fi
    [ -n "$listeners" ]
}

ensure_port_available() {
    local attempt
    for ((attempt=0; attempt<5; attempt++)); do
        if ! port_is_listening; then
            return
        fi
        sleep 1
    done
    echo "Port $MLFLOW_PORT is still occupied. Refusing to kill an unrelated service." >&2
    ss -ltnp "sport = :$MLFLOW_PORT" >&2
    return 1
}

reuse_existing_mlflow() {
    if api_ready; then
        echo "MLflow is already ready on port $MLFLOW_PORT; leaving it running."
        return 0
    fi
    return 1
}

# Start MLflow
start_mlflow() {
    echo "Starting MLflow on port $MLFLOW_PORT..."
    nohup mlflow server \
        --host "$MLFLOW_HOST" \
        --port "$MLFLOW_PORT" \
        --backend-store-uri "$BACKEND_URI" \
        --allowed-hosts "$MLFLOW_ALLOWED_HOSTS" \
        >"$MLFLOW_LOG" 2>&1 < /dev/null 9>&- &
    NEW_PID=$!
    echo "$NEW_PID" > "$MLFLOW_PID_FILE"
    echo "MLflow process started (PID: $NEW_PID)"
}

# Wait for MLflow to be ready
wait_for_mlflow() {
    local max_attempts=30
    local attempt=0
    
    while [ $attempt -lt $max_attempts ]; do
        if ! kill -0 "$NEW_PID" 2>/dev/null; then
            echo "MLflow exited during startup. Logs:" >&2
            tail -30 "$MLFLOW_LOG" >&2
            return 1
        fi
        if api_ready; then
            echo "✓ MLflow is ready on port $MLFLOW_PORT"
            return 0
        fi
        attempt=$((attempt + 1))
        echo "Waiting for MLflow... ($attempt/$max_attempts)"
        sleep 1
    done
    
    echo "✗ MLflow failed to start. Logs:"
    tail -30 "$MLFLOW_LOG"
    return 1
}

# Main flow
if reuse_existing_mlflow; then
    exit 0
fi
cleanup_old_process
ensure_port_available
start_mlflow
wait_for_mlflow

