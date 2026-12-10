/* Unit 590: a deferred script runs after the parse, before the page has
   finished converting -- its selection context did not exist yet, so
   getComputedStyle answered every property with its initial value. */
(function () {
	var rows = [], k = 0, n = 0;
	function cs(id) { return getComputedStyle(document.getElementById(id)); }
	function chk(name, want, f) {
		var got;
		try { got = String(f()); } catch (e) { got = 'ERR ' + (e && e.name); }
		n++; if (got === want) k++;
		rows.push('EARLY590 ' + n + ' ' + (got === want ? 'ok' : 'FAIL') + ' ' + name + ': ' + got + ' (want ' + want + ')');
	}
	chk('position', 'relative', function () { return cs('a').position; });
	chk('zIndex', '4', function () { return cs('a').zIndex; });
	chk('color', 'rgb(0, 128, 0)', function () { return cs('a').color; });
	chk('float', 'left', function () { return cs('a').float; });
	chk('opacity', '0.5', function () { return cs('a').opacity; });
	chk('display none', 'none', function () { return cs('h').display; });
	chk('visibility', 'hidden', function () { return cs('v').visibility; });
	chk('unstyled position', 'static', function () { return cs('u').position; });
	rows.push('EARLY590: ' + k + '/' + n + ' passed');
	for (var j = 0; j < rows.length; j++) console.log(rows[j]);
	document.getElementById('out').textContent = rows.join('\n');
})();
