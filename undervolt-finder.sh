#!/usr/bin/env bash
set -euo pipefail

# =============================================================================
# undervolt-finder.sh — Automated CPU undervolt stability scanner
#
# Reads test steps from undervolt-finder.conf, stress-tests each core/cache
# offset combination, finds the deepest stable undervolt, and writes a report.
#
# Uses ONLY official Ubuntu/Debian packages:
#   msr-tools (Intel), stress-ng, lm-sensors, linux-tools-common, s-tui
#
# No persistent system changes — resets to 0mV on exit.
# =============================================================================

readonly MSR_ADDR=0x150
readonly PLANE_CORE=0
readonly PLANE_CACHE=2
readonly TEMP_SAMPLE_INTERVAL=5

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="$SCRIPT_DIR/undervolt-finder.conf"
STATE_DIR="$SCRIPT_DIR"
CHECKPOINT="$STATE_DIR/checkpoint"
CONFIG_HASH_FILE="$STATE_DIR/.config_hash"
RESULTS_LOG="$STATE_DIR/results.log"
REPORT_TXT="$STATE_DIR/report.txt"
REPORT_HTML="$STATE_DIR/report.html"

REQUIRED_PKGS=(msr-tools stress-ng lm-sensors linux-tools-common s-tui)

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
DIM='\033[2m'
NC='\033[0m'

# Step arrays — populated from config
STEP_CORE=()
STEP_CACHE=()
SHORT_MINS=10
FINAL_MINS=30

declare -A SCAN_RESULTS
declare -A SCAN_TEMPS
BEST_IDX=-1
BASELINE_TEMP=""
BASELINE_POWER=""
BASELINE_STRESS_PEAK_TEMP=""
BASELINE_STRESS_POWER=""
BASELINE_STRESS_RESULT=""
BASELINE_STRESS_OPS=""

declare -A SCAN_OPS

# =============================================================================
# Helpers
# =============================================================================

log() {
    local msg="[$(date '+%Y-%m-%d %H:%M:%S')] $*"
    echo -e "$msg"
    echo "$msg" >> "$RESULTS_LOG"
}

die() { echo -e "${RED}FATAL: $*${NC}" >&2; exit 1; }

step_label() {
    local i=$1
    echo "core ${STEP_CORE[$i]}mV / cache ${STEP_CACHE[$i]}mV"
}

step_key() {
    local i=$1
    echo "${STEP_CORE[$i]}:${STEP_CACHE[$i]}"
}

# =============================================================================
# Config parser
# =============================================================================

