// Copyright (C) 2026 Chris Piker <chris-piker@uiowa.edu>
// SPDX-License-Identifier: MIT-0

/* site.js - the one page-wide script for dastlm_admin.
 *
 * Job: when a link points at a folded group on a landing page, such as
 * /lv0#ACE from a breadcrumb, open that group so the anchor lands on
 * something visible.  Browsers scroll to the id but will not open a
 * closed <details> for you.  Without this script the page still works;
 * the visitor just has to click the group open.
 */

(function () {
	"use strict";

	function openTarget() {
		// location.hash is "#ACE" or "" (empty string when there is no anchor)
		var id = decodeURIComponent(location.hash.slice(1));
		if (!id) return;
		var el = document.getElementById(id);
		// Only <details> elements have an "open" property worth setting
		if (el && el.tagName === "DETAILS") el.open = true;
	}

	openTarget();
	// Clicking an in-page anchor changes the hash without a page load
	window.addEventListener("hashchange", openTarget);
})();
