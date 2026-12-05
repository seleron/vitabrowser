/* Unit 546 probe (sim only, VITA_SIM_INJECT): per (method, selector), the
 * page's calls into the polyfill's selector entry points -- calls, total
 * and longest ms, results -- logged as "SELPROBE" lines, one entry a line,
 * at load + 1 s / + 5 s and every 2000 calls (the running totals).
 * Since unit 544 the inject runs after the realm's only polyfill run, so
 * these wrappers are the ones a page calls. */
(function (g) {
	var d = g.document;
	if (!d || !d.createElement) return;
	var now = function () { return g.performance.now(); };
	var stat = Object.create(null), calls = 0, totalMs = 0, depth = 0;
	function rec(m, sel, ms, n) {
		var k = m + ' ' + sel, s = stat[k];
		if (!s) s = stat[k] = { c: 0, ms: 0, max: 0, n: 0 };
		s.c++; s.ms += ms; if (ms > s.max) s.max = ms; s.n += n;
	}
	function dump(why) {
		var ks = Object.keys(stat).sort(function (a, b) { return stat[b].ms - stat[a].ms; });
		console.log('SELPROBE ' + why + ' ' + calls + ' calls, ' + totalMs.toFixed(1) + ' ms, ' + ks.length + ' distinct, url ' + String(g.location && g.location.href).slice(0, 80));
		ks.slice(0, 25).forEach(function (k, i) {
			var s = stat[k];
			console.log('SELPROBE #' + (i + 1) + ' ' + s.ms.toFixed(1) + ' ms ' + s.c + ' calls max ' + s.max.toFixed(2) + ' results ' + s.n + ' | ' + k.slice(0, 220));
		});
	}
	function wrap(o, m) {
		if (!o) return;
		var f = o[m];
		if (typeof f !== 'function' || f.__selprobe) return;
		var w = function (sel) {
			if (depth) return f.apply(this, arguments);
			depth++;
			var t0 = now(), r;
			try { r = f.apply(this, arguments); } finally {
				depth--;
				var ms = now() - t0;
				calls++; totalMs += ms;
				rec(m, String(sel), ms, r == null ? 0 : typeof r === 'boolean' ? (r ? 1 : 0) : r.length === undefined ? 1 : r.length);
				if (calls % 2000 === 0) dump('at');
			}
			return r;
		};
		w.__selprobe = true;
		try { Object.defineProperty(o, m, { value: w, writable: true, configurable: true }); } catch (e) { /* */ }
	}
	/* wrap each method where it is an own property along real objects'
	 * chains (the polyfill wraps the prototype an element actually has) */
	var starts = [d, d.createElement('div')];
	try { starts.push(d.createDocumentFragment()); } catch (e) { /* */ }
	starts.forEach(function (s) {
		for (var o = s, i = 0; o && o !== Object.prototype && i < 12; o = Object.getPrototypeOf(o), i++)
			['querySelectorAll', 'querySelector', 'matches', 'closest', 'webkitMatchesSelector'].forEach(function (m) {
				if (Object.prototype.hasOwnProperty.call(o, m)) wrap(o, m);
			});
	});
	g.addEventListener('load', function () {
		setTimeout(function () { dump('load+1s'); }, 1000);
		setTimeout(function () { dump('load+5s'); }, 5000);
	});
})(this);
