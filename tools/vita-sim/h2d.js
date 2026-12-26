// h2d.js: HTTPS servers for the check of unit 869 (HTTP/2), which Python's
// library cannot be: node h2d.js PORT CERT KEY PAGE
//
//   PORT    HTTP/2 or 1.1, as the client asks
//   PORT+1  HTTP/1.1 alone
//   PORT+2  both, but whatever is asked over HTTP/2 gets a 403
//   PORT+4  the first connection gets no answer at all, the others go to
//           PORT+5: both, as PORT
//
// PAGE is served at /; /x/...?ms=N answers N ms late; /count says what each
// server has seen: connections, and answers by version of HTTP.
'use strict';
const http2 = require('http2'), https = require('https'), net = require('net'), fs = require('fs');
const [port, cert, key, page] = process.argv.slice(2);
const tls = { cert: fs.readFileSync(cert), key: fs.readFileSync(key), allowHTTP1: true };
const seen = [0, 1, 2, 5].map(() => ({ connections: 0, h1: 0, h2: 0 }));

function answer(n) {
	return (req, res) => {
		const url = new URL(req.url, 'https://x'), h2 = req.httpVersionMajor === 2, c = seen[n];
		c[h2 ? 'h2' : 'h1']++;
		const say = (status, type, body) => {
			res.writeHead(status, { 'Content-Type': type, 'Access-Control-Allow-Origin': '*', 'Cache-Control': 'no-store' });
			res.end(body);
		};
		if (n === 2 && h2)
			return say(403, 'text/html', 'no HTTP/2 here');
		if (url.pathname === '/')
			return say(200, 'text/html; charset=utf-8', fs.readFileSync(page));
		if (url.pathname === '/count')
			return say(200, 'application/json', JSON.stringify(seen));
		const m = /^\/x\/m(\d+)\.mjs$/.exec(url.pathname);
		setTimeout(() => {
			if (m && +m[1] === 0) {		// a module that imports twelve
				let s = '';
				for (let i = 1; i <= 12; i++) s += 'import "./m' + i + '.mjs?ms=60";\n';
				return say(200, 'text/javascript', s + 'window.modules = (window.modules || 0) + 1;');
			}
			if (m) return say(200, 'text/javascript', 'window.modules = (window.modules || 0) + 1;');
			if (url.pathname.endsWith('.js')) return say(200, 'text/javascript', 'window.scripts = (window.scripts || 0) + 1;');
			if (url.pathname.endsWith('.svg')) return say(200, 'image/svg+xml', '<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20"><rect width="20" height="20"/></svg>');
			say(200, 'text/plain', 'x'.repeat(+(url.searchParams.get('n') || 1)));
		}, +(url.searchParams.get('ms') || 0));
	};
}

[0, 1, 2, 3].forEach((n) => {
	const s = n === 1 ? https.createServer(tls, answer(n)) : http2.createSecureServer(tls, answer(n));
	s.on('secureConnection', () => seen[n].connections++);
	s.on('error', (e) => { console.error(String(e)); });
	s.listen(+port + (n === 3 ? 5 : n), '127.0.0.1');
});

let silent = 0;
net.createServer((a) => {
	a.on('error', () => {});
	if (silent++ === 0)
		return;
	const b = net.connect(+port + 5, '127.0.0.1');
	b.on('error', () => a.destroy());
	a.on('close', () => b.destroy());
	b.on('close', () => a.destroy());
	a.pipe(b).pipe(a);
}).listen(+port + 4, '127.0.0.1');
