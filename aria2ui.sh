#!/bin/sh
# First run on an empty /conf volume: seed the default config
if [ ! -f /conf/aria2.conf ]; then
    echo "No /conf/aria2.conf found, installing default."
    cp /etc/aria2/aria2.conf.default /conf/aria2.conf
fi
[ -f /conf/aria2.session ] || touch /conf/aria2.session

darkhttpd /AriaNG/ --port 18800 &
# exec so SIGTERM reaches aria2, which saves its session on shutdown
exec aria2c --conf-path=/conf/aria2.conf
