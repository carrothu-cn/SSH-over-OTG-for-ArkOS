#!/bin/bash
# SSH over OTG for (d)ArkOS
#
# SSH/SFTP into the device over the USB cable you charge it with. The script builds a
# USB network gadget, puts a DHCP server on it and makes sure sshd is up.
#
# Features:
# - USB RNDIS gadget, ECM when the kernel has no RNDIS
# - Device address 192.168.7.1, DHCP pool 192.168.7.100-200
# - No gateway and no DNS are announced, so the host keeps its own internet access
# - sshd running, reachable as ark@192.168.7.1 (default password: ark)
# - Gamepad control via gptokeyb
#
# Usage:
# Place this script in /opt/system/Tools or /roms/ports and run it on the device.
# The gadget, DHCP and sshd keep running after the script exits.
# Run it again while it is up to stop it, or call it with "stop":
#   ./"SSH over OTG for ArkOS.sh" stop
# A run that builds the setup starts a new log; anything else appends to that one.
# The log stays at /tmp/ssh_over_otg.log after the script exits.
#
# Based on work by AlternativeRoom4499
# https://www.reddit.com/r/R36S/comments/1kzwn5d/ssh_over_otg_on_arkos_installed_r36sc/
# Modified by: carrothu-cn
# Version: 1.1

# Top-level failures end the run. The stages are called as "if ! stage", where bash
# suspends errexit for the whole body, so they check their own steps instead.
set -euo pipefail

# Constants: paths, addresses and the numbers shared between functions
readonly SCRIPT_NAME=$(basename "$0")
readonly BACKTITLE="SSH over OTG for (d)ArkOS"
readonly DIALOG_TITLE="SSH over OTG for (d)ArkOS"
readonly CURR_TTY="/dev/tty1"
readonly GADGET_DIR="/sys/kernel/config/usb_gadget/ssh"
readonly DEVICE_IP="192.168.7.1"
readonly DHCP_START="192.168.7.100"
readonly DHCP_END="192.168.7.200"
readonly DHCP_SUBNET="255.255.255.0"
readonly DHCP_CONF="/tmp/usb_dhcp.conf"
readonly DHCP_PID="/tmp/usb_dhcp.pid"
readonly DHCP_LEASE="/tmp/usb_dhcp.leases"  # Keep leases off the SD card (dnsmasq defaults to /var/lib/misc)
readonly LOCK_FILE="/tmp/ssh_over_otg.lock"  # Serialises concurrent runs
readonly LOG_FILE="/tmp/ssh_over_otg.log"  # Describes the run that built the setup; later runs append a line
readonly GPT_BIN="/opt/inttools/gptokeyb"
readonly GPT_KEYS="/opt/inttools/keys.gptk"

SERVICE_UP=0  # 1 = services are running; on exit we keep them alive instead of tearing down
STOP_REQUESTED=0  # 1 = the user asked to stop, so the tear-down is not a failure
IFACE="usb0"  # Network interface name; the kernel decides it, see detect_iface()

# pkill/pgrep -f match against an extended regex, and the script name contains
# characters like "(", so the pattern has to be escaped before use.
readonly SCRIPT_PATTERN=$(printf '%s' "$SCRIPT_NAME" | sed 's/[][\\.^$*+?(){}|]/\\&/g')

# Fixed UTF-8 locale: the boxes are drawn with line characters
export LANG=C.UTF-8
export LC_ALL=C.UTF-8
export TERM=linux
unset FBTERM

# Every line goes to the log file, the only record that outlives the dialog: the closing
# boxes print it, and the console prints its [ERROR] lines when a stage fails.
add_run_log() {
    printf '%s\n' "$1" >> "$LOG_FILE" 2>/dev/null || true
}

