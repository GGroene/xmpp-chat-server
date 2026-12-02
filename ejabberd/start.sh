#!/bin/sh
# Container entrypoint: write the HTTP_BASE keyword (see ejabberd.yml), then
# start ejabberd the way the base image does.
set -eu
base="${HTTP_BASE:-http://localhost:5280}"
base="${base%/}"
case "$base" in
	http://* | https://*) ;;
	*) echo "HTTP_BASE must start with http:// or https://, got '$base'" >&2; exit 1 ;;
esac
case "$base" in
	*'"'* | *'\'* | *' '*) echo "HTTP_BASE contains quotes, backslashes or spaces" >&2; exit 1 ;;
esac
printf 'define_keyword:\n  HTTP_BASE: "%s"\n' "$base" >/opt/ejabberd/conf/http_base.yml
exec /sbin/tini -- ejabberdctl foreground
