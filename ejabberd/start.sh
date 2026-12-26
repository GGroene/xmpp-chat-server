#!/bin/sh
# Container entrypoint: write the HTTP_BASE and LLM_API_URL keywords and the
# LLM_SYSTEM_PROMPT macro (see ejabberd.yml), then start ejabberd the way the
# base image does.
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
# The system prompt for #llm, from a file that git ignores.
prompt="You are a helpful assistant in a group chat. Keep your answers short and to the point."
prompt_file=/opt/ejabberd/prompts/llm.txt
if [ -r "$prompt_file" ]; then
	prompt="$(tr -d '\r' <"$prompt_file")"
elif [ -e "$prompt_file" ]; then
	echo "can't read $prompt_file, using the default system prompt" >&2
fi
{
	printf 'define_keyword:\n  HTTP_BASE: "%s"\n  LLM_API_URL: "%s"\n' "$base" "$llm"
	# A YAML block, so that the prompt needs no escaping: just indent it.
	# And a macro, because ejabberd garbles a keyword's "&" and "\".
	printf 'define_macro:\n  LLM_SYSTEM_PROMPT: |2-\n'
	printf '%s\n' "$prompt" | sed 's/^/    /'
} >/opt/ejabberd/conf/http_base.yml
exec /sbin/tini -- ejabberdctl foreground
