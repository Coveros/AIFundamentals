#!/bin/bash
# MLflow startup script for devcontainer
# Ensures MLflow UI starts cleanly and validates connectivity
# Works in both local dev containers and GitHub Codespaces

set -e

MLFLOW_PORT=8885
MLFLOW_LOG="/tmp/mlflow.log"
MLFLOW_PID_FILE="/tmp/mlflow.pid"
BACKEND_URI="sqlite:///mlruns.db"

# Detect if running in GitHub Codespaces
if [ -n "$CODESPACES" ]; then
    # In Codespaces, allow the domain
    MLFLOW_HOST="0.0.0.0"
    MLFLOW_ALLOWED_HOSTS="*.github.dev,localhost,127.0.0.1"
else
    # In local dev container, use localhost-only to avoid Host header validation issues
    MLFLOW_HOST="127.0.0.1"
    MLFLOW_ALLOWED_HOSTS="localhost,127.0.0.1"
fi

# Clean up old process and stale files
cleanup_old_process() {
    # Kill any stale MLflow processes by name, regardless of PID file
    # This handles cases where the PID file is missing after VM restart
    if pgrep -f "mlflow (ui|server)" > /dev/null 2>&1; then
        echo "Found stale MLflow processes, terminating..."
        pgrep -f "mlflow (ui|server)" | while read PID; do
            echo "Killing MLflow process (PID: $PID)"
            kill -9 "$PID" || true
        done
        sleep 1
    fi
    
    # Also try using the PID file if it exists
    if [ -f "$MLFLOW_PID_FILE" ]; then
        OLD_PID=$(cat "$MLFLOW_PID_FILE")
        if kill -0 "$OLD_PID" 2>/dev/null; then
            echo "Stopping old MLflow process (PID: $OLD_PID)"
            kill -9 "$OLD_PID" || true
        fi
        rm -f "$MLFLOW_PID_FILE"
    fi
    
    rm -f "$MLFLOW_LOG"
}

# Start MLflow
start_mlflow() {
    echo "Starting MLflow on port $MLFLOW_PORT..."
    nohup mlflow server \
        --host "$MLFLOW_HOST" \
        --port $MLFLOW_PORT \
        --backend-store-uri "$BACKEND_URI" \
        --allowed-hosts "$MLFLOW_ALLOWED_HOSTS" \
        >"$MLFLOW_LOG" 2>&1 &
    NEW_PID=$!
    echo "$NEW_PID" > "$MLFLOW_PID_FILE"
    echo "MLflow process started (PID: $NEW_PID)"
}

# Wait for MLflow to be ready
wait_for_mlflow() {
    local max_attempts=30
    local attempt=0
    
    while [ $attempt -lt $max_attempts ]; do
        if curl -s http://localhost:$MLFLOW_PORT > /dev/null 2>&1; then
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
cleanup_old_process
start_mlflow
wait_for_mlflow

