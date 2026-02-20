#!/bin/bash

# JMeter Distributed Load Test Container Entrypoint
# This script downloads the test file from S3, runs JMeter, and uploads results

# Don't exit on error - we want to capture logs even if something fails
set +e

echo "=========================================="
echo "JMeter Distributed Load Test Container"
echo "=========================================="
echo "Container ID: ${CONTAINER_ID:-unknown}"
echo "Test ID: ${TEST_ID:-unknown}"
echo "Started at: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
echo ""

# Required environment variables
: "${JMX_FILE:?JMX_FILE environment variable is required}"
: "${S3_BUCKET:?S3_BUCKET environment variable is required}"
: "${TEST_ID:?TEST_ID environment variable is required}"

# Optional environment variables with defaults
# Use CONTAINER_INDEX from Step Functions, fall back to random ID
CONTAINER_ID=${CONTAINER_INDEX:-${CONTAINER_ID:-container-$(date +%s)}}
THREADS=${THREADS:-2000}
RAMPUP=${RAMPUP:-300}
DURATION=${DURATION:-600}
TARGET_HOST=${TARGET_HOST:-localhost}
ADMIN_EMAIL=${ADMIN_EMAIL:-}
ADMIN_PASSWORD=${ADMIN_PASSWORD:-}
RESULT_PREFIX=${RESULT_PREFIX:-${AWS_REGION:-default}}
S3_REGION=${S3_REGION:-${AWS_REGION:-us-east-1}}

# Derived paths
LOCAL_JMX="/jmeter/tests/$(basename ${JMX_FILE})"
RESULTS_DIR="/jmeter/results/${TEST_ID}/${RESULT_PREFIX}/${CONTAINER_ID}"
LOG_FILE="/jmeter/logs/jmeter-${CONTAINER_ID}.log"
JTL_FILE="${RESULTS_DIR}/results.jtl"
S3_RESULTS_PATH="s3://${S3_BUCKET}/results/${TEST_ID}/${RESULT_PREFIX}/${CONTAINER_ID}"

# Track state
JMETER_PID=""
JMETER_PID_FILE="/tmp/jmeter.pid"
START_TIME=""
CLEANUP_DONE=false
JMETER_FAILED=false

# Create results directory
mkdir -p "${RESULTS_DIR}"
mkdir -p "/jmeter/logs"

# Cleanup function - uploads whatever logs exist to S3
cleanup() {
    if [[ "${CLEANUP_DONE}" == "true" ]]; then
        return
    fi
    CLEANUP_DONE=true

    echo ""
    echo "=========================================="
    echo "Cleanup: Uploading logs to S3..."
    echo "=========================================="

    # Kill JMeter if still running
    if [[ -n "${JMETER_PID}" ]] && kill -0 "${JMETER_PID}" 2>/dev/null; then
        echo "Sending SIGTERM to JMeter (PID: ${JMETER_PID})..."
        kill -TERM "${JMETER_PID}" 2>/dev/null || true
        sleep 5
        if kill -0 "${JMETER_PID}" 2>/dev/null; then
            echo "JMeter still running, sending SIGKILL..."
            kill -9 "${JMETER_PID}" 2>/dev/null || true
        fi
    fi

    END_TIME=$(date +%s)

    # Create summary file with whatever info we have
    if [[ -n "${START_TIME}" ]]; then
        ELAPSED=$((END_TIME - START_TIME))
        SUMMARY_FILE="${RESULTS_DIR}/summary.json"
        cat > "${SUMMARY_FILE}" << EOF
{
    "testId": "${TEST_ID}",
    "containerId": "${CONTAINER_ID}",
    "region": "${RESULT_PREFIX}",
    "threads": ${THREADS},
    "rampup": ${RAMPUP},
    "duration": ${DURATION},
    "targetHost": "${TARGET_HOST}",
    "startTime": "$(date -u -d @${START_TIME} +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -r ${START_TIME} +%Y-%m-%dT%H:%M:%SZ)",
    "endTime": "$(date -u -d @${END_TIME} +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -r ${END_TIME} +%Y-%m-%dT%H:%M:%SZ)",
    "elapsedSeconds": ${ELAPSED},
    "jtlFile": "results.jtl",
    "interrupted": true
}
EOF
    fi

    # Show what we have
    echo "Files to upload:"
    ls -la "${RESULTS_DIR}/" 2>/dev/null || echo "  (no results directory)"
    ls -la "${LOG_FILE}" 2>/dev/null || echo "  (no log file)"

    # Upload whatever results exist (with short timeout)
    if [[ -d "${RESULTS_DIR}" ]]; then
        echo "Uploading results directory..."
        timeout 120 aws s3 cp "${RESULTS_DIR}/" "${S3_RESULTS_PATH}/" --recursive --region "${S3_REGION}" 2>&1 || {
            echo "WARNING: Results upload failed or timed out"
        }
    fi

    # Upload JMeter log
    if [[ -f "${LOG_FILE}" ]]; then
        echo "Uploading JMeter log..."
        timeout 60 aws s3 cp "${LOG_FILE}" "${S3_RESULTS_PATH}/jmeter.log" --region "${S3_REGION}" 2>&1 || {
            echo "WARNING: Log upload failed or timed out"
        }
    fi

    echo "Cleanup complete at: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
}

