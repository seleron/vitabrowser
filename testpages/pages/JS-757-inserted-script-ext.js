window.extRuns = (window.extRuns || 0) + 1;
(function () {
	var s = document.currentScript, d = document.getElementById('ext');
	extSaw = s ? s.id + ' ' + (s.src.split('/').pop()) : 'none';
	d.appendChild(document.createElement('i'));
	d.setAttribute('data-x', '1');
	extKids = d.childNodes.length + d.getAttribute('data-x');
	/* a script it inserts runs at once; then this one is current again */
	var t = document.createElement('script');
	t.id = 'inner';
	t.text = 'extInner = document.currentScript && document.currentScript.id';
	d.appendChild(t);
	extAfter = document.currentScript ? document.currentScript.id : 'none';
})();
