// Copyright (C) 2026 Chris Piker <chris-piker@uiowa.edu>
// SPDX-License-Identifier: MIT-0

/* bytemap.js - interaction for the packet byte map on dastlm_admin pages.
 *
 * The server does all the drawing: the SVG with one <rect> per region of
 * the packet, the legend list, and one hidden <template id="r-N"> per
 * region holding the HTML to show when that region is picked.  This file
 * only wires up hover and click.  If it never loads, the page still works:
 * every rect carries a <title> tooltip and the templates are just unused.
 *
 * How the pieces find each other: every rect and every legend entry has a
 * data-r="N" attribute, N being the region number.  That one number is
 * the key into everything.
 */

(function () {
	"use strict";   // Stricter parsing: undeclared variables become errors
	                // instead of silently becoming globals.

	// document.getElementById returns null when the element is absent.
	// Not every page has a byte map, so bail out quietly if this one doesn't.
	var svg = document.getElementById("bytemap");
	var target = document.getElementById("region");
	if (!svg || !target) return;

	// Returns the region number for whatever element the mouse is over, by
	// walking up the DOM until something carries data-r.  closest() does
	// that walk; it returns null if nothing matches before the root.
	function regionOf(el) {
		var hit = el && el.closest ? el.closest("[data-r]") : null;
		return hit ? hit.getAttribute("data-r") : null;
	}

	// Every element sharing a region number, in the map AND in the legend.
	// The attribute selector [data-r="3"] matches on exact string value.
	function partsOf(r) {
		return document.querySelectorAll('[data-r="' + r + '"]');
	}

	function setClass(r, cls, on) {
		partsOf(r).forEach(function (el) { el.classList.toggle(cls, on); });
	}

	var hot = null;   // region currently under the mouse
	var sel = null;   // region last clicked

	// One listener on the document handles hover for every rect and legend
	// entry (event delegation).  mouseover fires as the pointer crosses
	// into any descendant, so we look up the region each time and only
	// act when it changes.
	document.addEventListener("mouseover", function (ev) {
		var r = regionOf(ev.target);
		if (r === hot) return;
		if (hot !== null) setClass(hot, "hot", false);
		hot = r;
		if (hot !== null) setClass(hot, "hot", true);
	});

	document.addEventListener("click", function (ev) {
		var r = regionOf(ev.target);
		if (r === null) return;
		// A click on a legend entry that is also a link should still
		// navigate; we only intercept clicks whose purpose is selection.
		if (ev.target.tagName === "A") return;

		if (sel !== null) setClass(sel, "sel", false);
		sel = r;
		setClass(sel, "sel", true);

		// <template> content is inert until cloned.  replaceChildren
		// swaps the right pane's target box for the region's detail.
		var tpl = document.getElementById("r-" + r);
		if (tpl) target.replaceChildren(tpl.content.cloneNode(true));
	});
})();
