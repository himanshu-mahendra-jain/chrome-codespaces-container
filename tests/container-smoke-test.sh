#!/usr/bin/env bash
# Checks a running Chrome dev container from the host.
#
# Usage: tests/container-smoke-test.sh <container-id>
#
# Set DOCKER to change the docker command, for example DOCKER="sudo docker".
# Set DEVCONTAINER to change the command of the dev container CLI, which is
# "npx --yes @devcontainers/cli" when the variable is not set.
# Exits 0 when every check passes, 1 otherwise.
#
# The checks stop and start the container, kill its services and reinstall
# Chrome in it, and the last ones kill it and build a new container on the
# same volume. Don't run this against a container you are using. The new
# container is left running.
#
# Each run needs a volume that no run has used before. The last checks kill
# Chrome, and Chrome keeps the record of that in its profile until someone
# answers "Restore pages?". The check for a clean exit fails on such a
# profile.

set -u

container="${1:?usage: $0 <container-id>}"
read -r -a docker_cmd <<<"${DOCKER:-docker}"
read -r -a devcontainer_cmd <<<"${DEVCONTAINER:-npx --yes @devcontainers/cli}"
failures=0

readonly CHROME_PROFILE=/home/chromer/.config/google-chrome
readonly CHROME_PREFERENCES="$CHROME_PROFILE/Default/Preferences"
# The rebuild checks write this file before the rebuild and read it after.
readonly REBUILD_MARKER=/home/chromer/.container-smoke-test-rebuild-marker
readonly X_SERVER="Xtigervnc "
readonly WINDOW_MANAGER="/usr/bin/openbox "
readonly NOVNC_PROXY="/usr/bin/python3 /usr/bin/websockify "
readonly AUTOSTART_LOOP="sh /etc/xdg/openbox/autostart"

in_container() {
    "${docker_cmd[@]}" exec "$container" "$@"
}

# check <name> <command...>: run the command and record the result. A failed
# check also prints the last lines the command wrote, to show why it failed,
# and check then returns 1.
check() {
    local name="$1" output
    shift
    if output="$("$@" 2>&1)"; then
        echo "ok    $name"
    else
        echo "FAIL  $name"
        [ -n "$output" ] && tail -n 15 <<<"$output" | sed 's/^/      /'
        failures=$((failures + 1))
        return 1
    fi
}

# wait_for <seconds> <command...>: run the command once a second until it
# succeeds, and fail if it still has not when the seconds are up. The
# services need a few seconds to start, so a single try would be too early.
wait_for() {
    local deadline=$((SECONDS + $1))
    shift
    until "$@" >/dev/null 2>&1; do
        [ "$SECONDS" -ge "$deadline" ] && return 1
        sleep 1
    done
}

# Prints the IDs of processes whose command line starts with $1.
pids_of() {
    # The single quotes are intended: the shell in the container has to expand
    # the variables, and this script must pass them on untouched.
    # shellcheck disable=SC2016
    in_container sh -c '
        for dir in /proc/[0-9]*; do
            args=$(tr "\0" " " <"$dir/cmdline" 2>/dev/null) || continue
            case "$args" in
            "$1"*) echo "${dir#/proc/}" ;;
            esac
        done' sh "$1"
}

# Prints the process ID of each Chrome browser process, one per line. Chrome
# also runs helper processes from the same program, such as renderers. Each
# helper has a --type= argument and the browser process has none.
#
# Processes are matched by their program file, because a Chrome command line
# can start with either the launcher's path or the program's.
chrome_browser_pids() {
    # The single quotes are intended, as in pids_of.
    # shellcheck disable=SC2016
    in_container sh -c '
        for dir in /proc/[0-9]*; do
            [ "$(readlink "$dir/exe" 2>/dev/null)" = /opt/google/chrome/chrome ] ||
                continue
            args=$(tr "\0" " " <"$dir/cmdline" 2>/dev/null) || continue
            case "$args" in
            *--type=*) ;;
            *) echo "${dir#/proc/}" ;;
            esac
        done'
}

novnc_serves() {
    in_container curl -fsS -o /dev/null "http://$1:6901/vnc.html"
}

novnc_index_redirects() {
    in_container curl -fsS http://127.0.0.1:6901/ |
        grep -q 'url=vnc.html?autoconnect=1'
}

# websockify can answer a request for a folder with a list of the files in
# it, and start.sh turns that off. /app/ is a folder of the noVNC client.
novnc_lists_no_folder() {
    [ "$(in_container curl -s -o /dev/null -w '%{http_code}' \
        http://127.0.0.1:6901/app/)" = 404 ]
}