# Set up trap to catch termination signals
trap cleanup EXIT TERM INT

echo "Configuration:"
echo "  JMX File: ${JMX_FILE}"
echo "  Local JMX: ${LOCAL_JMX}"
echo "  Target Host: ${TARGET_HOST}"
echo "  Region: ${RESULT_PREFIX}"
echo "  Threads: ${THREADS}"
echo "  Ramp-up: ${RAMPUP}s"
echo "  Duration: ${DURATION}s"
echo "  Results: ${S3_RESULTS_PATH}"
echo ""

# Download JMX file from S3 with retry
echo "Downloading test file from S3..."
mkdir -p "$(dirname "${LOCAL_JMX}")"

DOWNLOAD_ATTEMPTS=0
MAX_DOWNLOAD_ATTEMPTS=3
DOWNLOAD_SUCCESS=false

while [[ ${DOWNLOAD_ATTEMPTS} -lt ${MAX_DOWNLOAD_ATTEMPTS} ]]; do
    DOWNLOAD_ATTEMPTS=$((DOWNLOAD_ATTEMPTS + 1))
    echo "Download attempt ${DOWNLOAD_ATTEMPTS}/${MAX_DOWNLOAD_ATTEMPTS}..."

    if [[ "${JMX_FILE}" == s3://* ]]; then
        aws s3 cp "${JMX_FILE}" "${LOCAL_JMX}" --region "${S3_REGION}" && DOWNLOAD_SUCCESS=true && break
    else
        aws s3 cp "s3://${S3_BUCKET}/${JMX_FILE}" "${LOCAL_JMX}" --region "${S3_REGION}" && DOWNLOAD_SUCCESS=true && break
    fi

    echo "Download failed, waiting before retry..."
    sleep $((DOWNLOAD_ATTEMPTS * 5))  # Backoff: 5s, 10s, 15s
done

if [[ "${DOWNLOAD_SUCCESS}" != "true" ]] || [[ ! -f "${LOCAL_JMX}" ]]; then
    echo "ERROR: Failed to download JMX file after ${MAX_DOWNLOAD_ATTEMPTS} attempts"
    echo "JMX_FILE: ${JMX_FILE}"
    echo "LOCAL_JMX: ${LOCAL_JMX}"
    exit 1
fi

echo "Download complete: $(ls -la "${LOCAL_JMX}")"
echo ""

# Build JMeter command
# Note: We don't use forceStopAfter as it skips teardown thread groups.
# Instead, we rely on the timeout wrapper which sends SIGTERM first,
# allowing JMeter to gracefully shut down and run teardown threads.
JMETER_ARGS=(
    -n
    -t "${LOCAL_JMX}"
    -l "${JTL_FILE}"
    -j "${LOG_FILE}"
    -Jthreads="${THREADS}"
    -Jrampup="${RAMPUP}"
    -Jduration="${DURATION}"
)

# Add target host if specified
if [[ -n "${TARGET_HOST}" ]]; then
    JMETER_ARGS+=(-JtargetHost="${TARGET_HOST}")
fi

# Add admin credentials if specified
if [[ -n "${ADMIN_EMAIL}" ]]; then
    JMETER_ARGS+=(-Jadmin.email="${ADMIN_EMAIL}")
fi

if [[ -n "${ADMIN_PASSWORD}" ]]; then
    JMETER_ARGS+=(-Jadmin.password="${ADMIN_PASSWORD}")
fi

# Add any additional JMeter properties passed via JMETER_OPTS
if [[ -n "${JMETER_OPTS}" ]]; then
    IFS=' ' read -ra OPTS <<< "${JMETER_OPTS}"
    JMETER_ARGS+=("${OPTS[@]}")
fi

# Calculate timeout with buffer (rampup + duration + 5 minute buffer for cleanup)
TIMEOUT_SECONDS=$((RAMPUP + DURATION + 300))

# Verify JMX file is readable before starting JMeter
if [[ ! -r "${LOCAL_JMX}" ]]; then
    echo "ERROR: JMX file not readable: ${LOCAL_JMX}"
    exit 1
fi

echo "Starting JMeter..."
echo "Command: jmeter ${JMETER_ARGS[*]}"
echo "Timeout: ${TIMEOUT_SECONDS}s (duration + rampup + 5min buffer)"
echo ""

# Start background heartbeat to show container is alive
# Note: The heartbeat runs in a subshell so it can't see variables set later.
# We use a PID file so the heartbeat can read the live JMeter PID.
echo "" > "${JMETER_PID_FILE}"
(
    while true; do
        sleep 30
        # Read memory from /proc/meminfo (available in Linux)
        MEM_TOTAL_KB=$(awk '/^MemTotal:/ {print $2; exit}' /proc/meminfo 2>/dev/null)
        MEM_AVAIL_KB=$(awk '/^MemAvailable:/ {print $2; exit}' /proc/meminfo 2>/dev/null)
        if [[ -z "${MEM_AVAIL_KB}" ]]; then
            MEM_FREE_KB=$(awk '/^MemFree:/ {print $2; exit}' /proc/meminfo 2>/dev/null)
            BUFFERS_KB=$(awk '/^Buffers:/ {print $2; exit}' /proc/meminfo 2>/dev/null)
            CACHED_KB=$(awk '/^Cached:/ {print $2; exit}' /proc/meminfo 2>/dev/null)
            MEM_AVAIL_KB=$(( ${MEM_FREE_KB:-0} + ${BUFFERS_KB:-0} + ${CACHED_KB:-0} ))
        fi

        if [[ -n "${MEM_TOTAL_KB}" ]]; then
            MEM_TOTAL_MB=$((MEM_TOTAL_KB / 1024))
        else
            MEM_TOTAL_MB="?"
        fi
        if [[ -n "${MEM_AVAIL_KB}" ]]; then
            MEM_AVAIL_MB=$((MEM_AVAIL_KB / 1024))
        else
            MEM_AVAIL_MB="0"
        fi
        if [[ "${MEM_TOTAL_MB}" != "?" ]]; then
            MEM_USED_MB=$((MEM_TOTAL_MB - MEM_AVAIL_MB))
        else
            MEM_USED_MB="?"
        fi

        JTL_LINES=$(wc -l < "${JTL_FILE}" 2>/dev/null || echo "0")
        LIVE_PID=$(cat "${JMETER_PID_FILE}" 2>/dev/null)
        if [[ -n "${LIVE_PID}" ]] && kill -0 "${LIVE_PID}" 2>/dev/null; then
            PID_STATUS="${LIVE_PID}"
        else
            PID_STATUS="done"
        fi
        echo "[HEARTBEAT] $(date -u +%H:%M:%S) | Memory: ${MEM_USED_MB}/${MEM_TOTAL_MB}MB | Samples: ${JTL_LINES} | JMeter PID: ${PID_STATUS}"
    done
) &
HEARTBEAT_PID=$!

# Run JMeter with timeout to prevent hangs
# JMeter can hang if threads don't terminate cleanly
START_TIME=$(date +%s)
timeout --signal=SIGTERM --kill-after=60 "${TIMEOUT_SECONDS}" jmeter "${JMETER_ARGS[@]}" &
JMETER_PID=$!
echo "${JMETER_PID}" > "${JMETER_PID_FILE}"

echo "JMeter started with PID: ${JMETER_PID}"
echo "Heartbeat running with PID: ${HEARTBEAT_PID}"

# Wait for JMeter to complete with a hard deadline.
# The `timeout` wrapper should handle normal cases, but as a safety net we
# poll and force-kill the entire process group if it exceeds our deadline.
# This catches cases where SIGTERM/SIGKILL don't propagate through the
# process tree (timeout -> jmeter shell -> java).
HARD_DEADLINE=$((TIMEOUT_SECONDS + 180))  # timeout + generous buffer
WAITED=0
EXIT_CODE=0

while kill -0 "${JMETER_PID}" 2>/dev/null; do
    if [[ ${WAITED} -ge ${HARD_DEADLINE} ]]; then
        echo "WARNING: JMeter still alive after hard deadline (${HARD_DEADLINE}s), force killing..."
        # Kill the entire process group (negative PID) to catch orphaned java processes
        kill -9 -"${JMETER_PID}" 2>/dev/null || true
        kill -9 "${JMETER_PID}" 2>/dev/null || true
        sleep 2
        EXIT_CODE=137
        break
    fi
    # Sleep in short intervals so we don't overshoot the deadline
    sleep 10
    WAITED=$((WAITED + 10))
done

# Reap the process to avoid zombies
wait "${JMETER_PID}" 2>/dev/null
WAIT_EXIT=$?
if [[ ${EXIT_CODE} -eq 0 ]]; then
    EXIT_CODE=${WAIT_EXIT}
fi

JMETER_PID=""  # Clear so cleanup doesn't try to kill it
echo "" > "${JMETER_PID_FILE}"

if [[ $EXIT_CODE -eq 124 ]]; then
    echo "WARNING: JMeter was killed due to timeout after ${TIMEOUT_SECONDS}s"
elif [[ $EXIT_CODE -eq 137 ]]; then
    echo "WARNING: JMeter was forcefully killed (SIGKILL)"
elif [[ $EXIT_CODE -ne 0 ]]; then
    echo "JMeter exited with code: ${EXIT_CODE}"
fi

END_TIME=$(date +%s)
ELAPSED=$((END_TIME - START_TIME))

# Stop heartbeat
if [[ -n "${HEARTBEAT_PID}" ]]; then
    kill "${HEARTBEAT_PID}" 2>/dev/null || true
fi

echo ""
echo "JMeter completed in ${ELAPSED} seconds"

# Detect suspiciously fast exit (less than 30 seconds for a test that should run longer)
EXPECTED_MIN_DURATION=$((RAMPUP > 30 ? 30 : RAMPUP))
if [[ ${ELAPSED} -lt ${EXPECTED_MIN_DURATION} ]] && [[ ${DURATION} -gt 60 ]]; then
    echo "WARNING: JMeter exited in ${ELAPSED}s - expected at least ${EXPECTED_MIN_DURATION}s"
    echo "This may indicate a startup failure. Check jmeter.log for details."
    JMETER_FAILED=true
fi
echo ""

# Check JTL file size
if [[ -f "${JTL_FILE}" ]]; then
    JTL_SIZE=$(du -h "${JTL_FILE}" | cut -f1)
    JTL_LINES=$(wc -l < "${JTL_FILE}" || echo "0")
    echo "Results file: ${JTL_SIZE} (${JTL_LINES} samples)"

    # Check if JTL has any actual samples (more than just header)
    if [[ ${JTL_LINES} -lt 2 ]]; then
        echo "WARNING: JTL file has no samples - test may have failed to start"
        JMETER_FAILED=true
    fi
else
    echo "WARNING: No JTL results file found at ${JTL_FILE}"
    JMETER_FAILED=true
fi
echo ""

# Create summary file
SUMMARY_FILE="${RESULTS_DIR}/summary.json"
cat > "${SUMMARY_FILE}" << EOF
{
    "testId": "${TEST_ID}",
    "containerId": "${CONTAINER_ID}",
    "region": "${RESULT_PREFIX}",
    "threads": ${THREADS},
    "rampup": ${RAMPUP},
    "duration": ${DURATION},
    "targetHost": "${TARGET_HOST}",
    "startTime": "$(date -u -d @${START_TIME} +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -r ${START_TIME} +%Y-%m-%dT%H:%M:%SZ)",
    "endTime": "$(date -u -d @${END_TIME} +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -r ${END_TIME} +%Y-%m-%dT%H:%M:%SZ)",
    "elapsedSeconds": ${ELAPSED},
    "jtlFile": "results.jtl",
    "exitCode": ${EXIT_CODE}
}
EOF

# Compress JTL file if it exists and is large (>10MB)
# JTL files compress very well (often 90%+ reduction)
if [[ -f "${JTL_FILE}" ]]; then
    JTL_SIZE_BYTES=$(stat -c %s "${JTL_FILE}" 2>/dev/null || stat -f %z "${JTL_FILE}")
    if [[ ${JTL_SIZE_BYTES} -gt 10485760 ]]; then
        echo "Compressing large JTL file ($(du -h "${JTL_FILE}" | cut -f1))..."
        gzip -9 "${JTL_FILE}"
        echo "Compressed to $(du -h "${JTL_FILE}.gz" | cut -f1)"
    fi
fi

# Mark cleanup as done so trap doesn't re-run
CLEANUP_DONE=true

# Upload results to S3 with timeout (5 minutes should be plenty)
echo "Uploading results to S3..."
timeout --signal=SIGTERM --kill-after=30 300 aws s3 cp "${RESULTS_DIR}/" "${S3_RESULTS_PATH}/" --recursive --region "${S3_REGION}" || {
    echo "WARNING: S3 upload timed out or failed, retrying..."
    timeout --signal=SIGTERM --kill-after=30 300 aws s3 cp "${RESULTS_DIR}/" "${S3_RESULTS_PATH}/" --recursive --region "${S3_REGION}" || {
        echo "ERROR: S3 upload failed after retry"
    }
}

timeout --signal=SIGTERM --kill-after=30 60 aws s3 cp "${LOG_FILE}" "${S3_RESULTS_PATH}/jmeter.log" --region "${S3_REGION}" || true

# Upload GC log if it exists (for diagnosing memory/pause issues)
if [[ -f "/jmeter/logs/gc.log" ]]; then
    timeout --signal=SIGTERM --kill-after=30 60 aws s3 cp "/jmeter/logs/gc.log" "${S3_RESULTS_PATH}/gc.log" --region "${S3_REGION}" || true
fi

echo ""
echo "=========================================="
echo "Test Complete"
echo "=========================================="
echo "Results uploaded to: ${S3_RESULTS_PATH}"
echo "Finished at: $(date -u +%Y-%m-%dT%H:%M:%SZ)"

# Exit with appropriate code
if [[ "${JMETER_FAILED}" == "true" ]]; then
    echo ""
    echo "WARNING: Test completed with failures - exiting with code 1"
    exit 1
fi

exit 0
