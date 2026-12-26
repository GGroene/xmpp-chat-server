-- mod_strip_image_metadata: remove metadata (EXIF, GPS location, XMP,
-- comments) from uploaded JPEG, PNG and WebP images.
--
-- Load on the http_file_share component. mod_http_file_share has no
-- "upload finished" event, but it moves each finished upload into place with
-- os.rename(); this module wraps os.rename for that module only (through its
-- module environment) and cleans the file just before it goes live.
--
-- Downloads take their Content-Length from the size recorded at upload, so
-- files are never shortened: metadata is overwritten with zeros in place, and
-- metadata containers are turned into blocks every decoder ignores. Files are
-- detected by their content, not the type the client claimed. Other files
-- (GIF, HEIC, video, ...) are left unchanged, and end-to-end encrypted
-- uploads can't be read by the server at all.
--
-- Lengths inside a file are never trusted: nothing is written past its end.

local modulemanager = require "prosody.core.modulemanager";

-- No real image has this many metadata blocks. Past it, the rest of the file
-- is zeroed, so a crafted upload can't keep the server busy and no metadata
-- gets through either.
local MAX_BLOCKS = 10000;

-- Overwrite length bytes at offset with zeros.
local function zero(f, offset, length)
	if length <= 0 then return end
	local block = string.rep("\0", math.min(length, 65536));
	f:seek("set", offset);
	while length > 0 do
		local n = math.min(length, #block);
		f:write(n == #block and block or block:sub(1, n));
		length = length - n;
	end
end

-- JPEG ----------------------------------------------------------------------

local JPEG_METADATA = {
	[0xE1] = true; -- APP1: Exif (incl. GPS and a thumbnail) and XMP
	[0xED] = true; -- APP13: Photoshop/IPTC
	[0xFE] = true; -- COM: comment
};

-- Phones store portrait photos sideways, with an EXIF Orientation tag telling
-- viewers how to turn them. Given an APP1 payload with such a tag, returns a
-- 32-byte replacement holding only that tag; otherwise nil.
local function orientation_only(payload)
	if #payload < 32 or payload:sub(1, 6) ~= "Exif\0\0" then return nil; end
	local order = payload:sub(7, 8);
	local endian = order == "MM" and ">" or order == "II" and "<" or nil;
	if not endian then return nil; end
	local magic, ifd_offset = string.unpack(endian .. "I2I4", payload, 9);
	local ifd = 7 + ifd_offset; -- offsets count from the byte order mark
	if magic ~= 42 or ifd + 1 > #payload then return nil; end
	local entries = string.unpack(endian .. "I2", payload, ifd);
	for i = 0, entries - 1 do
		local entry = ifd + 2 + 12 * i;
		if entry + 11 > #payload then return nil; end
		local tag, kind, n, value = string.unpack(endian .. "I2I2I4I2", payload, entry);
		if tag == 0x0112 then
			if kind ~= 3 or n ~= 1 or value < 2 or value > 8 then return nil; end -- 1: upright
			return "Exif\0\0MM\0\42\0\0\0\8\0\1\1\18\0\3\0\0\0\1" .. string.pack(">I2I2I4", value, 0, 0);
		end
	end
	return nil;
end

-- Zeroes metadata segments, plus everything after the main image's EOI
-- (secondary MPF images, motion-photo videos, ...).
local function scrub_jpeg(f, data)
	local pos, size, count = 3, #data, 0;
	while pos + 1 <= size do
		local ff, marker = data:byte(pos, pos + 1);
		if ff ~= 0xFF then break end -- not where a marker should be
		if marker == 0xFF then
			pos = pos + 1; -- fill byte
		elseif marker == 0xD9 then -- EOI: end of the main image
			zero(f, pos + 1, size - (pos + 1));
			return count + 1;
		elseif marker == 0x01 or (marker >= 0xD0 and marker <= 0xD7) then
			pos = pos + 2; -- markers without a length
		else
			if pos + 3 > size then break end
			local length = string.unpack(">I2", data, pos + 2);
			if length < 2 then break end
			if JPEG_METADATA[marker] then
				if count >= MAX_BLOCKS then
					zero(f, pos - 1, size - pos + 1);
					return count + 1;
				end
				local payload = data:sub(pos + 4, pos + 1 + length);
				zero(f, pos + 3, #payload);
				local keep = marker == 0xE1 and orientation_only(payload);
				if keep then
					f:seek("set", pos + 3);
					f:write(keep);
				end
				count = count + 1;
			end
			pos = pos + 2 + length;
			if marker == 0xDA then
				-- Start of scan: skip entropy-coded data up to the next real
				-- marker (FF followed by anything but 00 stuffing or RSTn).
				local next_marker = data:find("\255[^\0\208-\215]", pos);
				if not next_marker then break end
				pos = next_marker;
			end
		end
	end
	return count;
end

-- PNG -----------------------------------------------------------------------

local PNG_METADATA = { tEXt = true; zTXt = true; iTXt = true; eXIf = true; tIME = true };
-- Replacement chunk type: ancillary, private, safe to copy, so decoders skip it.
local PNG_SCRUBBED = "scRb";

local crc_table = {};
for i = 0, 255 do
	local c = i;
	for _ = 1, 8 do
		c = (c & 1 == 1) and (0xEDB88320 ~ (c >> 1)) or (c >> 1);
	end
	crc_table[i] = c;
end
local function crc32(s)
	local crc = 0xFFFFFFFF;
	for i = 1, #s do
		crc = crc_table[(crc ~ s:byte(i)) & 0xFF] ~ (crc >> 8);
	end
	return crc ~ 0xFFFFFFFF;
end

local function scrub_png(f, data)
	local pos, size, count = 9, #data, 0;
	while pos + 7 <= size do
		local length, chunk_type = string.unpack(">I4c4", data, pos);
		local chunk_end = pos + 12 + length; -- first byte after the CRC
		if chunk_end - 1 > size then break end
		if PNG_METADATA[chunk_type] then
			if count >= MAX_BLOCKS then
				zero(f, pos - 1, size - pos + 1);
				return count + 1;
			end
			local body = PNG_SCRUBBED .. string.rep("\0", length);
			f:seek("set", pos + 3);
			f:write(body, string.pack(">I4", crc32(body)));
			count = count + 1;
		end
		pos = chunk_end;
		if chunk_type == "IEND" then
			if pos <= size then zero(f, pos - 1, size - pos + 1); count = count + 1; end
			break
		end
	end
	return count;
end

-- WebP ----------------------------------------------------------------------

local function scrub_webp(f, data)
	local riff_end = math.min(#data, 8 + string.unpack("<I4", data, 5));
	local pos, count = 13, 0;
	while pos + 7 <= riff_end do
		local fourcc, length = string.unpack("<c4I4", data, pos);
		if fourcc == "VP8X" and pos == 13 and length >= 1 and pos + 8 <= #data then -- always first
			local flags = data:byte(pos + 8);
			f:seek("set", pos + 7);
			f:write(string.char(flags & ~0x0C)); -- clear the EXIF and XMP flags
		elseif fourcc == "EXIF" or fourcc == "XMP " then
			if count >= MAX_BLOCKS then
				zero(f, pos - 1, #data - pos + 1);
				return count + 1;
			end
			f:seek("set", pos - 1);
			f:write("SCRB"); -- unknown chunk type: decoders skip it
			-- The claimed length can be up to 4 GB, whatever the file's size.
			zero(f, pos + 7, math.min(length, #data - (pos + 7)));
			count = count + 1;
		end
		pos = pos + 8 + length + (length % 2);
	end
	if riff_end < #data then zero(f, riff_end, #data - riff_end); count = count + 1; end
	return count;
end

-- Returns the number of metadata blocks removed, and the format found.
function scrub_file(filename)
	local f = assert(io.open(filename, "r+b"));
	local data = f:read("a") or "";
	local count, format = 0, nil;
	if data:sub(1, 3) == "\255\216\255" then
		format = "JPEG";
		count = scrub_jpeg(f, data);
	elseif data:sub(1, 8) == "\137PNG\r\n\26\n" then
		format = "PNG";
		count = scrub_png(f, data);
	elseif #data >= 16 and data:sub(1, 4) == "RIFF" and data:sub(9, 12) == "WEBP" then
		format = "WebP";
		count = scrub_webp(f, data);
	end
	f:close();
	return count, format;
end

-- Hooking into mod_http_file_share -----------------------------------------

local function on_rename(from, to)
	-- Finished uploads are written to "<file>~" and renamed into place.
	if type(from) == "string" and from:sub(-1) == "~" then
		local ok, count, format = pcall(scrub_file, from);
		if not ok then
			module:log("warn", "Could not strip metadata from upload: %s", count);
		elseif count > 0 then
			module:log("info", "Stripped %d metadata block(s) from a %s upload", count, format);
		end
	end
	return os.rename(from, to);
end

local function patch()
	local env = modulemanager.get_module(module.host, "http_file_share");
	if env then
		env.os = setmetatable({ rename = on_rename }, { __index = os });
	end
end

module:depends("http_file_share");
patch();

-- Re-apply if mod_http_file_share is reloaded after this module.
module:hook("module-loaded", function (event)
	if event.module == "http_file_share" then patch(); end
end);

function module.unload()
	local env = modulemanager.get_module(module.host, "http_file_share");
	if env then env.os = nil; end
end