# A VNC server opens every connection with the text "RFB".
vnc_answers_on() {
    in_container timeout 5 bash -c \
        "exec 3<>/dev/tcp/$1/5901 && head -c 3 <&3 | grep -q RFB"
}

chrome_is_running() {
    [ -n "$(chrome_browser_pids)" ]
}

desktop_is_up() {
    novnc_serves 127.0.0.1 && vnc_answers_on 127.0.0.1 && chrome_is_running
}

start_log_names_each_service() {
    local service
    for service in "X and VNC server" "Openbox session" "noVNC proxy"; do
        in_container grep -q "starting $service" /tmp/start.log || return 1
    done
}

# Prints the address that other machines would use to reach the container.
container_address() {
    in_container hostname -i | cut -d' ' -f1
}

vnc_refuses_network_connections() {
    local address
    address="$(container_address)"
    [ -n "$address" ] && ! vnc_answers_on "$address"
}

novnc_answers_network_connections() {
    local address
    address="$(container_address)"
    [ -n "$address" ] && novnc_serves "$address"
}

chrome_reports_version() {
    in_container google-chrome-stable --version | grep -q 'Google Chrome [0-9]'
}

# Chrome reads its policies from the managed and recommended directories under
# /etc/opt/chrome/policies. Each directory must have a file, every file must
# parse, and no policy may be set in both. The check runs as chromer, the
# user Chrome runs as, so it also fails when Chrome cannot read the files.
policy_files_are_split_cleanly() {
    in_container python3 -c '
import glob, json

def policy_names(level):
    files = glob.glob(f"/etc/opt/chrome/policies/{level}/*.json")
    assert files, f"no {level} policy file"
    return {name for file in files for name in json.load(open(file))}

both = policy_names("managed") & policy_names("recommended")
assert not both, f"set at both levels: {both}"
'
}

font_matches() {
    in_container fc-match "$1" family | grep -qi "$2"
}

# Openbox fills the Applications submenu of its right-click menu with what
# obamenu prints. Chrome's package installs two menu entry files, and the
# Containerfile diverts one of them so that the submenu shows Chrome once.
openbox_menu_lists_chrome_once() {
    local entries
    entries="$(in_container obamenu | grep -c 'label="Google Chrome"')"
    if [ "$entries" != 1 ]; then
        echo "obamenu lists Chrome $entries times"
        return 1
    fi
}

# start.sh exits with 0 once it has stopped the services. Any other exit code
# means the stop went wrong: 137, for example, is what Docker reports when it
# kills a container that is still running 10 seconds after the stop request.
container_stops_cleanly() {
    local started=$SECONDS exit_code
    "${docker_cmd[@]}" stop --time 10 "$container" || return 1
    exit_code="$("${docker_cmd[@]}" inspect -f '{{.State.ExitCode}}' "$container")"
    if [ $((SECONDS - started)) -ge 10 ] || [ "$exit_code" != 0 ]; then
        echo "the stop took $((SECONDS - started)) seconds and the exit code is $exit_code"
        return 1
    fi
}

# Chrome records how it last exited in its Preferences file: "Normal" when it
# quit properly, "Crashed" when it did not. After "Crashed" it shows "Restore
# pages?" on the next start. The file is read with "docker cp" because the
# container is stopped when this check runs.
chrome_recorded_clean_exit() {
    "${docker_cmd[@]}" cp "$container:$CHROME_PREFERENCES" - |
        tar -xO | grep -q '"exit_type":"Normal"'
}

container_starts_again() {
    "${docker_cmd[@]}" start "$container" && wait_for 60 desktop_is_up
}

container_is_running() {
    [ "$("${docker_cmd[@]}" inspect -f '{{.State.Running}}' "$container")" = true ]
}

# Succeeds once a Chrome browser process exists whose ID is not $1.
chrome_has_pid_other_than() {
    local pid
    pid="$(chrome_browser_pids | head -n 1)"
    [ -n "$pid" ] && [ "$pid" != "$1" ]
}

chrome_reopens_after_kill() {
    local old_pid
    old_pid="$(chrome_browser_pids | head -n 1)"
    [ -n "$old_pid" ] || return 1
    in_container kill "$old_pid"
    wait_for 15 chrome_has_pid_other_than "$old_pid"
}

# Prints how many windows Openbox manages.
window_count() {
    in_container env DISPLAY=:1 obxprop --root |
        sed -n 's/^_NET_CLIENT_LIST(WINDOW) = //p' | tr ',' '\n' | grep -c '[0-9]'
}