# Take over the console: clear whatever the frontend left on screen
init_terminal() {
    printf "\033c\e[?25l" > "$CURR_TTY" 2>/dev/null || true  # Clear screen, hide cursor
    # A font that fits the small screen; a missing file just means keep the default
    setfont /usr/share/consolefonts/Lat7-Terminus16.psf.gz 2>/dev/null || true
    printf "\033cSSH over OTG for (d)ArkOS loading, please wait...\n" > "$CURR_TTY" 2>/dev/null || true
    sleep 1  # Long enough to read the line above
}

# Text box with one OK button. Never fails: a missing dialog must not abort the run.
# The text has to carry real newlines, so the callers build it with printf '%s\n'.
safe_msgbox() {
    local text="${1:-Done.}"
    local height="${2:-6}"
    local width="${3:-40}"

    if command -v dialog >/dev/null 2>&1; then
        # Both stdout and stdin must be the console TTY, otherwise dialog cannot read keys
        dialog --backtitle "$BACKTITLE" --title "$DIALOG_TITLE" --msgbox "$text" "$height" "$width" \
            > "$CURR_TTY" < "$CURR_TTY" || true
    else
        # No dialog available - dump the text directly instead of failing silently
        printf "\033c%s\n" "$text" > "$CURR_TTY" 2>/dev/null || true
    fi
}

# Yes/No box: 0 = Yes, 1 = No. A missing dialog also answers No, which is the safe side.
# Sized from the question alone, never from the log appended after it: dialog shows
# height - 4 text rows, so +4 fits the question exactly and leaves the first log row
# below the fold. The rest stays reachable - yesno binds the arrow keys and PgUp/PgDn
# and shows a percentage while text is out of view.
dialog_confirm() {
    local text="${1:-Continue?}"
    local question lines longest height width

    command -v dialog >/dev/null 2>&1 || return 1
    # The log block starts at a blank line followed by "[path]"; cut the text there
    question=${text%%$'\n\n['*}
    lines=$(printf '%s\n' "$question" | wc -l)
    longest=$(printf '%s\n' "$question" | awk 'length > m { m = length } END { print m + 0 }')
    height=$((lines + 4))  # borders and the button row; every question row fits
    width=$((longest + 8))  # leave room for a long line plus the borders
    [ "$height" -lt 10 ] && height=10
    [ "$width" -lt 50 ] && width=50

    dialog --backtitle "$BACKTITLE" --title "$DIALOG_TITLE" --defaultno --yesno "$text" "$height" "$width" \
        > "$CURR_TTY" < "$CURR_TTY" || return 1
    return 0
}

# The two lines every dialog repeats: how to connect, and with which password
conn_info() {
    printf '  ark@%s\n  (default password: ark)' "$DEVICE_IP"
}

# Dialog text followed by the whole log, under its own path; both closing dialogs end
# with it. No tail limit: the box does not grow with the text, so the log can be
# complete and still be read by scrolling.
with_log() {
    printf '%s\n\n[%s]\n%s' "$1" "$LOG_FILE" "$(cat "$LOG_FILE" 2>/dev/null || true)"
}

# Both closing dialogs ask the same thing and lead to the same two outcomes: Yes tears
# the setup down, No leaves it as it is. Default is No (--defaultno): the point of a run
# is to end up connected, so a stray button press must not undo the setup.
apply_exit_choice() {
    if dialog_confirm "$1"; then
        SERVICE_UP=0      # on_exit tears everything down
        STOP_REQUESTED=1  # and that is not a failure
    else
        SERVICE_UP=1      # on_exit leaves the setup alone
    fi
}

# The kernel names the interface, not us: if another gadget already holds usb0 this
# becomes usb1 and every hardcoded "usb0" would fail. Read the real name from configfs.
# Before the gadget is bound the attribute reads "(unnamed net_device)", so the value
# is only usable once it looks like an interface name.
detect_iface() {
    local f name
    for f in "$GADGET_DIR/functions/rndis.usb0/ifname" "$GADGET_DIR/functions/ecm.usb0/ifname"; do
        [ -r "$f" ] || continue
        name=$(cat "$f" 2>/dev/null || true)
        case "$name" in
            ""|*[!A-Za-z0-9_.-]*) continue ;;  # placeholder or empty, keep looking
        esac
        [ "${#name}" -le 15 ] || continue  # IFNAMSIZ limit
        IFACE="$name"
        return 0
    done
    return 0  # Keep the previous value when no usable name is available yet
}

