// Drag handle on the right edge of the Converse.js channel list.
//
// Sets --dc-sidebar-width on <html>; discord-theme.css sizes the channel list
// and the chat area from it. The chosen width is remembered per browser.
// Double-click the handle to reset. Inlined into the page by conversejs_tags.
(() => {
	const KEY = "dc-sidebar-width";
	const MIN = 180;
	const maxWidth = () => Math.min(480, window.innerWidth * 0.5);
	const root = document.documentElement;

	const apply = (px) => {
		const width = Math.round(Math.max(MIN, Math.min(maxWidth(), px)));
		root.style.setProperty("--dc-sidebar-width", width + "px");
		return width;
	};

	try {
		const saved = parseInt(localStorage.getItem(KEY), 10);
		if (saved) apply(saved);
	} catch (e) { /* storage blocked: use the CSS default */ }

	document.addEventListener("DOMContentLoaded", () => {
		const handle = document.createElement("div");
		handle.className = "dc-sidebar-resizer";
		handle.title = "Drag to resize, double-click to reset";
		document.body.appendChild(handle);

		let dragging = false;
		let width = null;

		handle.addEventListener("pointerdown", (e) => {
			dragging = true;
			width = null; // a click without a drag must not save the last width
			handle.setPointerCapture(e.pointerId);
			handle.classList.add("dragging");
			document.body.style.userSelect = "none";
			e.preventDefault();
		});

		handle.addEventListener("pointermove", (e) => {
			if (dragging) width = apply(e.clientX);
		});

		const stop = () => {
			if (!dragging) return;
			dragging = false;
			handle.classList.remove("dragging");
			document.body.style.userSelect = "";
			try {
				if (width) localStorage.setItem(KEY, width);
			} catch (e) { /* not persisted */ }
		};
		handle.addEventListener("pointerup", stop);
		handle.addEventListener("pointercancel", stop);

		handle.addEventListener("dblclick", () => {
			root.style.removeProperty("--dc-sidebar-width");
			try { localStorage.removeItem(KEY); } catch (e) { /* ignore */ }
		});

		// Keep a saved width valid when the window shrinks.
		window.addEventListener("resize", () => {
			const current = parseInt(root.style.getPropertyValue("--dc-sidebar-width"), 10);
			if (current) apply(current);
		});
	});
})();
