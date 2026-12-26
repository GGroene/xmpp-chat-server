#!/bin/sh
# Container entrypoint: write the HTTP_BASE and LLM_API_URL keywords (see
# ejabberd.yml), then start ejabberd the way the base image does.
set -eu
base="${HTTP_BASE:-http://localhost:5280}"
base="${base%/}"
llm="${LLM_API_URL:-http://host.docker.internal:9931/v1}"
# check_url <variable name> <value>
check_url() {
	case "$2" in
		http://* | https://*) ;;
		*) echo "$1 must start with http:// or https://, got '$2'" >&2; exit 1 ;;
	esac
	case "$2" in
		*'"'* | *'\'* | *' '*) echo "$1 contains quotes, backslashes or spaces" >&2; exit 1 ;;
	esac
}
check_url HTTP_BASE "$base"
check_url LLM_API_URL "$llm"
printf 'define_keyword:\n  HTTP_BASE: "%s"\n  LLM_API_URL: "%s"\n' "$base" "$llm" >/opt/ejabberd/conf/http_base.yml
exec /sbin/tini -- ejabberdctl foreground
