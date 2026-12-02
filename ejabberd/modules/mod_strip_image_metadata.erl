%%% mod_strip_image_metadata: remove metadata (EXIF, GPS location, XMP,
%%% comments) from uploaded JPEG, PNG and WebP images.
%%%
%%% mod_http_upload has no "upload finished" hook, so this module is the HTTP
%%% handler for /upload instead: it passes every request on to mod_http_upload
%%% and, when a PUT has been stored, cleans the file before the response goes
%%% back to the uploader. Nobody else knows the file's URL until the uploader
%%% gets that response and posts the link, so nobody can download it first.
%%%
%%% Metadata is overwritten with zeros in place, and metadata containers are
%%% turned into blocks every decoder ignores, so the file keeps its size (a
%%% port of the Prosody version; ejabberd would also accept shorter files).
%%% Files are detected by their content, not the type the client claimed.
%%% Other files (GIF, HEIC, video, ...) are left unchanged, and end-to-end
%%% encrypted uploads can't be read by the server at all.
%%%
%%% Config: in the listener, route /upload here instead of to mod_http_upload,
%%% and enable both modules:
%%%
%%%   request_handlers:
%%%     /upload: mod_strip_image_metadata
%%%   modules:
%%%     mod_http_upload: {...}
%%%     mod_strip_image_metadata: {}

-module(mod_strip_image_metadata).
-behaviour(gen_mod).

-export([start/2, stop/1, reload/3, depends/2, mod_options/1, mod_doc/0]).
-export([process/2, scrub_file/1]).

-include("logger.hrl").
-include("ejabberd_http.hrl").

start(_Host, _Opts) -> ok.
stop(_Host) -> ok.
reload(_Host, _NewOpts, _OldOpts) -> ok.
depends(_Host, _Opts) -> [{mod_http_upload, hard}].
mod_options(_Host) -> [].
mod_doc() -> #{desc => ["Strip metadata from uploaded JPEG, PNG and WebP images."]}.

%%--------------------------------------------------------------------
%% HTTP handler
%%--------------------------------------------------------------------

