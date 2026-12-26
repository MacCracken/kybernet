# shellcheck shell=bash
# qemu/console.sh — boot a guest, type on its serial console, and say what a boot that
# does not end was waiting for. boot-test.sh and boot-test-aarch64.sh source it.
#
# ⚠ A LINE IS TYPED WHEN ITS READER IS READY, AND NOT AFTER A WAIT. The guest's output is
# read here as it is written, so a line goes out the moment its prompt is complete. Until
# 1.13.0 the aarch64 gate looked at its log once a second and typed 2 s after the password
# prompt, and the x86_64 gate typed 8 s into the boot: kybernet printed that prompt first,
# and then turned echo off and threw away what had been typed. A guest that stood still
# for longer than the wait lost the password, and its boot sat there until its ceiling.
# kybernet prints the prompt last now (_prompt_password), and typing at once is also what
# keeps it so: with the old order, 19 of 20 aarch64 boots lose the password and show it.

# How long a boot must stay up after CONSOLE_HALT_ON has been printed to count as halted.
CONSOLE_HALT_S="${CONSOLE_HALT_S:-5}"

# A boot that ran into its ceiling: which one, what it was waiting for, and where its log
# ends, all on the FAIL line, because CI shows that line where the log cannot be read.
# Every other end is judged by the properties the gate checks. $1 = timeout's exit status,
# $2 = the boot, $3 = the ceiling in seconds, $4 = its log, $5 = what it was waiting for,
# if known. Returns 1 when the ceiling was hit. On stderr, as some callers capture stdout.
boot_ended() {
    [ "$1" -eq 124 ] || return 0
    local end
    end=$(tail -n 8 "$4" | cat -v | sed 's/\^M//g' | grep -vE '^$|terminating on signal' || true)
    {
        echo "  FAIL: [$2] the boot did not end within ${3}s${5:+, $5}. Its log ends: ${end##*$'\n'}"
        sed 's/^/        | /' <<< "$end"
    } >&2
    return 1
}

# Copy the guest's output from fd 8 to its log on fd 9 until $1 has been printed.
# Returns 1 when the guest ended before that.
_console_until() {
    local LC_ALL=C
    local want="$1" part="" tail=""
    local last="${want: -1}"
    while IFS= read -r -d "$last" part <&8; do
        printf '%s%s' "$part" "$last" >&9
        tail+="${part}${last}"
        if [[ "$tail" == *"$want" ]]; then return 0; fi
        if [ "${#tail}" -gt "${#want}" ]; then tail="${tail: -${#want}}"; fi
    done
    printf '%s' "$part" >&9
    return 1
}

# console_boot LABEL LOG CEILING_S [STRING LINE]... -- QEMU...
#
# Runs QEMU, whose serial port must be its stdio, and types each LINE as soon as its
# STRING has been printed. With CONSOLE_HALT_ON set, a boot that prints that string is
# watched for CONSOLE_HALT_S more seconds and then stopped.
#
# Sets CONSOLE_SEEN, how many of the strings appeared, and CONSOLE_HALTED, 1 when the
# guest was still up at the end of that watch. Returns 1 when the ceiling was hit.
console_boot() {
    local label="$1" log="$2" ceiling="$3" pid rc=0 at=""
    local -a steps=()
    shift 3
    while [ "$1" != "--" ]; do
        steps+=("$1" "$2")
        shift 2
    done
    shift
    CONSOLE_SEEN=0
    CONSOLE_HALTED=0
    rm -f "$log" "$log.in" "$log.out"
    mkfifo "$log.in" "$log.out"
    timeout "$ceiling" "$@" < "$log.in" > "$log.out" 2>&1 &
    pid=$!
    # fd 7 stays open until the boot is over, so QEMU's stdin does not reach its end.
    exec 7> "$log.in" 8< "$log.out" 9> "$log"
    rm -f "$log.in" "$log.out"
    # A guest that ends just as a line goes out must fail its properties, not end this
    # shell. QEMU was started before this and does not inherit it.
    trap '' PIPE
    while [ "${#steps[@]}" -gt 0 ]; do
        at="waiting for '${steps[0]}'"
        _console_until "${steps[0]}" || break
        CONSOLE_SEEN=$((CONSOLE_SEEN + 1))
        printf '%s\n' "${steps[1]}" >&7 2> /dev/null || true
        at="after the line for '${steps[0]}' was typed"
        steps=("${steps[@]:2}")
    done
    if [ -n "${CONSOLE_HALT_ON:-}" ] && _console_until "$CONSOLE_HALT_ON"; then
        sleep "$CONSOLE_HALT_S"
        if kill -0 "$pid" 2> /dev/null; then
            CONSOLE_HALTED=1
            kill "$pid" 2> /dev/null || true
        fi
    fi
    cat <&8 >&9
    wait "$pid" 2> /dev/null || rc=$?
    exec 7>&- 8<&- 9>&-
    trap - PIPE
    boot_ended "$rc" "$label" "$ceiling" "$log" "$at"
}
