-- mod_share_libjs: serve the CSS/JS libraries that the invite and web
-- registration pages load from /share/<library>/ (bootstrap4, jquery,
-- popper.js). Debian's mod_http_libjs normally does this, but here /share is
-- also mod_http_file_share's path, so each library gets its own deeper path:
-- Prosody sends a request to the most specific matching route, and uploads
-- (/share/<slot-id>/<file>) keep working.

module:depends("http");

local http_files = require "prosody.net.http.files";

local libjs_path = module:get_option_string("libjs_path", "/usr/share/javascript");
local mime_map = module:shared("/*/http_files/mime").types or {
	css = "text/css";
	js = "application/javascript";
	map = "application/json";
};

for _, lib in ipairs({ "bootstrap4", "jquery", "popper.js" }) do
	module:provides("http", {
		name = "libjs_" .. lib:gsub("%W", "_");
		default_path = "/share/" .. lib;
		route = {
			["GET /*"] = http_files.serve({ path = libjs_path .. "/" .. lib; mime_map = mime_map });
		};
	});
end