# True when a previous run already left a working setup behind
gadget_is_up() {
    # Content, not size: an unbound UDC still holds a single newline, so -s is always true
    [ -n "$(cat "$GADGET_DIR/UDC" 2>/dev/null || true)" ] || return 1
    ip link show "$IFACE" >/dev/null 2>&1 || return 1
    pgrep -f "dnsmasq.*usb_dhcp" >/dev/null 2>&1 || return 1
    return 0
}

# Stop any gptokeyb instance started for this script
stop_gptokeyb() {
    pkill -f "gptokeyb -1 ${SCRIPT_PATTERN}" 2>/dev/null || true
    return 0
}

# Every failure inside the gadget tree ends the same way: log the reason, leave the
# directory (rmdir cannot remove a directory that is someone's cwd, cleanup included),
# and end the stage.
gadget_fail() {
    add_run_log "[ERROR] $1"
    cd /
    return 1
}

# configfs writes have to be checked by hand. The stage functions are called as
# "if ! stage", and bash switches errexit off for the whole body of a function used in a
# condition, so an unchecked failing write is ignored and a half-built gadget goes on to
# be reported as ready. The worst case is a missing idVendor: the interface still appears
# on this side, the host just has no driver for the device.
set_attr() {
    printf '%s\n' "$2" > "$1" 2>/dev/null || gadget_fail "Could not write $1"
}

# mkdir in the gadget tree counts as a write: it is what creates the attribute
make_dir() {
    mkdir -p "$1" 2>/dev/null || gadget_fail "Could not create $1"
}

# Build the USB network gadget and bind it to the UDC
configure_usb_gadget() {
    # These are independent candidates, a missing one must not abort the whole setup
    for mod in libcomposite usb_f_rndis usb_f_ecm; do
        modprobe "$mod" 2>/dev/null || add_run_log "[WARNING] modprobe $mod failed (builtin or not available)"
    done

    # The UDC is the controller the gadget binds to; one is plenty
    local udc_device=""
    if [ -d /sys/class/udc ]; then
        udc_device=$(ls -1 /sys/class/udc 2>/dev/null | head -n 1 || true)
    fi
    if [ -z "$udc_device" ]; then
        udc_device="ff300000.usb"  # RK3326 (R36S / RGB30 and friends) fallback
        add_run_log "[WARNING] No UDC in /sys/class/udc, falling back to $udc_device"
    else
        add_run_log "[INFO] Found UDC: $udc_device"
    fi

    # A previous run may have left a half-built gadget behind
    cleanup_usb_gadget

    mkdir -p "$GADGET_DIR" || { gadget_fail "Could not create $GADGET_DIR"; return 1; }
    # Everything below writes to plain attribute names, so the cwd has to be the gadget
    cd "$GADGET_DIR" || { gadget_fail "Could not enter $GADGET_DIR"; return 1; }

    # Linux foundation vendor ID, plus a product ID of our own
    set_attr idVendor 0x1d6b || return 1
    set_attr idProduct 0x0104 || return 1

    # The strings the host shows when it enumerates the device
    make_dir strings/0x409 || return 1
    # Fixed serial: a new one makes the host re-enumerate the device on every run
    set_attr strings/0x409/serialnumber "ARKOS0001" || return 1
    set_attr strings/0x409/manufacturer "(d)ArkOS Team" || return 1
    set_attr strings/0x409/product "Gaming Console" || return 1

    # One configuration, 500mA is the USB 2.0 ceiling
    make_dir configs/c.1/strings/0x409 || return 1
    set_attr configs/c.1/strings/0x409/configuration "SSH over OTG for (d)ArkOS" || return 1
    set_attr configs/c.1/MaxPower 500 || return 1

    # RNDIS covers Windows and Linux, ECM is the fallback for kernels without RNDIS
    if mkdir -p functions/rndis.usb0 2>/dev/null; then
        ln -sf functions/rndis.usb0 configs/c.1/ || { gadget_fail "Could not link the rndis function"; return 1; }
        add_run_log "[INFO] Using RNDIS network function"
    elif mkdir -p functions/ecm.usb0 2>/dev/null; then
        ln -sf functions/ecm.usb0 configs/c.1/ || { gadget_fail "Could not link the ecm function"; return 1; }
        add_run_log "[INFO] Using ECM network function"
    else
        gadget_fail "Could not create the USB network function"
        return 1
    fi

    # Binding the UDC is what makes the host see the device at all
    echo "$udc_device" > UDC 2>/dev/null || { gadget_fail "Could not bind UDC $udc_device"; return 1; }

    # Wait for the interface. Its name only becomes readable once the netdevice
    # exists, so detection has to happen inside the loop, not before the bind.
    local retry=0
    while :; do
        detect_iface
        if ip link show "$IFACE" >/dev/null 2>&1; then
            break
        fi
        retry=$((retry + 1))  # Not ((retry++)): that returns the old value, so the first pass reads as an error
        if [ "$retry" -ge 15 ]; then
            gadget_fail "network interface did not appear after 15 attempts (last probed: $IFACE)"
            return 1
        fi
        # The first couple of probes always fail while the netdevice is being created,
        # and 15 warnings would push the real error out of the failure box
        if [ "$retry" -ge 3 ]; then
            add_run_log "[WARNING] $IFACE not ready (try $retry/15)"
        fi
        sleep 1
    done
    add_run_log "[INFO] Network interface: $IFACE"

    cd /  # Never keep the gadget dir as working directory
    return 0
}