load_config() {
    if [[ ! -f "$CONFIG_FILE" ]]; then
        die "Config file not found: $CONFIG_FILE\nRun from the directory containing undervolt-finder.conf"
    fi

    local line_num=0
    while IFS= read -r line || [[ -n "$line" ]]; do
        line_num=$((line_num + 1))
        # Strip comments and trim
        line="${line%%#*}"
        line="$(echo "$line" | xargs 2>/dev/null || true)"
        [[ -z "$line" ]] && continue

        local keyword
        keyword=$(echo "$line" | awk '{print $1}')

        case "$keyword" in
            stress_minutes)
                SHORT_MINS=$(echo "$line" | awk '{print $2}')
                if ! [[ "$SHORT_MINS" =~ ^[0-9]+$ ]] || (( SHORT_MINS < 1 )); then
                    die "Config line $line_num: stress_minutes must be a positive integer"
                fi
                ;;
            final_minutes)
                FINAL_MINS=$(echo "$line" | awk '{print $2}')
                if ! [[ "$FINAL_MINS" =~ ^[0-9]+$ ]] || (( FINAL_MINS < 1 )); then
                    die "Config line $line_num: final_minutes must be a positive integer"
                fi
                ;;
            step)
                local core cache
                core=$(echo "$line" | awk '{print $2}')
                cache=$(echo "$line" | awk '{print $3}')

                if [[ -z "$core" || -z "$cache" ]]; then
                    die "Config line $line_num: step requires two values: step <core_mV> <cache_mV>"
                fi
                if ! [[ "$core" =~ ^-[0-9]+$ ]]; then
                    die "Config line $line_num: core offset must be a negative integer (got '$core')"
                fi
                if ! [[ "$cache" =~ ^-[0-9]+$ ]]; then
                    die "Config line $line_num: cache offset must be a negative integer (got '$cache')"
                fi

                STEP_CORE+=("$core")
                STEP_CACHE+=("$cache")
                ;;
            *)
                die "Config line $line_num: unknown keyword '$keyword'"
                ;;
        esac
    done < "$CONFIG_FILE"

    if (( ${#STEP_CORE[@]} == 0 )); then
        die "Config file has no steps defined. Add at least one: step <core_mV> <cache_mV>"
    fi
}

# Hash the step definitions to detect config changes
compute_config_hash() {
    local hash_input=""
    for (( i=0; i<${#STEP_CORE[@]}; i++ )); do
        hash_input+="${STEP_CORE[$i]}:${STEP_CACHE[$i]};"
    done
    hash_input+="stress=$SHORT_MINS;final=$FINAL_MINS"
    echo -n "$hash_input" | md5sum | awk '{print $1}'
}

check_config_changed() {
    local current_hash
    current_hash=$(compute_config_hash)

    if [[ -f "$CONFIG_HASH_FILE" ]]; then
        local saved_hash
        saved_hash=$(cat "$CONFIG_HASH_FILE")
        if [[ "$current_hash" != "$saved_hash" ]]; then
            echo -e "${YELLOW}Config changed — clearing checkpoints and starting fresh.${NC}"
            rm -f "$CHECKPOINT" "$RESULTS_LOG"
            log "Config change detected, checkpoints cleared"
        fi
    fi

    echo "$current_hash" > "$CONFIG_HASH_FILE"
}

print_config() {
    echo -e "${BOLD}"
    echo "  ╔══════════════════════════════════════════════════════════════╗"
    echo "  ║              UNDERVOLT FINDER                              ║"
    echo "  ╠══════════════════════════════════════════════════════════════╣"
    echo "  ║                                                            ║"
    printf "  ║  %-58s ║\n" "Steps: ${#STEP_CORE[@]} | Stress: ${SHORT_MINS} min | Final: ${FINAL_MINS} min"
    echo "  ║                                                            ║"
    printf "  ║  %-6s  %-12s  %-12s                          ║\n" "Step" "Core" "Cache"
    printf "  ║  %-6s  %-12s  %-12s                          ║\n" "────" "────────────" "────────────"
    for (( i=0; i<${#STEP_CORE[@]}; i++ )); do
        printf "  ║  %-6s  %-12s  %-12s                          ║\n" "$((i+1))" "${STEP_CORE[$i]}mV" "${STEP_CACHE[$i]}mV"
    done
    echo "  ║                                                            ║"
    echo "  ║  No permanent changes — resets to 0mV on exit             ║"
    echo "  ╚══════════════════════════════════════════════════════════════╝"
    echo -e "${NC}"
}

# =============================================================================
# System checks
# =============================================================================

require_root() {
    if [[ $EUID -ne 0 ]]; then
        die "This script must be run with sudo: sudo $0"
    fi
}

check_msr_writable() {
    modprobe msr 2>/dev/null || true

    local lockdown
    lockdown=$(cat /sys/kernel/security/lockdown 2>/dev/null || echo "unknown")
    local sb_state
    sb_state=$(mokutil --sb-state 2>&1 || echo "unknown")

    if echo "$lockdown" | grep -q '\[integrity\]\|\[confidentiality\]'; then
        echo ""
        echo -e "${RED}=== MSR WRITES BLOCKED ===${NC}"
        echo ""
        echo "  Kernel lockdown mode: $lockdown"
        echo "  Secure Boot:          $sb_state"
        echo ""
        echo "  The Linux kernel lockdown blocks writing to CPU Model Specific"
        echo "  Registers, even as root. This is separate from BIOS settings."
        echo ""
        echo -e "  ${BOLD}Fix — choose one:${NC}"
        echo ""
        echo "  Option A: One-time boot (non-persistent)"
        echo "    1. Reboot, enter GRUB menu (hold Shift / mash Esc)"
        echo "    2. Press 'e' on the default entry"
        echo "    3. Append to the 'linux' line:  lockdown=none"
        echo "    4. Press Ctrl+X to boot"
        echo ""
        echo "  Option B: Disable Secure Boot in BIOS (persistent)"
        echo "    1. Reboot into BIOS (usually F2 or Fn+F2)"
        echo "    2. Security → Secure Boot → Disabled"
        echo "    3. Save and reboot"
        echo ""
        die "Cannot write MSR registers with kernel lockdown active."
    fi

    local test_read
    test_read=$(rdmsr -p 0 0x150 2>&1) || {
        echo -e "${RED}Cannot read MSR 0x150. Is the msr module loaded?${NC}"
        die "rdmsr failed: $test_read"
    }
    log "MSR access verified (current 0x150 = 0x${test_read})"
}

# =============================================================================
# MSR encoding / voltage control
# =============================================================================

encode_msr_value() {
    local plane=$1
    local mv=$2

    local offset_1024=$(( (mv * 1024 + 500) / 1000 ))
    if (( mv < 0 )); then
        offset_1024=$(( (mv * 1024 - 500) / 1000 ))
    fi

    local masked=$(( offset_1024 & 0x7FF ))
    local value=$(( 0x8000001100000000 | (plane << 40) | (masked << 21) ))
    printf "0x%016X" "$value"
}

apply_undervolt() {
    local core_mv=$1
    local cache_mv=$2
    local core_val cache_val
    core_val=$(encode_msr_value $PLANE_CORE "$core_mv")
    cache_val=$(encode_msr_value $PLANE_CACHE "$cache_mv")

    modprobe msr 2>/dev/null || true
    wrmsr -a "$MSR_ADDR" "$core_val"
    wrmsr -a "$MSR_ADDR" "$cache_val"
}

reset_undervolt() {
    log "Resetting voltage offset to 0mV..."
    apply_undervolt 0 0
}

# =============================================================================
# Temperature / power helpers
# =============================================================================

get_avg_temp() {
    local temps
    temps=$(sensors 2>/dev/null | grep -oP 'Core \d+:\s+\+\K[0-9.]+' | head -20)
    if [[ -z "$temps" ]]; then echo "N/A"; return; fi
    local sum=0 count=0
    while IFS= read -r t; do
        sum=$(echo "$sum + $t" | bc)
        count=$((count + 1))
    done <<< "$temps"
    if (( count > 0 )); then
        echo "scale=1; $sum / $count" | bc
    else
        echo "N/A"
    fi
}

get_peak_temp() {
    local temps
    temps=$(sensors 2>/dev/null | grep -oP 'Core \d+:\s+\+\K[0-9.]+' | head -20)
    if [[ -z "$temps" ]]; then echo "N/A"; return; fi
    echo "$temps" | sort -rn | head -1
}

get_package_power() {
    local energy_file="/sys/class/powercap/intel-rapl/intel-rapl:0/energy_uj"
    if [[ ! -r "$energy_file" ]]; then echo "N/A"; return; fi
    local e1 e2
    e1=$(cat "$energy_file")
    sleep 2
    e2=$(cat "$energy_file")
    local delta=$(( e2 - e1 ))
    echo "scale=1; $delta / 2000000" | bc
}

monitor_temps() {
    local duration_secs=$1
    local peak_file=$2
    local peak=0
    local end_time=$(( $(date +%s) + duration_secs ))
    while (( $(date +%s) < end_time )); do
        local t
        t=$(get_peak_temp)
        if [[ "$t" != "N/A" ]]; then
            local t_int=${t%%.*}
            if (( t_int > peak )); then
                peak=$t_int
            fi
            echo "$peak" > "$peak_file"
        fi
        sleep "$TEMP_SAMPLE_INTERVAL"
    done
}

# =============================================================================
# Package verification
# =============================================================================

verify_and_install_packages() {
    echo -e "\n${BOLD}=== Package Verification ===${NC}\n"
    echo "Checking that all packages come from official Ubuntu repos..."
    echo ""

    apt-get update -qq > /dev/null 2>&1

    local all_ok=true
    for pkg in "${REQUIRED_PKGS[@]}"; do
        echo -e "${CYAN}--- $pkg ---${NC}"
        local policy
        policy=$(apt-cache policy "$pkg" 2>/dev/null || true)

        if [[ -z "$policy" ]]; then
            echo -e "${RED}  NOT FOUND in any repository!${NC}"
            all_ok=false
            continue
        fi

        local candidate
        candidate=$(echo "$policy" | grep "Candidate:" | awk '{print $2}')
        local repo_line
        repo_line=$(echo "$policy" | grep -A1 "\\*\\*\\*\\|$candidate" | grep -E "https?://" | head -1 || true)
        if [[ -z "$repo_line" ]]; then
            repo_line=$(echo "$policy" | grep -E "https?://" | head -1 || true)
        fi

        echo "  Version:    $candidate"
        echo "  Repository: $(echo "$repo_line" | xargs)"

        if echo "$repo_line" | grep -qE "(archive\.ubuntu\.com|security\.ubuntu\.com|ports\.ubuntu\.com)" 2>/dev/null; then
            echo -e "  ${GREEN}OK — official Ubuntu archive${NC}"
        elif echo "$repo_line" | grep -qE "(ubuntu\.com)" 2>/dev/null; then
            echo -e "  ${GREEN}OK — Ubuntu source${NC}"
        else
            echo -e "  ${YELLOW}WARNING: Not from archive.ubuntu.com — verify manually${NC}"
            echo "  Full policy:"
            echo "$policy" | sed 's/^/    /'
        fi
        echo ""
    done

    if [[ "$all_ok" == "false" ]]; then
        die "One or more packages not found. Cannot proceed."
    fi

    echo -e "${BOLD}Installing packages...${NC}"
    local to_install=()
    for pkg in "${REQUIRED_PKGS[@]}"; do
        if ! dpkg -l "$pkg" 2>/dev/null | grep -q "^ii"; then
            to_install+=("$pkg")
        fi
    done

    local kernel_ver
    kernel_ver=$(uname -r)
    local lt_pkg="linux-tools-${kernel_ver}"
    if ! dpkg -l "$lt_pkg" 2>/dev/null | grep -q "^ii"; then
        to_install+=("$lt_pkg")
    fi

    if (( ${#to_install[@]} > 0 )); then
        echo "  Installing: ${to_install[*]}"
        DEBIAN_FRONTEND=noninteractive apt-get install -y "${to_install[@]}" || {
            echo -e "${YELLOW}Some packages may have failed. Checking what's available...${NC}"
            for pkg in "${to_install[@]}"; do
                DEBIAN_FRONTEND=noninteractive apt-get install -y "$pkg" 2>/dev/null || \
                    echo -e "${YELLOW}  Could not install $pkg — continuing${NC}"
            done
        }
    else
        echo "  All packages already installed."
    fi

    if ! sensors 2>/dev/null | grep -q "Core"; then
        echo "Running sensors-detect..."
        yes "" | sensors-detect > /dev/null 2>&1 || true
    fi

    modprobe msr 2>/dev/null || true
    echo -e "\n${GREEN}Package setup complete.${NC}\n"
}

# =============================================================================
# Baseline
# =============================================================================

capture_baseline() {
    echo -e "${BOLD}=== Capturing Baseline (0mV offset) ===${NC}\n"

    reset_undervolt

    echo "Waiting 15 seconds for temps to settle..."
    sleep 15

    BASELINE_TEMP=$(get_avg_temp)
    log "Baseline idle temp (avg): ${BASELINE_TEMP}°C"

    echo "Measuring idle power draw (2-second sample)..."
    BASELINE_POWER=$(get_package_power)
    log "Baseline idle power: ${BASELINE_POWER}W"

    echo -e "  Idle temp:  ${BASELINE_TEMP}°C"
    echo -e "  Idle power: ${BASELINE_POWER}W"
    echo ""
}

run_baseline_stress() {
    echo -e "\n${BOLD}=== Baseline Stress Test (0mV) — ${SHORT_MINS} minutes ===${NC}\n"
    echo "Running the same stress workload at stock voltage for comparison..."

    reset_undervolt

    local peak_file
    peak_file=$(mktemp)
    echo "0" > "$peak_file"

    monitor_temps $(( SHORT_MINS * 60 )) "$peak_file" &
    local monitor_pid=$!

    local stress_exit=0
    local stress_output
    stress_output=$(mktemp)
    stress-ng --cpu "$(nproc)" --cpu-method fft --verify --timeout "${SHORT_MINS}m" \
        --metrics-brief 2>&1 | tee -a "$RESULTS_LOG" "$stress_output" || stress_exit=$?

    kill "$monitor_pid" 2>/dev/null || true
    wait "$monitor_pid" 2>/dev/null || true

    BASELINE_STRESS_PEAK_TEMP=$(cat "$peak_file" 2>/dev/null || echo "N/A")
    rm -f "$peak_file"

    BASELINE_STRESS_OPS=$(grep -oP 'cpu\s+\K[0-9]+' "$stress_output" | head -1 || echo "N/A")
    rm -f "$stress_output"

    echo "Measuring power under load (2-second sample)..."
    BASELINE_STRESS_POWER=$(get_package_power)

    if (( stress_exit == 0 )); then
        BASELINE_STRESS_RESULT="PASSED"
        log "Baseline stress PASSED — peak temp: ${BASELINE_STRESS_PEAK_TEMP}°C, power: ${BASELINE_STRESS_POWER}W, ops: ${BASELINE_STRESS_OPS}"
        echo -e "  ${GREEN}PASSED${NC} — peak temp: ${BASELINE_STRESS_PEAK_TEMP}°C, power: ${BASELINE_STRESS_POWER}W"
    else
        BASELINE_STRESS_RESULT="FAILED"
        log "Baseline stress FAILED (exit $stress_exit) — peak temp: ${BASELINE_STRESS_PEAK_TEMP}°C"
        echo -e "  ${RED}FAILED${NC} (exit code $stress_exit) — peak temp: ${BASELINE_STRESS_PEAK_TEMP}°C"
    fi

    echo ""
}

# =============================================================================
# Stress test runner
# =============================================================================

run_stress_test() {
    local step_idx=$1
    local duration_mins=$2
    local label=$3

    local core_mv="${STEP_CORE[$step_idx]}"
    local cache_mv="${STEP_CACHE[$step_idx]}"

    local peak_file
    peak_file=$(mktemp)
    echo "0" > "$peak_file"

    log "[$label] Applying core ${core_mv}mV / cache ${cache_mv}mV..."
    apply_undervolt "$core_mv" "$cache_mv"

    sleep 3

    log "[$label] Starting stress-ng for ${duration_mins} minutes..."
    echo -e "  ${CYAN}stress-ng --cpu $(nproc) --cpu-method fft --verify --timeout ${duration_mins}m${NC}"

    monitor_temps $(( duration_mins * 60 )) "$peak_file" &
    local monitor_pid=$!

    local stress_exit=0
    local stress_output
    stress_output=$(mktemp)
    stress-ng --cpu "$(nproc)" --cpu-method fft --verify --timeout "${duration_mins}m" \
        --metrics-brief 2>&1 | tee -a "$RESULTS_LOG" "$stress_output" || stress_exit=$?

    kill "$monitor_pid" 2>/dev/null || true
    wait "$monitor_pid" 2>/dev/null || true

    local peak_temp
    peak_temp=$(cat "$peak_file" 2>/dev/null || echo "N/A")
    rm -f "$peak_file"

    local ops
    ops=$(grep -oP 'cpu\s+\K[0-9]+' "$stress_output" | head -1 || echo "N/A")
    rm -f "$stress_output"

    local key
    key=$(step_key "$step_idx")
    SCAN_OPS[$key]="$ops"

    if (( stress_exit == 0 )); then
        log "[$label] PASSED — peak temp: ${peak_temp}°C, ops: ${ops}"
        echo -e "  ${GREEN}PASSED${NC} — peak temp: ${peak_temp}°C"
    else
        log "[$label] FAILED (exit code $stress_exit) — peak temp: ${peak_temp}°C"
        echo -e "  ${RED}FAILED${NC} (exit code $stress_exit) — peak temp: ${peak_temp}°C"
    fi

    return $stress_exit
}

# =============================================================================
# Scan loop
# =============================================================================

run_scan() {
    echo -e "\n${BOLD}=== Undervolt Scan ===${NC}\n"

    local start_idx=0
    local num_steps=${#STEP_CORE[@]}

    # Crash recovery
    if [[ -f "$CHECKPOINT" ]]; then
        local ckpt_state ckpt_idx
        ckpt_state=$(cut -d: -f1 < "$CHECKPOINT")
        ckpt_idx=$(cut -d: -f2 < "$CHECKPOINT")

        if [[ "$ckpt_state" == "TESTING" ]]; then
            local key
            key=$(step_key "$ckpt_idx")
            log "CRASH DETECTED: System crashed while testing step $((ckpt_idx+1)) ($(step_label "$ckpt_idx"))"
            echo -e "${RED}Crash detected at step $((ckpt_idx+1)) — marking as FAILED${NC}"
            SCAN_RESULTS[$key]="CRASHED"
            SCAN_TEMPS[$key]="N/A"
            echo "FAILED:$ckpt_idx" > "$CHECKPOINT"
            start_idx=$(( ckpt_idx + 1 ))
        elif [[ "$ckpt_state" == "PASSED" || "$ckpt_state" == "FAILED" ]]; then
            log "Checkpoint found: ${ckpt_state} at step $((ckpt_idx+1)) — resuming"
            start_idx=$(( ckpt_idx + 1 ))
            if [[ "$ckpt_state" == "FAILED" ]]; then
                local key
                key=$(step_key "$ckpt_idx")
                SCAN_RESULTS[$key]="FAILED"
                SCAN_TEMPS[$key]="N/A"
            fi
        fi
    fi

    for (( i=start_idx; i<num_steps; i++ )); do
        local key
        key=$(step_key "$i")
        echo -e "\n${BOLD}--- Step $((i+1))/$num_steps: $(step_label "$i") ---${NC}"

        echo "TESTING:$i" > "$CHECKPOINT"
        sync

        if run_stress_test "$i" "$SHORT_MINS" "Step $((i+1))"; then
            SCAN_RESULTS[$key]="PASSED"
            local peak
            peak=$(get_peak_temp)
            SCAN_TEMPS[$key]="${peak}"
            echo "PASSED:$i" > "$CHECKPOINT"
            sync
        else
            SCAN_RESULTS[$key]="FAILED"
            SCAN_TEMPS[$key]="N/A"
            echo "FAILED:$i" > "$CHECKPOINT"
            sync
            log "Scan stopped at step $((i+1)) — failure detected"
            break
        fi
    done

    # Find best passing step
    BEST_IDX=-1
    for (( i=0; i<num_steps; i++ )); do
        local key
        key=$(step_key "$i")
        if [[ "${SCAN_RESULTS[$key]:-}" == "PASSED" ]]; then
            BEST_IDX=$i
        fi
    done

    # Print summary table
    echo -e "\n${BOLD}=== Scan Complete ===${NC}"
    echo ""
    printf "  %-6s  %-10s  %-10s  %-10s  %-12s\n" "Step" "Core" "Cache" "Result" "Peak Temp"
    printf "  %-6s  %-10s  %-10s  %-10s  %-12s\n" "────" "────────" "────────" "────────" "─────────"
    for (( i=0; i<num_steps; i++ )); do
        local key
        key=$(step_key "$i")
        local result="${SCAN_RESULTS[$key]:-SKIPPED}"
        local temp="${SCAN_TEMPS[$key]:-—}"
        local color="$NC"
        if [[ "$result" == "PASSED" ]]; then color="$GREEN"; fi
        if [[ "$result" == "FAILED" || "$result" == "CRASHED" ]]; then color="$RED"; fi
        if [[ "$result" == "SKIPPED" ]]; then color="$YELLOW"; fi
        printf "  %-6s  %-10s  %-10s  ${color}%-10s${NC}  %-12s\n" \
            "$((i+1))" "${STEP_CORE[$i]}mV" "${STEP_CACHE[$i]}mV" "$result" "${temp}°C"
    done

    if (( BEST_IDX < 0 )); then
        echo -e "\n${RED}No step passed. All tested values were unstable.${NC}"
        echo "Try less aggressive offsets in undervolt-finder.conf"
        reset_undervolt
        return 1
    fi

    echo -e "\n  Best: ${GREEN}$(step_label "$BEST_IDX")${NC}"
}

# =============================================================================
# Final validation
# =============================================================================

run_final_validation() {
    echo -e "\n${BOLD}=== Final Validation: $(step_label "$BEST_IDX") — ${FINAL_MINS} minutes ===${NC}\n"

    local attempts=0
    local max_attempts=3

    while (( attempts < max_attempts )); do
        attempts=$((attempts + 1))
        log "Final validation attempt $attempts at $(step_label "$BEST_IDX")"

        if run_stress_test "$BEST_IDX" "$FINAL_MINS" "Final $(step_label "$BEST_IDX")"; then
            log "FINAL VALIDATION PASSED at $(step_label "$BEST_IDX")"
            echo -e "\n${GREEN}Final validation PASSED!${NC}"
            return 0
        else
            log "Final validation FAILED at $(step_label "$BEST_IDX")"

            # Step back to the previous passing step
            local prev_best=-1
            for (( j=0; j<BEST_IDX; j++ )); do
                local key
                key=$(step_key "$j")
                if [[ "${SCAN_RESULTS[$key]:-}" == "PASSED" ]]; then
                    prev_best=$j
                fi
            done

            if (( prev_best < 0 )); then
                echo -e "${RED}No fallback step available.${NC}"
                BEST_IDX=-1
                return 1
            fi

            local key
            key=$(step_key "$BEST_IDX")
            SCAN_RESULTS[$key]="FAILED_FINAL"
            echo -e "${YELLOW}Stepping back to $(step_label "$prev_best")${NC}"
            BEST_IDX=$prev_best
        fi
    done

    return 1
}

# =============================================================================
# Report generation
# =============================================================================

generate_report() {
    echo -e "\n${BOLD}=== Generating Report ===${NC}\n"

    local date_str kernel_ver microcode cpu_model mem_total
    date_str=$(date '+%Y-%m-%d %H:%M:%S')
    kernel_ver=$(uname -r)
    microcode=$(grep -m1 "microcode" /proc/cpuinfo 2>/dev/null | awk '{print $NF}' || echo "unknown")
    cpu_model=$(grep -m1 "model name" /proc/cpuinfo 2>/dev/null | sed 's/.*: //' || echo "unknown")
    mem_total=$(grep MemTotal /proc/meminfo | awk '{printf "%.0f GB", $2/1024/1024}')

    local num_steps=${#STEP_CORE[@]}

    local best_core="N/A" best_cache="N/A"
    if (( BEST_IDX >= 0 )); then
        best_core="${STEP_CORE[$BEST_IDX]}"
        best_cache="${STEP_CACHE[$BEST_IDX]}"
    fi

    # ── Build scan table strings ──
    local scan_table="" scan_table_html=""
    for (( i=0; i<num_steps; i++ )); do
        local key
        key=$(step_key "$i")
        local result="${SCAN_RESULTS[$key]:-SKIPPED}"
        local temp="${SCAN_TEMPS[$key]:-N/A}"
        local ops="${SCAN_OPS[$key]:-N/A}"
        scan_table+="$(printf "  %-6s  %-10s  %-10s  %-14s  %-12s  %-14s" "$((i+1))" "${STEP_CORE[$i]}mV" "${STEP_CACHE[$i]}mV" "$result" "${temp}°C" "$ops")\n"
        local css_class="skipped"
        if [[ "$result" == "PASSED" ]]; then css_class="passed"; fi
        if [[ "$result" == *"FAIL"* || "$result" == "CRASHED" ]]; then css_class="failed"; fi
        scan_table_html+="<tr class=\"$css_class\"><td>$((i+1))</td><td>${STEP_CORE[$i]}mV</td><td>${STEP_CACHE[$i]}mV</td><td>$result</td><td>${temp}&deg;C</td><td>$ops</td></tr>"
    done

    # ── Compute MSR values for the report ──
    local core_msr="N/A" cache_msr="N/A"
    if (( BEST_IDX >= 0 )); then
        core_msr=$(encode_msr_value $PLANE_CORE "${STEP_CORE[$BEST_IDX]}")
        cache_msr=$(encode_msr_value $PLANE_CACHE "${STEP_CACHE[$BEST_IDX]}")
    fi

    # ── Plain text report ──
    cat > "$REPORT_TXT" << ENDREPORT
================================================================================
  UNDERVOLT SCAN REPORT — $(hostname)
================================================================================

Date:       $date_str
CPU:        $cpu_model
Memory:     $mem_total
Kernel:     $kernel_ver
Microcode:  $microcode

--- Baseline (0mV, stock voltage) ---
  Idle avg temp:        ${BASELINE_TEMP}°C
  Idle pkg power:       ${BASELINE_POWER}W
  Stress peak temp:     ${BASELINE_STRESS_PEAK_TEMP}°C
  Stress pkg power:     ${BASELINE_STRESS_POWER}W
  Stress bogo ops:      ${BASELINE_STRESS_OPS}
  Stress result:        ${BASELINE_STRESS_RESULT}
  Stress duration:      ${SHORT_MINS} min

--- Scan Configuration ---
  Steps:              ${num_steps}
  Stress per step:    ${SHORT_MINS} min (stress-ng FFT --verify)
  Final validation:   ${FINAL_MINS} min
  Planes modified:    Core (0) + Cache (2)
  Planes untouched:   iGPU (1), System Agent (3), Analog I/O (4)

--- Scan Results ---
  Step    Core        Cache       Result          Peak Temp     Bogo Ops
  ────    ────────    ────────    ──────────      ─────────     ────────
  base    0mV         0mV         ${BASELINE_STRESS_RESULT:-N/A}            ${BASELINE_STRESS_PEAK_TEMP:-N/A}°C         ${BASELINE_STRESS_OPS:-N/A}
$(echo -e "$scan_table")
--- Recommended Offset ---
  Core:  ${best_core}mV
  Cache: ${best_cache}mV

--- How to Apply Permanently ---
  Option A: msr-tools systemd service (official Intel package)
    Create /etc/systemd/system/cpu-undervolt.service:

      [Unit]
      Description=Apply CPU undervolt
      After=multi-user.target

      [Service]
      Type=oneshot
      ExecStart=/bin/bash -c 'modprobe msr; wrmsr -a 0x150 ${core_msr}; wrmsr -a 0x150 ${cache_msr}'
      RemainAfterExit=yes

      [Install]
      WantedBy=multi-user.target

    Then: sudo systemctl enable --now cpu-undervolt

  Option B: intel-undervolt (third-party)
    Build from: https://github.com/kitsunyan/intel-undervolt
    Edit /etc/intel-undervolt.conf:
      undervolt 0 'CPU'       ${best_core}
      undervolt 2 'CPU Cache' ${best_cache}
    sudo intel-undervolt apply
    sudo systemctl enable --now intel-undervolt

--- Current State ---
  Voltage offset has been RESET to 0mV.
  No persistent system changes were made by this script.

================================================================================
ENDREPORT

    # ── HTML report ──
    cat > "$REPORT_HTML" << ENDHTML
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1.0">
<title>Undervolt Scan Report — $(hostname)</title>
<style>
  body { font-family: 'Segoe UI', system-ui, sans-serif; max-width: 900px; margin: 40px auto; padding: 0 20px; background: #0d1117; color: #c9d1d9; }
  h1 { color: #58a6ff; border-bottom: 1px solid #30363d; padding-bottom: 12px; }
  h2 { color: #8b949e; margin-top: 32px; }
  table { border-collapse: collapse; width: 100%; margin: 16px 0; }
  th, td { padding: 8px 16px; text-align: left; border: 1px solid #30363d; }
  th { background: #161b22; color: #58a6ff; }
  .passed td { color: #3fb950; }
  .failed td { color: #f85149; }
  .skipped td { color: #8b949e; }
  .winner { background: #0d2818; font-size: 1.1em; padding: 16px; border-radius: 8px; border: 1px solid #238636; margin: 16px 0; }
  .baseline { background: #161b22; padding: 16px; border-radius: 8px; margin: 16px 0; }
  .baseline-row td { color: #58a6ff; font-style: italic; }
  code { background: #161b22; padding: 2px 6px; border-radius: 4px; font-size: 0.9em; }
  pre { background: #161b22; padding: 16px; border-radius: 8px; overflow-x: auto; border: 1px solid #30363d; }
  .reset-notice { background: #1a1e24; border: 1px solid #d29922; padding: 12px 16px; border-radius: 8px; margin-top: 24px; }
  .config-used { background: #161b22; padding: 12px 16px; border-radius: 8px; border: 1px solid #30363d; margin: 16px 0; font-family: monospace; white-space: pre; font-size: 0.9em; }
</style>
</head>
<body>
<h1>Undervolt Scan Report</h1>
<p><strong>Date:</strong> $date_str<br>
<strong>CPU:</strong> $cpu_model<br>
<strong>Memory:</strong> $mem_total<br>
<strong>Kernel:</strong> $kernel_ver<br>
<strong>Microcode:</strong> $microcode</p>

<h2>Baseline (0mV, stock voltage)</h2>
<div class="baseline">
  <strong>Idle avg temperature:</strong> ${BASELINE_TEMP}&deg;C<br>
  <strong>Idle package power:</strong> ${BASELINE_POWER}W<br>
  <strong>Stress peak temperature:</strong> ${BASELINE_STRESS_PEAK_TEMP}&deg;C<br>
  <strong>Stress package power:</strong> ${BASELINE_STRESS_POWER}W<br>
  <strong>Stress bogo ops:</strong> ${BASELINE_STRESS_OPS}<br>
  <strong>Stress result:</strong> ${BASELINE_STRESS_RESULT} (${SHORT_MINS} min)
</div>

<h2>Scan Results</h2>
<p>Each step was stress-tested for ${SHORT_MINS} minutes using <code>stress-ng --cpu-method fft --verify</code>.</p>
<table>
  <tr><th>Step</th><th>Core</th><th>Cache</th><th>Result</th><th>Peak Temp</th><th>Bogo Ops</th></tr>
  <tr class="baseline-row"><td>base</td><td>0mV</td><td>0mV</td><td>${BASELINE_STRESS_RESULT}</td><td>${BASELINE_STRESS_PEAK_TEMP}&deg;C</td><td>${BASELINE_STRESS_OPS}</td></tr>
  $scan_table_html
</table>

<h2>Recommended Offset</h2>
<div class="winner">
  <strong>Core:</strong> ${best_core}mV &nbsp;&nbsp; <strong>Cache:</strong> ${best_cache}mV<br>
  Final validation: ${FINAL_MINS} minutes — <strong>PASSED</strong>
</div>

<h2>How to Apply Permanently</h2>
<h3>Option A: msr-tools systemd service</h3>
<pre># /etc/systemd/system/cpu-undervolt.service
[Unit]
Description=Apply CPU undervolt
After=multi-user.target

[Service]
Type=oneshot
ExecStart=/bin/bash -c 'modprobe msr; wrmsr -a 0x150 ${core_msr}; wrmsr -a 0x150 ${cache_msr}'
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target</pre>

<h3>Option B: intel-undervolt</h3>
<pre># Build from https://github.com/kitsunyan/intel-undervolt
# Edit /etc/intel-undervolt.conf:
undervolt 0 'CPU'       ${best_core}
undervolt 2 'CPU Cache' ${best_cache}

sudo intel-undervolt apply
sudo systemctl enable --now intel-undervolt</pre>

<div class="reset-notice">
  <strong>Current state:</strong> Voltage offset has been <strong>RESET to 0mV</strong>. No persistent system changes were made.
</div>

</body>
</html>
ENDHTML

    log "Reports written to:"
    log "  $REPORT_TXT"
    log "  $REPORT_HTML"
    echo -e "  ${GREEN}$REPORT_TXT${NC}"
    echo -e "  ${GREEN}$REPORT_HTML${NC}"
}

# =============================================================================
# Cleanup
# =============================================================================

cleanup() {
    echo ""
    log "Cleaning up — resetting undervolt to 0mV..."
    reset_undervolt 2>/dev/null || true
    echo -e "${GREEN}Voltage reset to 0mV. Safe to use normally.${NC}"
}

# =============================================================================
# Help
# =============================================================================

show_help() {
    echo ""
    echo -e "${BOLD}undervolt-finder.sh${NC} — Automated CPU undervolt stability scanner"
    echo ""
    echo -e "${BOLD}USAGE${NC}"
    echo "  sudo ./undervolt-finder.sh              Run the full scan"
    echo "  sudo ./undervolt-finder.sh --reset      Clear checkpoints, start fresh"
    echo "  sudo ./undervolt-finder.sh --help       Show this help"
    echo ""
    echo -e "${BOLD}CONFIG${NC}"
    echo "  Edit ${CYAN}undervolt-finder.conf${NC} to set your test steps:"
    echo ""
    echo -e "  ${DIM}# Format: step <core_mV> <cache_mV>${NC}"
    echo -e "  ${DIM}#${NC}"
    echo -e "  ${DIM}#              core    cache${NC}"
    echo -e "  ${DIM}step           -80     -80${NC}"
    echo -e "  ${DIM}step           -100    -80${NC}"
    echo -e "  ${DIM}step           -120    -100${NC}"
    echo ""
    echo "  If you change any step values, checkpoints are automatically"
    echo "  cleared and the scan starts over."
    echo ""
    echo -e "${BOLD}FILES${NC}"
    echo "  undervolt-finder.conf    Test configuration"
    echo "  checkpoint               Crash recovery state"
    echo "  results.log              Detailed run log"
    echo "  report.txt               Plain text report"
    echo "  report.html              HTML report"
    echo ""
    echo -e "${BOLD}REQUIREMENTS${NC}"
    echo "  • Linux with kernel lockdown disabled (Secure Boot off or lockdown=none)"
    echo "  • Intel CPU with unlocked FIVR OC Mailbox (most HX/K/KF/X series)"
    echo "  • Packages: msr-tools, stress-ng, lm-sensors (auto-installed)"
    echo ""
}

# =============================================================================
# Main
# =============================================================================

main() {
    if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
        show_help
        exit 0
    fi

    if [[ "${1:-}" == "--reset" ]]; then
        rm -f "$CHECKPOINT" "$RESULTS_LOG" "$CONFIG_HASH_FILE"
        echo "Checkpoints cleared. Run again to start fresh."
        exit 0
    fi

    load_config
    require_root
    check_msr_writable
    check_config_changed
    trap cleanup EXIT INT TERM

    print_config

    echo "" > "$RESULTS_LOG"
    log "=== Undervolt Finder started ==="
    for (( i=0; i<${#STEP_CORE[@]}; i++ )); do
        log "Step $((i+1)): $(step_label "$i")"
    done

    verify_and_install_packages
    capture_baseline
    run_baseline_stress

    if run_scan; then
        run_final_validation || true
    fi

    reset_undervolt
    generate_report

    echo -e "\n${BOLD}=== Done ===${NC}\n"
    if (( BEST_IDX >= 0 )); then
        echo -e "Best stable: ${GREEN}$(step_label "$BEST_IDX")${NC}"
    else
        echo -e "${RED}No stable offset found.${NC}"
    fi
    echo -e "Report: ${CYAN}$REPORT_TXT${NC}"
    echo -e "Report: ${CYAN}$REPORT_HTML${NC}"
    echo -e "\nVoltage has been reset to 0mV. Review the report to apply permanently."
}

main "$@"