# Chrome can be running without the autostart loop having started it, for
# example after it restarts itself from chrome://restart. Launching Chrome
# then only opens a window in the running one and returns, so a loop that
# kept launching would add a window every 2 seconds. The loop has to wait for
# that Chrome to exit.
#
# The loop is paused while its own Chrome is replaced by one started from
# here, so that the order of events does not depend on timing. The check
# passes if the number of windows stays the same for 7 seconds after the loop
# continues, and if the loop starts Chrome again once the other one has ended.
autostart_loop_waits_for_other_chrome() {
    local loop_pid old_pid other_pid windows
    loop_pid="$(pids_of "$AUTOSTART_LOOP" | head -n 1)"
    old_pid="$(chrome_browser_pids | head -n 1)"
    [ -n "$loop_pid" ] && [ -n "$old_pid" ] || return 1

    in_container kill -STOP "$loop_pid"
    in_container timeout 10 sh -c \
        "kill $old_pid; while [ -d /proc/$old_pid ]; do sleep 0.1; done"
    "${docker_cmd[@]}" exec -d "$container" \
        env DISPLAY=:1 google-chrome-stable --no-first-run
    wait_for 15 chrome_is_running
    # The new Chrome needs a moment to open its windows before they are counted.
    sleep 5
    other_pid="$(chrome_browser_pids | head -n 1)"
    windows="$(window_count)"
    in_container kill -CONT "$loop_pid"
    [ -n "$other_pid" ] || return 1
    # With no window counted, the comparison below would pass on 0 = 0 and
    # prove nothing.
    if [ "$windows" -lt 1 ]; then
        echo "the Chrome started by the test opened no window"
        return 1
    fi

    sleep 7
    if [ "$(window_count)" != "$windows" ]; then
        echo "the number of windows went from $windows to $(window_count)"
        return 1
    fi
    in_container kill "$other_pid"
    wait_for 20 chrome_has_pid_other_than "$other_pid"
}

chrome_and_autostart_loop_are_gone() {
    [ -z "$(chrome_browser_pids)" ] && [ -z "$(pids_of "$AUTOSTART_LOOP")" ]
}

# start.sh creates /tmp/desktop-is-stopping before it stops Chrome, so that
# the autostart loop does not start a new Chrome during the stop. The check
# creates the file itself and ends Chrome, and the loop must end without
# starting another one. start.sh removes the file when it starts the
# services, so killing the X server afterwards must bring Chrome back.
autostart_loop_starts_no_chrome_during_a_stop() {
    local old_pid
    old_pid="$(chrome_browser_pids | head -n 1)"
    [ -n "$old_pid" ] || return 1
    in_container touch /tmp/desktop-is-stopping
    in_container kill "$old_pid"
    if ! wait_for 20 chrome_and_autostart_loop_are_gone; then
        echo "Chrome or the autostart loop still runs while the desktop is stopping"
        return 1
    fi
    desktop_recovers_after_kill_of "$X_SERVER" "X and VNC server"
}

# Succeeds once the desktop is up on an X server whose ID is not $1. A new
# process ID shows that start.sh restarted the X server.
desktop_is_up_on_new_x_server() {
    local pid
    pid="$(pids_of "$X_SERVER" | head -n 1)"
    [ -n "$pid" ] && [ "$pid" != "$1" ] && desktop_is_up
}

# Prints how many times start.sh has logged that the service it calls $1
# exited, and fails when the log cannot be read. grep prints 0 and exits with
# 1 when no line matches, which is a valid count. A higher exit status means
# that grep or "docker exec" failed.
logged_exits_of() {
    local count status
    count="$(in_container grep -c "the $1 exited with status" /tmp/start.log)"
    status=$?
    if [ "$status" -gt 1 ]; then
        return 1
    fi
    case "$count" in
    "" | *[!0-9]*) return 1 ;;
    esac
    echo "$count"
}

# Kills the processes whose command line starts with $1, the way a crash
# would, and waits for start.sh to bring the whole desktop back. $2 is the
# name start.sh uses for that service, and its log must say that this service
# is the one that exited.
desktop_recovers_after_kill_of() {
    local victims old_x_pid exits_before exits_after
    victims="$(pids_of "$1")"
    old_x_pid="$(pids_of "$X_SERVER" | head -n 1)"
    [ -n "$victims" ] && [ -n "$old_x_pid" ] || return 1
    if ! exits_before="$(logged_exits_of "$2")"; then
        echo "/tmp/start.log could not be read before the kill"
        return 1
    fi
    # $victims is unquoted on purpose: each process ID has to be its own
    # argument.
    # shellcheck disable=SC2086
    in_container kill -KILL $victims
    if ! wait_for 30 desktop_is_up_on_new_x_server "$old_x_pid" ||
        ! container_is_running; then
        return 1
    fi
    if ! exits_after="$(logged_exits_of "$2")"; then
        echo "/tmp/start.log could not be read after the kill"
        return 1
    fi
    if [ "$exits_after" -le "$exits_before" ]; then
        echo "/tmp/start.log does not say that the $2 exited"
        return 1
    fi
}

