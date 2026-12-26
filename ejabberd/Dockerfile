# ejabberd plus our own modules (ejabberd/modules/*.erl), compiled into the
# image at build time. The base image is pinned by digest.
FROM ghcr.io/processone/ejabberd:26.04@sha256:68482e33ff11934e73ef2881cf455ccefc1e03b31203f3ab651f4b2b1152b4a8

USER root
COPY modules/*.erl /tmp/modules/
# Compile straight into ejabberd's own ebin, so the modules are on the code
# path like the built-in ones and the config can enable them from the start.
# (The release has no standalone erlc, so call the compiler through erl.)
RUN set -e; \
    LIB=$(ls -d /opt/ejabberd-*/lib); \
    EJ=$(ls -d $LIB/ejabberd-*); \
    ERL=$(ls /opt/ejabberd-*/erts-*/bin/erl); \
    BOOT=$(ls /opt/ejabberd-*/releases/*/start_clean.boot); \
    cd /tmp/modules; \
    ERL_LIBS=$LIB "$ERL" -noshell -boot "${BOOT%.boot}" -boot_var RELEASE_LIB "$LIB" \
      -pa $LIB/compiler-*/ebin -pa $LIB/syntax_tools-*/ebin \
      -eval "R = [compile:file(F, [report, warnings_as_errors, {i, \"$EJ/include\"}, {outdir, \"$EJ/ebin\"}]) || F <- filelib:wildcard(\"*.erl\")], \
             halt(case lists:all(fun(X) -> element(1, X) == ok end, R) of true -> 0; false -> 1 end)."; \
    ls "$EJ"/ebin/mod_strip_image_metadata.beam "$EJ"/ebin/mod_default_bookmarks.beam "$EJ"/ebin/mod_llm_channel.beam; \
    rm -rf /tmp/modules
COPY --chmod=755 start.sh /usr/local/bin/start.sh
USER ejabberd
ENTRYPOINT ["/usr/local/bin/start.sh"]
CMD []