# Unbind the gadget and remove its configfs tree
cleanup_usb_gadget() {
    if [ -d "$GADGET_DIR" ]; then
        echo "" > "$GADGET_DIR/UDC" 2>/dev/null || true  # Unbind: the host stops seeing the device
        rm -f "$GADGET_DIR/configs/c.1/rndis.usb0" "$GADGET_DIR/configs/c.1/ecm.usb0" 2>/dev/null || true
        # rmdir only accepts empty directories, so remove them bottom-up
        rmdir "$GADGET_DIR/configs/c.1/strings/0x409" 2>/dev/null || true
        rmdir "$GADGET_DIR/configs/c.1/strings" 2>/dev/null || true
        rmdir "$GADGET_DIR/configs/c.1" 2>/dev/null || true
        rmdir "$GADGET_DIR/configs" 2>/dev/null || true
        rmdir "$GADGET_DIR/functions/rndis.usb0" 2>/dev/null || true
        rmdir "$GADGET_DIR/functions/ecm.usb0" 2>/dev/null || true
        rmdir "$GADGET_DIR/functions" 2>/dev/null || true
        rmdir "$GADGET_DIR/strings/0x409" 2>/dev/null || true
        rmdir "$GADGET_DIR/strings" 2>/dev/null || true
        cd / 2>/dev/null || true  # A directory that is someone's cwd cannot be removed
        rmdir "$GADGET_DIR" 2>/dev/null || true
    fi
    return 0
}

