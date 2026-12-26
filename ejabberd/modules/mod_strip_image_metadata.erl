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

%% A patch is {Offset, Bytes, CountsAsABlock}. Patches must not overlap. Never
%% pass a length taken from the file unchecked: the bytes are built in memory.
zeros(Pos, Len) -> {Pos, <<0:(8 * max(Len, 0))>>, true}.

%% No real image has this many metadata blocks. Past it, the rest of the file
%% is zeroed, so a crafted upload can't use up the server's memory and no
%% metadata gets through either.
-define(MAX_BLOCKS, 10000).

zero_rest(Data, Pos, Acc) -> [zeros(Pos, byte_size(Data) - Pos) | Acc].

%% JPEG ---------------------------------------------------------------

%% APP1 (Exif incl. GPS and a thumbnail, XMP), APP13 (Photoshop/IPTC), COM.
jpeg_metadata(16#E1) -> true;
jpeg_metadata(16#ED) -> true;
jpeg_metadata(16#FE) -> true;
jpeg_metadata(_) -> false.

%% The patch for one APP1 segment's payload: zeros, except that an EXIF
%% Orientation tag is kept.
jpeg_patch(Data, Pos, Len) ->
    Size = max(0, min(Len, byte_size(Data) - Pos)),
    case orientation_only(binary:part(Data, Pos, Size)) of
        none -> zeros(Pos, Size);
        Keep -> {Pos, <<Keep/binary, 0:(8 * (Size - byte_size(Keep)))>>, true}
    end.

%% Phones store portrait photos sideways, with an EXIF Orientation tag telling
%% viewers how to turn them. Given an APP1 payload with such a tag, returns a
%% 32-byte replacement holding only that tag; otherwise none.
orientation_only(<<"Exif", 0, 0, Tiff/binary>>) when byte_size(Tiff) >= 26 ->
    case Tiff of
        <<"MM", 42:16/big, Ifd:32/big, _/binary>> -> orientation_only(Tiff, Ifd, big);
        <<"II", 42:16/little, Ifd:32/little, _/binary>> -> orientation_only(Tiff, Ifd, little);
        _ -> none
    end;
orientation_only(_) ->
    none.

orientation_only(Tiff, Ifd, Endian) when Ifd + 2 =< byte_size(Tiff) ->
    find_orientation(Tiff, Ifd + 2, uint(Tiff, Ifd, 2, Endian), Endian);
orientation_only(_, _, _) ->
    none.

find_orientation(Tiff, Pos, Entries, Endian) when Entries > 0, Pos + 12 =< byte_size(Tiff) ->
    case uint(Tiff, Pos, 2, Endian) of
        16#0112 ->
            case {uint(Tiff, Pos + 2, 2, Endian), uint(Tiff, Pos + 4, 4, Endian),
                  uint(Tiff, Pos + 8, 2, Endian)} of
                {3, 1, Value} when Value >= 2, Value =< 8 -> % 1: upright
                    <<"Exif", 0, 0, "MM", 42:16, 8:32, 1:16,
                      16#0112:16, 3:16, 1:32, Value:16, 0:16, 0:32>>;
                _ -> none
            end;
        _ ->
            find_orientation(Tiff, Pos + 12, Entries - 1, Endian)
    end;
find_orientation(_, _, _, _) ->
    none.

uint(Bin, Pos, Len, Endian) ->
    binary:decode_unsigned(binary:part(Bin, Pos, Len), Endian).

%% Zeroes metadata segments, plus everything after the main image's EOI
%% (secondary MPF images, motion-photo videos, ...).
jpeg(Data) -> jpeg(Data, 2, []).

%% Every JPEG patch is one metadata block, so length(Acc) counts them.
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
                    IsMetadata = jpeg_metadata(Marker),
                    if
                        Len < 2 -> Acc;
                        IsMetadata, length(Acc) >= ?MAX_BLOCKS -> zero_rest(Data, Pos, Acc);
                        true ->
                            Acc1 = case IsMetadata of
                                       true when Marker == 16#E1 ->
                                           [jpeg_patch(Data, Pos + 4, Len - 2) | Acc];
                                       true ->
                                           Left = Size - (Pos + 4),
                                           [zeros(Pos + 4, min(Len - 2, Left)) | Acc];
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

%% Every PNG patch is one metadata block, so length(Acc) counts them.
png(Data, Pos, Acc) when Pos + 8 =< byte_size(Data) ->
    Size = byte_size(Data),
    <<_:Pos/binary, Len:32, Type:4/binary, _/binary>> = Data,
    End = Pos + 12 + Len, % first byte after the CRC
    IsMetadata = png_metadata(Type),
    if
        End > Size -> Acc;
        IsMetadata, length(Acc) >= ?MAX_BLOCKS -> zero_rest(Data, Pos, Acc);
        true ->
            Acc1 = case IsMetadata of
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
    case webp(Data, 12, RiffEnd, 0, []) of
        {full, Acc} -> Acc; % already zeroed to the end of the file
        {ok, Acc} when RiffEnd < byte_size(Data) -> zero_rest(Data, RiffEnd, Acc);
        {ok, Acc} -> Acc
    end.

webp(Data, Pos, RiffEnd, Count, Acc) when Pos + 8 =< RiffEnd ->
    <<_:Pos/binary, FourCC:4/binary, Len:32/little, _/binary>> = Data,
    Next = Pos + 8 + Len + (Len rem 2),
    case FourCC of
        <<"VP8X">> when Pos =:= 12, Len >= 1, Pos + 8 < byte_size(Data) ->
            %% Always the first chunk. Clear the EXIF and XMP flags.
            Flags = binary:at(Data, Pos + 8),
            Patch = {Pos + 8, <<(Flags band (bnot 16#0C))>>, false},
            webp(Data, Next, RiffEnd, Count, [Patch | Acc]);
        F when (F == <<"EXIF">> orelse F == <<"XMP ">>), Count >= ?MAX_BLOCKS ->
            {full, zero_rest(Data, Pos, Acc)};
        F when F == <<"EXIF">>; F == <<"XMP ">> ->
            %% Unknown chunk type: decoders skip it. The claimed length can be
            %% up to 4 GB, whatever the file's size. It can also run past
            %% RiffEnd, where webp/1 zeroes everything anyway.
            Zeros = zeros(Pos + 8, min(Len, RiffEnd - (Pos + 8))),
            webp(Data, Next, RiffEnd, Count + 1, [Zeros, {Pos, <<"SCRB">>, false} | Acc]);
        _ ->
            webp(Data, Next, RiffEnd, Count, Acc)
    end;
webp(_Data, _Pos, _RiffEnd, _Count, Acc) ->
    {ok, Acc}.
