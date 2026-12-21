#!/bin/bash
# This is the container's main process. It starts the desktop that Chrome runs
# on, and starts it again when part of it fails.
#
# The desktop is three services:
#   - Xtigervnc is the X display :1 and also the VNC server for it, on port
#     5901.
#   - An Openbox session manages the windows on that display and starts Chrome.
#   - websockify serves the noVNC web page on port 6901 and relays its traffic
#     to the VNC server. Port 6901 is the one a browser connects to.
#
# When any one of them exits, all three are stopped and started again, which
# is simpler than working out which of the others can keep running. The script
# ends only when the container is asked to stop. It is the main process, so
# the container would stop if it exited.
#
# Output goes to /tmp/start.log, where it can be read from a terminal in the
# container.

exec >>/tmp/start.log 2>&1

readonly DISPLAY_NUMBER=1
readonly VNC_PORT=5901
readonly NOVNC_PORT=6901
readonly CHROME_PROFILE="$HOME/.config/google-chrome"
# stop_services creates this file while it stops the desktop. The loop in
# openbox-autostart-chrome.sh starts no Chrome while the file exists.
readonly STOPPING_FLAG=/tmp/desktop-is-stopping

export DISPLAY=":$DISPLAY_NUMBER"
export XDG_SESSION_TYPE=x11

x_pid=""
session_pid=""
novnc_pid=""

log() {
    echo "$(date '+%Y-%m-%d %H:%M:%S') start.sh: $*"
}

# Waits $1 seconds without delaying a stop request. Bash runs a signal handler
# only after the foreground command has finished, so a plain "sleep 10" would
# delay shutdown by up to 10 seconds. A background sleep with "wait" is
# interrupted at once.
pause() {
    sleep "$1" &
    wait "$!"
}

# Removes the lock files that the X server and Chrome leave behind when they
# are killed. A leftover lock can block the next start. X refuses to start if
# the process ID in its lock belongs to a running process. Chrome refuses if
# the hostname in its lock differs from the container's, as it does when a
# new container starts with a profile that an earlier container left on the
# volume.
clear_stale_state() {
    rm -f "/tmp/.X${DISPLAY_NUMBER}-lock" "/tmp/.X11-unix/X${DISPLAY_NUMBER}"
    rm -f "$CHROME_PROFILE/SingletonLock" \
        "$CHROME_PROFILE/SingletonCookie" \
        "$CHROME_PROFILE/SingletonSocket"
}

start_services() {
    clear_stale_state
    rm -f "$STOPPING_FLAG"

    # The VNC server asks for no password, so it accepts connections only
    # from inside the container. From outside, only websockify on port 6901
    # can be reached, and Codespaces controls who may open that port.
    log "starting X and VNC server on display $DISPLAY, port $VNC_PORT"
    Xtigervnc "$DISPLAY" -localhost=1 -SecurityTypes None -rfbport "$VNC_PORT" \
        -geometry 1920x1080 -depth 24 -desktop "Google Chrome" &
    x_pid=$!

    local tries=0
    until [ -S "/tmp/.X11-unix/X${DISPLAY_NUMBER}" ] || [ "$tries" -ge 100 ]; do
        sleep 0.1
        tries=$((tries + 1))
    done

    # The session runs in a process group of its own (setsid). Chrome and the
    # loop that restarts it are started by the session and stay in that
    # group, which lets stop_services signal all of them together.
    log "starting Openbox session"
    setsid dbus-launch --exit-with-session openbox-session &
    session_pid=$!

    # Without --file-only, websockify answers a request for a folder with a
    # list of the files in it.
    log "starting noVNC proxy on port $NOVNC_PORT"
    websockify --file-only --web=/usr/share/novnc/ "$NOVNC_PORT" "127.0.0.1:$VNC_PORT" &
    novnc_pid=$!
}

session_alive() {
    [ -n "$session_pid" ] && kill -0 -- "-$session_pid" 2>/dev/null
}

any_service_alive() {
    session_alive ||
        { [ -n "$novnc_pid" ] && kill -0 "$novnc_pid" 2>/dev/null; } ||
        { [ -n "$x_pid" ] && kill -0 "$x_pid" 2>/dev/null; }
}