# Put the device address on the interface
configure_network() {
    ip link show "$IFACE" >/dev/null 2>&1 || { add_run_log "[ERROR] $IFACE does not exist"; return 1; }

    # ip is the modern tool, ifconfig is only there for very old images
    if command -v ip >/dev/null 2>&1; then
        ip addr flush dev "$IFACE" 2>/dev/null || true  # A leftover address would fight the new one
        # /24 has to match DHCP_SUBNET, it is what hands the host its on-link route
        ip addr add "$DEVICE_IP/24" dev "$IFACE" 2>/dev/null || { add_run_log "[ERROR] Could not assign $DEVICE_IP to $IFACE"; return 1; }
        ip link set "$IFACE" up 2>/dev/null || { add_run_log "[ERROR] Could not bring $IFACE up"; return 1; }
        add_run_log "[INFO] $IFACE up with $DEVICE_IP/24"
    elif command -v ifconfig >/dev/null 2>&1; then
        ifconfig "$IFACE" "$DEVICE_IP" netmask "$DHCP_SUBNET" up 2>/dev/null || { add_run_log "[ERROR] Could not configure $IFACE with ifconfig"; return 1; }
        add_run_log "[INFO] $IFACE configured with ifconfig"
    else
        add_run_log "[ERROR] No ip or ifconfig found"
        return 1
    fi
    return 0
}

# Hand out leases on the gadget interface. dnsmasq runs without DNS (port=0)
start_dhcp_service() {
    command -v dnsmasq >/dev/null 2>&1 || { add_run_log "[ERROR] dnsmasq not found"; return 1; }
    stop_dhcp_service  # Never let two servers share the pool

    # The lease must carry no default route and no DNS server, or Windows sends all its
    # internet traffic into a cable with no uplink and goes offline. Leaving the options
    # out is not enough: dnsmasq fills in defaults of its own and announces ITSELF, and
    # the obvious 0.0.0.0 is read as "this machine", which is 192.168.7.1 again. A bare
    # option with no data is the documented way to switch a default off. The netmask
    # alone still gives the host its on-link route to 192.168.7.0/24, all SSH needs.
    cat > "$DHCP_CONF" << EOF
port=0
interface=$IFACE
dhcp-authoritative
dhcp-range=$DHCP_START,$DHCP_END,12h
dhcp-option=option:router
dhcp-option=option:dns-server
dhcp-leasefile=$DHCP_LEASE
EOF

    # dnsmasq daemonizes on its own, so its exit status is the real startup result.
    # Startup errors are printed before it forks, so stderr is worth capturing.
    local err
    if ! err=$(dnsmasq --conf-file="$DHCP_CONF" --pid-file="$DHCP_PID" 2>&1); then
        add_run_log "[ERROR] dnsmasq failed to start: ${err:-no output}"
        return 1
    fi

    # Verify the daemon from the pid file it wrote
    local retry=0
    while [ "$retry" -lt 5 ]; do
        if [ -s "$DHCP_PID" ] && kill -0 "$(cat "$DHCP_PID")" 2>/dev/null; then
            add_run_log "[INFO] DHCP started (PID: $(cat "$DHCP_PID"))"
            return 0
        fi
        retry=$((retry + 1))
        sleep 1
    done

    add_run_log "[ERROR] dnsmasq did not stay up"
    return 1
}

# Kill the dnsmasq this script started, and its temporary files with it
stop_dhcp_service() {
    pkill -f "dnsmasq.*usb_dhcp" 2>/dev/null || true  # The pattern only matches our own instance
    rm -f "$DHCP_CONF" "$DHCP_PID" "$DHCP_LEASE" 2>/dev/null || true
    return 0
}

