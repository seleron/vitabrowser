/* Unit 544: the surfaces vita_polyfill builds, checked in one realm. A
 * realm ran the polyfill twice (in the reset build and again when the
 * thread wired the document); now once, after the realm is linked. Calls
 * done(passed, total, failures). Used by JS-polyfill-once.html (the page)
 * and js-polyfill-once-child.html (its frame). */
function polyOnceChecks(done) {
	var res = [], N = 6;
	function put(n, ok, why) { res[n] = ok === true ? true : (why || String(ok)); }
	function finish() {
		var k = 0, bad = [], i;
		for (i = 1; i <= N; i++) { if (res[i] === true) k++; else bad.push(i + ':' + res[i]); }
		done(k, N, bad.join(' '));
	}
	try {
		var a = document.querySelectorAll('div.po-a:not(.po-x) > p').length, b = document.querySelectorAll('div.po-a p').length;
		var orig = document.querySelectorAll, calls = 0;
		document.querySelectorAll = function () { calls++; return orig.apply(this, arguments); };
		var c = document.querySelectorAll('p.po-p').length;
		document.querySelectorAll = orig;
		put(1, a === 1 && b === 2 && c === 2 && calls === 1 && typeof document.querySelectorAll === 'function', 'qsa ' + a + ' ' + b + ' ' + c + ' calls ' + calls);
	} catch (e) { put(1, false, 'threw ' + e); }
	try {
		var m = Element.prototype.matches, pe = Object.getOwnPropertyDescriptor(Node.prototype, 'parentElement');
		put(3, m.name === 'matches' && !('prototype' in m) && !!pe && !!pe.get && pe.get.name === 'get parentElement',
			'shape ' + m.name + ' ' + ('prototype' in m) + ' ' + (pe && pe.get && pe.get.name));
	} catch (e) { put(3, false, 'threw ' + e); }
	try {
		put(5, new TextDecoder().decode(new Uint8Array([104, 105])) === 'hi' && new URL('a', 'http://x/b/').href === 'http://x/b/a' &&
			typeof structuredClone === 'function' && structuredClone({ q: [1] }).q[0] === 1, 'apis');
	} catch (e) { put(5, false, 'threw ' + e); }
	var recs = 0, t = document.createTextNode('a');
	document.body.appendChild(t);
	try {
		var mo = new MutationObserver(function (r) { recs += r.length; });
		mo.observe(t, { characterData: true });
		t.data = 'b';
	} catch (e) { put(2, false, 'threw ' + e); }
	function afterLoad() {
		setTimeout(function () {
			if (res[2] === undefined) put(2, recs === 1, 'characterData records ' + recs);
			try {
				var nav = performance.getEntriesByType('navigation');
				put(4, nav.length === 1 && nav[0].domContentLoadedEventStart > 0 &&
					nav[0].domContentLoadedEventEnd >= nav[0].domContentLoadedEventStart,
					'navigation entries ' + nav.length + ' dcl ' + (nav[0] && nav[0].domContentLoadedEventStart));
				/* loadEnd: a timer the polyfill set in its load listener */
				put(6, nav.length === 1 && nav[0].duration > 0 && nav[0].loadEventEnd > 0, 'duration ' + (nav[0] && nav[0].duration));
			} catch (e) { put(4, false, 'threw ' + e); put(6, false, 'threw ' + e); }
			finish();
		}, 50);
	}
	if (document.readyState === 'complete') afterLoad();
	else window.addEventListener('load', afterLoad);
}