one_chrome_and_one_autostart_loop() {
    [ "$(chrome_browser_pids | wc -l)" -eq 1 ] &&
        [ "$(pids_of "$AUTOSTART_LOOP" | wc -l)" -eq 1 ]
}

# Chrome runs one browser process per profile. A second launch hands its URL
# to the running Chrome and exits, so the set of browser processes must be
# the same before and after.
second_launch_joins_running_chrome() {
    local before
    before="$(chrome_browser_pids)"
    [ -n "$before" ] || return 1
    in_container env DISPLAY=:1 timeout 15 google-chrome-stable about:blank ||
        return 1
    sleep 6
    [ "$(chrome_browser_pids)" = "$before" ]
}

# The Containerfile replaces Chrome's launcher with a wrapper that adds
# --no-sandbox. Reinstalling the package rewrites the launcher the way an
# update does, and the wrapper must still be in place afterwards.
chrome_wrapper_survives_reinstall() {
    "${docker_cmd[@]}" exec -u root -e DEBIAN_FRONTEND=noninteractive \
        "$container" sh -c '
            apt-get update -qq &&
            apt-get install -y -qq --reinstall google-chrome-stable' &&
        in_container grep -q -- --no-sandbox /usr/bin/google-chrome-stable
}

# Succeeds while a Chrome in this container has the profile open. Chrome
# keeps a symbolic link named SingletonLock in its profile, which points at
# "<hostname>-<pid>" of the Chrome that opened the profile.
chrome_has_the_profile_open() {
    # The single quotes are intended, as in pids_of.
    # shellcheck disable=SC2016
    in_container sh -c '
        lock=$(readlink "$1/SingletonLock") || exit 1
        [ "${lock%-*}" = "$(hostname)" ] &&
            [ "$(cat "/proc/${lock##*-}/comm" 2>/dev/null)" = chrome ]' \
        sh "$CHROME_PROFILE"
}

# Prints the folder that the dev container CLI started the container from.
# The CLI stores the folder in a label of the container, and prints nothing
# for a container that something else started.
dev_container_folder() {
    "${docker_cmd[@]}" inspect \
        -f '{{index .Config.Labels "devcontainer.local_folder"}}' "$container"
}

# Prints the ID of the running container that the dev container CLI started
# from the folder $1.
dev_container_of_folder() {
    "${docker_cmd[@]}" ps --quiet --no-trunc \
        --filter "label=devcontainer.local_folder=$1"
}

# A rebuild makes a new container on the volume that /home/chromer is on.
# When the old container was killed, Chrome could not remove its lock, so the
# lock stays in the profile and names the old container's hostname. Chrome
# refuses to open a profile with a lock from another host, and start.sh
# removes the lock for that reason.
#
# This kills the container $1, which the dev container CLI started from the
# folder $2, and lets the CLI build a new one in its place. Before the kill
# it writes the container's ID to a file in the home directory, which shows
# afterwards whether the new container has the same volume.
container_is_killed_and_rebuilt() {
    if [ -z "$2" ]; then
        echo "the dev container CLI did not start this container, so it cannot rebuild it"
        return 1
    fi
    if ! wait_for 15 chrome_has_the_profile_open; then
        echo "Chrome has not opened the profile, so a kill would leave no lock in it"
        return 1
    fi
    # The single quotes are intended, as in pids_of.
    # shellcheck disable=SC2016
    in_container sh -c 'echo "$1" >"$2"' sh "$1" "$REBUILD_MARKER" || return 1
    "${docker_cmd[@]}" kill "$1" || return 1
    "${devcontainer_cmd[@]}" up --workspace-folder "$2" --remove-existing-container
}

# Without --remove-existing-container the CLI starts the killed container
# again. Its hostname is the one in Chrome's lock, so Chrome would open the
# profile whether or not start.sh removed the lock, and the checks after this
# one would prove nothing.
rebuilt_container_is_not() {
    [ -n "$container" ] && [ "$container" != "$1" ]
}

# Waits for Chrome to open the profile in the new container. When it does
# not, the lock and the hostname are printed: a lock that names another host
# is the one that the killed container left, and Chrome refuses a profile
# with such a lock.
chrome_opens_the_profile_after_the_rebuild() {
    if ! wait_for 30 chrome_has_the_profile_open; then
        echo "the lock in Chrome's profile points at: $(in_container readlink "$CHROME_PROFILE/SingletonLock" 2>&1)"
        echo "the new container's hostname is: $(in_container hostname 2>&1)"
        return 1
    fi
}

# The file must contain the ID of the container $1, which the rebuild check
# wrote into it. A file with other content is one that an earlier run left.
home_directory_survived_the_rebuild_of() {
    local written
    written="$(in_container cat "$REBUILD_MARKER")" || return 1
    in_container rm -f "$REBUILD_MARKER"
    [ "$written" = "$1" ]
}

echo "== services"
check "noVNC serves vnc.html on port 6901" wait_for 30 novnc_serves 127.0.0.1
check "VNC answers on 127.0.0.1:5901" wait_for 30 vnc_answers_on 127.0.0.1
check "port 6901 opens the noVNC client by itself" novnc_index_redirects
check "noVNC does not list the files in a folder" novnc_lists_no_folder
check "Chrome starts without any manual step" wait_for 30 chrome_is_running
check "/tmp/start.log names each service start" start_log_names_each_service

echo "== network exposure"
check "VNC refuses connections from outside the container" \
    vnc_refuses_network_connections
check "noVNC answers on the container's network address" \
    novnc_answers_network_connections

echo "== image contents"
check "google-chrome-stable reports a version" chrome_reports_version
check "Chrome policy files parse and no policy is set at both levels" \
    policy_files_are_split_cleanly
check "a Japanese font is installed" font_matches :lang=ja CJK
check "a colour emoji font is installed" font_matches emoji emoji
check "the Openbox menu lists Chrome once" openbox_menu_lists_chrome_once

echo "== stop and start"
check "the container stops within 10 seconds with exit code 0" \
    container_stops_cleanly
check "Chrome recorded a clean exit" chrome_recorded_clean_exit
check "the container starts again and the desktop comes back" \
    container_starts_again

echo "== recovery"
check "Chrome reopens after it is closed" chrome_reopens_after_kill
check "the autostart loop waits for a Chrome it did not start" \
    autostart_loop_waits_for_other_chrome
check "the autostart loop starts no Chrome while the desktop is stopping" \
    autostart_loop_starts_no_chrome_during_a_stop
check "the desktop recovers after the X server is killed" \
    desktop_recovers_after_kill_of "$X_SERVER" "X and VNC server"
check "one Chrome and one autostart loop are left afterwards" \
    wait_for 15 one_chrome_and_one_autostart_loop
check "the desktop recovers after the noVNC proxy is killed" \
    desktop_recovers_after_kill_of "$NOVNC_PROXY" "noVNC proxy"
check "the desktop recovers after the window manager is killed" \
    desktop_recovers_after_kill_of "$WINDOW_MANAGER" "Openbox session"
check "a second Chrome launch joins the running Chrome" \
    second_launch_joins_running_chrome

echo "== package upgrade"
check "Chrome keeps its --no-sandbox wrapper after a reinstall" \
    chrome_wrapper_survives_reinstall
check "the Openbox menu still lists Chrome once after the reinstall" \
    openbox_menu_lists_chrome_once

echo "== rebuild"
# The full ID is taken from Docker, because the argument can be a short ID or
# a name, and the new container's ID is compared with it.
old_container="$("${docker_cmd[@]}" inspect -f '{{.Id}}' "$container")"
folder="$(dev_container_folder)"
# The other checks look at the new container, so they run only when the
# rebuild has made one.
if check "the container is killed and the dev container CLI builds a new one" \
    container_is_killed_and_rebuilt "$old_container" "$folder"; then
    # check runs its command in a subshell, which cannot change $container,
    # so the container that the folder has after the rebuild is looked up
    # here.
    container="$(dev_container_of_folder "$folder")"
    check "the new container is not the killed one" \
        rebuilt_container_is_not "$old_container"
    check "Chrome opens the profile that the killed container left locked" \
        chrome_opens_the_profile_after_the_rebuild
    check "the desktop comes up in the new container" \
        wait_for 60 desktop_is_up
    check "a file in the home directory survived the rebuild" \
        home_directory_survived_the_rebuild_of "$old_container"
fi

if [ "$failures" -gt 0 ]; then
    echo "$failures check(s) failed"
    exit 1
fi
echo "all checks passed"