# Get an sshd listening, whatever init system the image happens to use
start_ssh_service() {
    local ssh_running=false

    # Already listening: leave it alone, a second sshd on :22 would fail anyway
    if pgrep -x sshd >/dev/null 2>&1; then
        ssh_running=true
        add_run_log "[INFO] sshd already running"
    else
        for svc in ssh sshd; do
            systemctl is-active --quiet "$svc" 2>/dev/null && { ssh_running=true; add_run_log "[INFO] $svc active"; break; }
        done
    fi

    # Try the usual init systems, in order
    if [ "$ssh_running" = false ]; then
        for cmd in "systemctl start ssh" "systemctl start sshd" "service ssh start" "service sshd start"; do
            if eval "$cmd" >/dev/null 2>&1; then
                ssh_running=true  # Mark as started, otherwise we would spawn a second sshd below
                add_run_log "[INFO] SSH started via: $cmd"
                break  # First one that works, the rest would only start a second daemon
            fi
        done
    fi

    # Last resort: start it ourselves. sshd daemonizes, so no -D here.
    if [ "$ssh_running" = false ] && [ -x /usr/sbin/sshd ]; then
        mkdir -p /run/sshd 2>/dev/null || true  # Debian sshd refuses to start without its privsep dir
        local err
        if err=$(/usr/sbin/sshd 2>&1); then
            ssh_running=true
            add_run_log "[INFO] SSH started via /usr/sbin/sshd"
        else
            add_run_log "[ERROR] Could not start SSH daemon: ${err:-no output}"
        fi
    fi

    if [ "$ssh_running" = false ]; then
        add_run_log "[ERROR] No way to start SSH"
        return 1
    fi

    # service and systemctl can both report success while nothing is listening
    sleep 2
    pgrep -x sshd >/dev/null || systemctl is-active --quiet ssh 2>/dev/null || systemctl is-active --quiet sshd 2>/dev/null \
        || { add_run_log "[ERROR] SSH is not running"; return 1; }
    add_run_log "[INFO] SSH confirmed running"
    return 0
}

# Map the pad to dialog keys, when gptokeyb is installed
setup_gamepad_support() {
    if [ ! -x "$GPT_BIN" ]; then
        add_run_log "[WARNING] Gamepad support disabled: $GPT_BIN not found"
        return 0
    fi

    # gptokeyb needs write access to uinput to inject the key presses
    if [ -e /dev/uinput ]; then
        chmod 666 /dev/uinput 2>/dev/null || add_run_log "[WARNING] Could not change /dev/uinput permissions"
    else
        add_run_log "[WARNING] /dev/uinput missing, gamepad hotkeys may not work"
    fi

    export SDL_GAMECONTROLLERCONFIG_FILE="/opt/inttools/gamecontrollerdb.txt"
    stop_gptokeyb  # One instance per script, never two
    # SCRIPT_NAME contains spaces - it must stay quoted or the argument gets split
    "$GPT_BIN" -1 "$SCRIPT_NAME" -c "$GPT_KEYS" >/dev/null 2>&1 &
    add_run_log "[INFO] gamepad mapping started"
    return 0
}

# Main flow: already-running check, staged setup, one closing question
main() {
    init_terminal

    # Only a run that rebuilds the setup opens a new log. One that finds everything up
    # changes nothing, so it keeps the log of the run that built it - that is the one
    # worth reading, and nothing truncates it afterwards, so it survives a stop.
    detect_iface  # A running gadget may own an interface other than usb0
    local already=0
    if gadget_is_up; then
        already=1
    else
        printf 'SSH over OTG for (d)ArkOS - %s\n' "$(date '+%F %T')" > "$LOG_FILE" 2>/dev/null || true
    fi

    # After the truncation above, so its warnings land in this run's log
    setup_gamepad_support

    # Rebuilding a live gadget makes the host re-enumerate the device and drops any
    # session, so the only thing offered here is stopping the existing setup.
    if [ "$already" -eq 1 ]; then
        add_run_log "[INFO] $(date '+%F %T') re-run, setup already on $IFACE"
        local ask
        ask=$(printf '%s\n' \
            'SSH over OTG is already running.' \
            '' \
            "$(conn_info)" \
            '' \
            'Stop it and disconnect?' \
            '' \
            '  Yes - unbind the gadget and stop DHCP' \
            '  No  - keep it running, so you can stay connected')
        ask=$(with_log "$ask")
        apply_exit_choice "$ask"
        return 0
    fi

    # Stop at the first failed stage instead of reporting a working setup
    if ! configure_usb_gadget; then
        add_run_log "[ERROR] USB gadget configuration failed"
    elif ! configure_network; then
        add_run_log "[ERROR] Network configuration failed"
    elif ! start_dhcp_service; then
        add_run_log "[ERROR] DHCP service start failed"
    elif ! start_ssh_service; then
        add_run_log "[ERROR] SSH service start failed"
    else
        SERVICE_UP=1
    fi

    if [ "$SERVICE_UP" -eq 1 ]; then
        local text
        text=$(printf '%s\n' \
            'SSH over OTG is ready.' \
            '' \
            "$(conn_info)" \
            '' \
            'If the network is not configured automatically:' \
            '  IP 192.168.7.2 / mask 255.255.255.0' \
            '' \
            'Exit and shut the network down?' \
            '' \
            '  Yes - unbind the gadget and stop DHCP' \
            '  No  - keep it running, so you can stay connected')
        text=$(with_log "$text")
        apply_exit_choice "$text"
    else
        # Failure: the log is all the evidence there is. Its tail goes in the box with the
        # path below it, and the height is computed so nothing needs scrolling to be read.
        local brief text lines
        brief=$(tail -n 10 "$LOG_FILE" 2>/dev/null || true)
        text=$(printf 'SSH over OTG setup FAILED:\n\n%s\n\nFull log: %s' "${brief:-no details}" "$LOG_FILE")
        lines=$(printf '%s\n' "$text" | wc -l)
        safe_msgbox "$text" $((lines + 6)) 70
    fi
    return 0
}

