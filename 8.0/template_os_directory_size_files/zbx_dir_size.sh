#!/bin/sh
#
# zbx_dir_size.sh DIR - disk usage in bytes of DIR and each of its immediate
# subdirectories ("<bytes><TAB><path>" per line, DIR last).
#
# Companion script for the Zabbix template "Directory size by Zabbix agent".
# Runs as root via sudo, so subdirectories owned by other users (e.g. container
# volumes) are counted. Takes exactly one argument: an absolute path to a directory.

set -eu
export LC_ALL=C
export PATH=/usr/sbin:/usr/bin:/sbin:/bin

[ $# -eq 1 ] || { echo "usage: $0 DIR" >&2; exit 2; }
case $1 in
    /*) ;;
    *) echo "not an absolute path: $1" >&2; exit 2 ;;
esac
dir=$(realpath -e -- "$1") || exit 2
[ -d "$dir" ] || { echo "not a directory: $1" >&2; exit 2; }

exec du -B1 --max-depth=1 -- "$dir"