# Prints the name that the log uses for the service whose process ID is $1.
# An empty ID is matched first, because it would otherwise equal a process ID
# variable that is still empty.
service_name() {
    case "$1" in
    "") echo "unknown service" ;;
    "$x_pid") echo "X and VNC server" ;;
    "$session_pid") echo "Openbox session" ;;
    "$novnc_pid") echo "noVNC proxy" ;;
    *) echo "unknown service" ;;
    esac
}

# The session is signalled as a process group, so that Chrome and the other
# programs it started get the signal too. The X server and websockify are
# single processes.
signal_services() {
    [ -n "$session_pid" ] && kill "-$1" -- "-$session_pid" 2>/dev/null
    [ -n "$novnc_pid" ] && kill "-$1" "$novnc_pid" 2>/dev/null
    [ -n "$x_pid" ] && kill "-$1" "$x_pid" 2>/dev/null
}

# Prints the process ID of the running Chrome, and fails if Chrome is not
# running. Chrome keeps a symbolic link named SingletonLock in its profile
# that points at "<hostname>-<pid>". The /proc check guards against a
# leftover link whose process ID belongs to another program.
chrome_pid() {
    local lock pid
    lock=$(readlink "$CHROME_PROFILE/SingletonLock" 2>/dev/null) || return 1
    pid=${lock##*-}
    [ "$(cat "/proc/$pid/comm" 2>/dev/null)" = chrome ] && echo "$pid"
}

stop_services() {
    # Chrome is asked to quit first, while its display still exists. SIGINT is
    # the signal Chrome treats as a normal quit, so it records a clean exit.
    # If the display went away first, Chrome would record a crash and show
    # "Restore pages?" the next time it starts.
    #
    # Chrome gets up to 3 seconds and the services up to 2 more. That stays
    # inside the 10 seconds Docker allows by default before it kills the
    # container.
    #
    # The autostart loop starts Chrome again whenever Chrome exits. The flag
    # file tells the loop that this stop is on purpose. Without it, the loop
    # could start a new Chrome in the moment between the old one's exit and
    # the signal that ends the loop. That Chrome would be killed while it
    # starts, and it could record a crash.
    local pid tries=0
    : >"$STOPPING_FLAG"
    if pid=$(chrome_pid); then
        kill -INT "$pid" 2>/dev/null
        while kill -0 "$pid" 2>/dev/null && [ "$tries" -lt 30 ]; do
            sleep 0.1
            tries=$((tries + 1))
        done
    fi

    signal_services TERM
    tries=0
    while any_service_alive && [ "$tries" -lt 20 ]; do
        sleep 0.1
        tries=$((tries + 1))
    done

    signal_services KILL
    for pid in $x_pid $session_pid $novnc_pid; do
        wait "$pid" 2>/dev/null
    done
    x_pid=""
    session_pid=""
    novnc_pid=""
}

shut_down() {
    # A second stop signal is ignored. It would otherwise start this function
    # again while the first run is still stopping the services.
    trap '' TERM INT
    log "stop requested, shutting down"
    stop_services
    log "shutdown complete"
    exit 0
}

trap shut_down TERM INT

while true; do
    start_services
    started_at=$SECONDS

    # -p stores the process ID of the service that exited, so that the log can
    # name it.
    exited_pid=""
    wait -n -p exited_pid "$x_pid" "$session_pid" "$novnc_pid"
    exit_status=$?

    # The Openbox session ends as soon as the X server does, and bash can
    # report the session first. The log has to name the service whose exit
    # caused the restart, so when bash reports the session, the script gives
    # a dying X server a moment to end and names it if it has. bash keeps the
    # exit status of a child that has ended until wait asks for it.
    if [ -n "$exited_pid" ] && [ "$exited_pid" = "$session_pid" ]; then
        sleep 0.2
        if ! kill -0 "$x_pid" 2>/dev/null; then
            exited_pid=$x_pid
            wait "$x_pid"
            exit_status=$?
        fi
    fi

    log "the $(service_name "${exited_pid:-}") exited with status $exit_status, restarting all three"
    stop_services

    # A longer pause after a run of under 10 seconds keeps a service that
    # fails at startup from being restarted in a tight loop.
    if [ $((SECONDS - started_at)) -lt 10 ]; then
        pause 10
    else
        pause 1
    fi
done