process(LocalPath, #request{method = 'PUT'} = Request) ->
    case mod_http_upload:process(LocalPath, Request) of
        {201, _, _} = Response ->
            scrub_upload(LocalPath),
            Response;
        Response ->
            Response
    end;
process(LocalPath, Request) ->
    mod_http_upload:process(LocalPath, Request).

%% mod_http_upload stores <docroot>/<user dir>/<random dir>/<file name>, and
%% LocalPath is exactly those last three parts.
scrub_upload([_UserDir, _RandDir, _FileName] = LocalPath) ->
    [ServerHost | _] = ejabberd_option:hosts(),
    DocRoot0 = mod_http_upload_opt:docroot(ServerHost),
    DocRoot = mod_http_upload:expand_host(mod_http_upload:expand_home(DocRoot0), ServerHost),
    File = filename:join([DocRoot | LocalPath]),
    try scrub_file(File) of
        {0, _} -> ok;
        {Count, Format} ->
            ?INFO_MSG("Stripped ~B metadata block(s) from a ~ts upload", [Count, Format])
    catch Class:Reason ->
        ?WARNING_MSG("Could not strip metadata from upload: ~p:~p", [Class, Reason])
    end;
scrub_upload(_) ->
    ok.

%%--------------------------------------------------------------------
%% Scrubbing
%%--------------------------------------------------------------------

%% Returns {NumberOfBlocksRemoved, Format}.
scrub_file(File) ->
    {ok, Data} = file:read_file(File),
    {Format, Patches} =
        case Data of
            <<16#FF, 16#D8, 16#FF, _/binary>> -> {<<"JPEG">>, jpeg(Data)};
            <<16#89, "PNG\r\n", 16#1A, $\n, _/binary>> -> {<<"PNG">>, png(Data)};
            <<"RIFF", _:4/binary, "WEBP", _:4/binary, _/binary>> -> {<<"WebP">>, webp(Data)};
            _ -> {none, []}
        end,
    Size = byte_size(Data),
    %% Never write past the end: that would make the file longer.
    Writes = [{Pos, binary:part(Bin, 0, min(byte_size(Bin), Size - Pos))}
              || {Pos, Bin, _Counted} <- Patches, Pos < Size],
    case Writes of
        [] -> ok;
        _ ->
            {ok, Fd} = file:open(File, [read, write, raw, binary]),
            try ok = file:pwrite(Fd, Writes) after file:close(Fd) end
    end,
    {length([C || {_, _, C} <- Patches, C]), Format}.

%% A patch is {Offset, Bytes, CountsAsABlock}.
zeros(Pos, Len) -> {Pos, <<0:(8 * max(Len, 0))>>, true}.

%% JPEG ---------------------------------------------------------------

%% APP1 (Exif incl. GPS and a thumbnail, XMP), APP13 (Photoshop/IPTC), COM.
jpeg_metadata(16#E1) -> true;
jpeg_metadata(16#ED) -> true;
jpeg_metadata(16#FE) -> true;
jpeg_metadata(_) -> false.

%% Zeroes metadata segments, plus everything after the main image's EOI
%% (secondary MPF images, motion-photo videos, ...).
jpeg(Data) -> jpeg(Data, 2, []).

jpeg(Data, Pos, Acc) when Pos + 2 =< byte_size(Data) ->
    Size = byte_size(Data),
    case binary:at(Data, Pos) of
        16#FF ->
            case binary:at(Data, Pos + 1) of
                16#FF -> jpeg(Data, Pos + 1, Acc); % fill byte
                16#D9 -> [zeros(Pos + 2, Size - Pos - 2) | Acc]; % EOI
                M when M == 16#01; M >= 16#D0, M =< 16#D7 ->
                    jpeg(Data, Pos + 2, Acc); % markers without a length
                _ when Pos + 4 > Size -> Acc;
                Marker ->
                    <<_:Pos/binary, _:16, Len:16, _/binary>> = Data,
                    if
                        Len < 2 -> Acc;
                        true ->
                            Acc1 = case jpeg_metadata(Marker) of
                                       true -> [zeros(Pos + 4, Len - 2) | Acc];
                                       false -> Acc
                                   end,
                            Next = Pos + 2 + Len,
                            case Marker of
                                16#DA ->
                                    %% Start of scan: skip entropy-coded data up
                                    %% to the next real marker.
                                    case next_marker(Data, Next) of
                                        nomatch -> Acc1;
                                        N -> jpeg(Data, N, Acc1)
                                    end;
                                _ ->
                                    jpeg(Data, Next, Acc1)
                            end
                    end
            end;
        _ ->
            Acc % not where a marker should be
    end;
jpeg(_Data, _Pos, Acc) ->
    Acc.

%% Next FF followed by anything but 00 (stuffing) or RSTn.
next_marker(Data, From) when From < byte_size(Data) ->
    case binary:match(Data, <<16#FF>>, [{scope, {From, byte_size(Data) - From}}]) of
        nomatch -> nomatch;
        {P, 1} when P + 1 < byte_size(Data) ->
            case binary:at(Data, P + 1) of
                0 -> next_marker(Data, P + 1);
                B when B >= 16#D0, B =< 16#D7 -> next_marker(Data, P + 1);
                _ -> P
            end;
        _ -> nomatch
    end;
next_marker(_, _) ->
    nomatch.

%% PNG ----------------------------------------------------------------

png_metadata(T) -> lists:member(T, [<<"tEXt">>, <<"zTXt">>, <<"iTXt">>, <<"eXIf">>, <<"tIME">>]).

png(Data) -> png(Data, 8, []).

png(Data, Pos, Acc) when Pos + 8 =< byte_size(Data) ->
    Size = byte_size(Data),
    <<_:Pos/binary, Len:32, Type:4/binary, _/binary>> = Data,
    End = Pos + 12 + Len, % first byte after the CRC
    if
        End > Size -> Acc;
        true ->
            Acc1 = case png_metadata(Type) of
                       true ->
                           %% Replacement type: ancillary, private, safe to
                           %% copy, so decoders skip it.
                           Body = <<"scRb", 0:(8 * Len)>>,
                           [{Pos + 4, <<Body/binary, (erlang:crc32(Body)):32>>, true} | Acc];
                       false -> Acc
                   end,
            case Type of
                <<"IEND">> when End < Size -> [zeros(End, Size - End) | Acc1];
                <<"IEND">> -> Acc1;
                _ -> png(Data, End, Acc1)
            end
    end;
png(_Data, _Pos, Acc) ->
    Acc.

%% WebP ---------------------------------------------------------------

webp(Data) ->
    <<_:4/binary, RiffLen:32/little, _/binary>> = Data,
    RiffEnd = min(byte_size(Data), 8 + RiffLen),
    Acc = webp(Data, 12, RiffEnd, []),
    case RiffEnd < byte_size(Data) of
        true -> [zeros(RiffEnd, byte_size(Data) - RiffEnd) | Acc];
        false -> Acc
    end.

webp(Data, Pos, RiffEnd, Acc) when Pos + 8 =< RiffEnd ->
    <<_:Pos/binary, FourCC:4/binary, Len:32/little, _/binary>> = Data,
    Acc1 = case FourCC of
               <<"VP8X">> when Len >= 1, Pos + 8 < byte_size(Data) ->
                   %% Clear the EXIF and XMP flags.
                   Flags = binary:at(Data, Pos + 8),
                   [{Pos + 8, <<(Flags band (bnot 16#0C))>>, false} | Acc];
               F when F == <<"EXIF">>; F == <<"XMP ">> ->
                   %% Unknown chunk type: decoders skip it.
                   [zeros(Pos + 8, Len), {Pos, <<"SCRB">>, false} | Acc];
               _ -> Acc
           end,
    webp(Data, Pos + 8 + Len + (Len rem 2), RiffEnd, Acc1);
webp(_Data, _Pos, _RiffEnd, Acc) ->
    Acc.