# Exit path: a working setup is left alone, anything else is torn down
on_exit() {
    stop_gptokeyb
    printf "\e[?25h" > "$CURR_TTY" 2>/dev/null || true  # Always restore the cursor

    if [ "$SERVICE_UP" -eq 1 ]; then
        printf "\033c" > "$CURR_TTY" 2>/dev/null || true  # Clean screen, the setup stays up
        return 0
    fi

    # A tear-down is either what the user just asked for, or the cleanup after a failure
    stop_dhcp_service
    cleanup_usb_gadget

    if [ "$STOP_REQUESTED" -eq 1 ]; then
        # Asked for and done: no box to dismiss, the run is simply over
        printf "\033c" > "$CURR_TTY" 2>/dev/null || true
        return 0
    fi

    # The box is gone once dismissed, so the console is the only place the reason is
    # still readable after the run
    local errs
    errs=$(grep '\[ERROR\]' "$LOG_FILE" 2>/dev/null | tail -n 3 || true)
    printf '\nSetup did not complete.\n%s\nFull log: %s\n' "$errs" "$LOG_FILE" > "$CURR_TTY" 2>/dev/null || true
    return 0
}

# A signal means the user gave up: leave nothing half-built behind
on_interrupt() {
    SERVICE_UP=0
    add_run_log "[INFO] Interrupted, tearing down"
    exit 130
}

# configfs, dnsmasq and the system sshd all need root
if [ "$(id -u)" -ne 0 ]; then
    if command -v sudo >/dev/null 2>&1; then
        exec sudo "$(readlink -f "$0")" "$@"  # Re-execute with absolute path as root
    fi
    printf "This script must be run as root.\n" >&2
    exit 1
fi

# Serialise runs: a second instance would tear down the gadget the first one just built,
# forcing the host to re-enumerate and killing any live session
if command -v flock >/dev/null 2>&1 && : >> "$LOCK_FILE" 2>/dev/null; then
    exec 9>>"$LOCK_FILE"
    if ! flock -n 9; then
        printf "Another instance is already running.\n" >&2
        exit 1
    fi
fi

# Usage: <script> [stop] - "stop" shuts an existing setup down without opening a UI
# Runs before the traps are installed, otherwise on_exit would clear the screen again
if [ "${1:-}" = "stop" ]; then
    stop_dhcp_service
    cleanup_usb_gadget
    # The log of the run that built the setup gets one last line; stop never erases it
    add_run_log "[INFO] $(date '+%F %T') stop requested, services torn down"
    printf "SSH over OTG stopped.\n"
    exit 0
fi

# Set signal handling: signals tear down, a normal exit keeps the services alive
trap on_exit EXIT
trap on_interrupt INT TERM HUP

main
