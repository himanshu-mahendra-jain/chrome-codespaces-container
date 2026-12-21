# The Containerfile installs this file as /etc/xdg/openbox/autostart. Openbox
# runs that file with sh when the desktop session starts, so the file needs
# no "#!" line. The next line tells shellcheck which shell to check it for.
# shellcheck shell=sh
#
# The loop starts Chrome again whenever it exits. Closing the last tab makes
# Chrome exit, and without the loop that would leave an empty desktop.
#
# The loop runs in the background because Openbox's startup script waits for
# this file to finish before it runs its remaining steps. --no-first-run
# skips Chrome's first-run dialog. The pause keeps a Chrome that fails
# immediately from being restarted in a tight loop.

# Succeeds while a Chrome is running on the default profile. Chrome keeps a
# symbolic link named SingletonLock in that profile, which points at
# "<hostname>-<pid>".
chrome_is_running() {
    lock=$(readlink "$HOME/.config/google-chrome/SingletonLock" 2>/dev/null) ||
        return 1
    [ "$(cat "/proc/${lock##*-}/comm" 2>/dev/null)" = chrome ]
}

(
    while true; do
        # Chrome can be running without this loop having started it. When
        # Chrome restarts itself, for example from chrome://restart, the new
        # Chrome is not a child of this loop. Launching Chrome then only
        # opens a window in the running one and returns at once, so the loop
        # would add a window every time round. It waits for that Chrome to
        # exit before it launches its own.
        while chrome_is_running; do
            sleep 2
        done
        # start.sh creates this file before it stops Chrome and the rest of
        # the desktop, and removes it before it starts them again. A Chrome
        # started during a stop would be killed while it starts and could
        # record a crash, which brings up "Restore pages?" on its next start.
        [ -e /tmp/desktop-is-stopping ] && exit 0
        google-chrome-stable --no-first-run --start-maximized
        sleep 2
    done
) &
