#!/bin/sh
# launchd starts this waiter at reservation or login. Only the app may claim a ticket and record.
set -eu
start=$1
end=$2
ticket=$3
app=$4
while [ -f "$ticket" ]; do
    now=$(/bin/date +%s)
    [ "$now" -lt "$end" ] || exit 0
    if [ "$now" -ge "$start" ]; then
        /usr/bin/open -g "$app" && exit 0
        /bin/sleep 2
    else
        delay=$((start - now))
        [ "$delay" -le 15 ] || delay=15
        /bin/sleep "$delay"
    fi
done
