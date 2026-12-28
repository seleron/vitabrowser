/* Unit 933: crypto.subtle called the ways libraries call it; run by
 * JS-933-usual.html in the page and in a worker. Resolves to [right, all, bad] */
async function usual(S) {
	var N = 0, good = 0, bad = [], enc = new TextEncoder(), dec = new TextDecoder();
	function ok(what, x) { N++; if (x) good++; else bad.push(what); }
	async function fails(what, name, f) {
		var e = null;
		try { await f(); } catch (x) { e = x; }
		ok(what + ' (' + (e ? e.name : 'nothing thrown') + ', not ' + name + ')', !!e && e.name === name && (name !== 'TypeError' || e instanceof TypeError));
	}
	function hex(b) { return Array.from(new Uint8Array(b), function (x) { return (x + 256).toString(16).slice(1); }).join(''); }
	function un(h) { return new Uint8Array(h.match(/../g).map(function (x) { return parseInt(x, 16); })); }
	function b64(u) { return btoa(String.fromCharCode.apply(null, new Uint8Array(u))).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, ''); }
	var iv = new Uint8Array(12).fill(5), pw = enc.encode('password'), salt = enc.encode('salt'), k, k2, r, j, p, q, rsa;

	/* a password: PBKDF2, then AES-GCM (the example on MDN) */
	k = await S.importKey('raw', pw, 'PBKDF2', false, ['deriveBits', 'deriveKey']);
	ok('PBKDF2 key', k.type === 'secret' && !k.extractable && k.algorithm.name === 'PBKDF2' && Object.keys(k.algorithm).length === 1 && k.usages.join() === 'deriveKey,deriveBits');
	k2 = await S.deriveKey({ name: 'PBKDF2', salt: salt, iterations: 1000, hash: 'SHA-256' }, k, { name: 'AES-GCM', length: 256 }, true, ['encrypt', 'decrypt']);
	ok('derived key', k2.algorithm.name === 'AES-GCM' && k2.algorithm.length === 256 && k2.usages.join() === 'encrypt,decrypt');
	ok('its bytes', hex(await S.exportKey('raw', k2)) === '632c2812e46d4604102ba7618e9d6d7d2f8128f6266b4a03264d2a0460b7dcb3');
	r = await S.encrypt({ name: 'AES-GCM', iv: iv }, k2, enc.encode('secret text'));
	ok('there and back', dec.decode(await S.decrypt({ name: 'AES-GCM', iv: iv }, k2, r)) === 'secret text');
	r = await S.encrypt({ name: 'aes-gcm', iv: iv.buffer }, k2, new ArrayBuffer(0));
	ok('nothing encrypted', r.byteLength === 16 && (await S.decrypt({ name: 'AES-GCM', iv: iv }, k2, r)).byteLength === 0);
	r = await S.encrypt({ name: 'AES-GCM', iv: iv }, k2, new Uint8Array([0, 1, 2, 3, 4]).subarray(1, 3));
	ok('part of a buffer', hex(await S.decrypt({ name: 'AES-GCM', iv: iv }, k2, r)) === '0102');
	r = await S.deriveKey({ name: 'PBKDF2', salt: salt, iterations: 1, hash: { name: 'SHA-1' } }, k, { name: 'HMAC', hash: 'SHA-256' }, true, ['sign']);
	ok('derived HMAC key', r.algorithm.length === 512 && (await S.exportKey('raw', r)).byteLength === 64);
	ok('length as a string', hex(await S.deriveBits({ name: 'PBKDF2', salt: salt, iterations: '1', hash: 'SHA-1' }, k, '160')) === '0c60c80f961f0e71f3a9b524af6012062fe037a6');
	await fails('PBKDF2 without a length', 'OperationError', function () { return S.deriveBits({ name: 'PBKDF2', salt: salt, iterations: 1, hash: 'SHA-1' }, k, null); });
	await fails('PBKDF2 12 bits', 'OperationError', function () { return S.deriveBits({ name: 'PBKDF2', salt: salt, iterations: 1, hash: 'SHA-1' }, k, 12); });
	await fails('PBKDF2 without salt', 'TypeError', function () { return S.deriveBits({ name: 'PBKDF2', iterations: 1, hash: 'SHA-1' }, k, 128); });
	await fails('PBKDF2 without hash', 'TypeError', function () { return S.deriveBits({ name: 'PBKDF2', salt: salt, iterations: 1 }, k, 128); });
	await fails('extractable PBKDF2 key', 'SyntaxError', function () { return S.importKey('raw', pw, 'PBKDF2', true, ['deriveBits']); });
	await fails('deriving for AES with 100 bits', 'OperationError', function () { return S.deriveKey({ name: 'PBKDF2', salt: salt, iterations: 1, hash: 'SHA-1' }, k, { name: 'AES-GCM', length: 100 }, true, ['encrypt']); });

	/* ECDH and HKDF: how two ends make a key (the Signal way, Web Push) */
	p = await S.generateKey({ name: 'ECDH', namedCurve: 'P-256' }, false, ['deriveKey', 'deriveBits']);
	q = await S.generateKey({ name: 'ECDH', namedCurve: 'P-256' }, true, ['deriveKey']);
	ok('pair', p.publicKey.type === 'public' && p.publicKey.extractable && p.publicKey.usages.length === 0 && p.privateKey.type === 'private' && !p.privateKey.extractable && p.privateKey.usages.join() === 'deriveKey,deriveBits');
	r = await S.exportKey('raw', q.publicKey);
	k = await S.importKey('raw', r, { name: 'ECDH', namedCurve: 'P-256' }, true, []);
	k2 = await S.deriveKey({ name: 'ECDH', public: k }, p.privateKey, { name: 'AES-GCM', length: 128 }, true, ['encrypt']);
	r = await S.deriveKey({ name: 'ECDH', public: p.publicKey }, q.privateKey, { name: 'AES-GCM', length: 128 }, true, ['encrypt']);
	ok('both ends', hex(await S.exportKey('raw', k2)) === hex(await S.exportKey('raw', r)));
	r = await S.deriveBits({ name: 'ECDH', public: k }, p.privateKey, null);
	ok('all bits', r.byteLength === 32);
	ok('some bits', hex(await S.deriveBits({ name: 'ECDH', public: k }, p.privateKey, 64)) === hex(r).slice(0, 16));
	k2 = await S.deriveKey({ name: 'ECDH', public: k }, p.privateKey, 'HKDF', false, ['deriveKey', 'deriveBits']);
	ok('ECDH into HKDF', k2.algorithm.name === 'HKDF' && (await S.deriveBits({ name: 'HKDF', hash: 'SHA-256', salt: new Uint8Array(0), info: enc.encode('x') }, k2, 256)).byteLength === 32);
	j = await S.exportKey('jwk', q.publicKey);
	ok('public JWK', j.kty === 'EC' && j.crv === 'P-256' && j.x.length === 43 && j.y.length === 43 && j.ext === true && j.key_ops.length === 0 && j.alg === undefined && j.d === undefined);
	ok('and back', hex(await S.exportKey('raw', await S.importKey('jwk', j, { name: 'ECDH', namedCurve: 'P-256' }, true, []))) === hex(await S.exportKey('raw', q.publicKey)));
	ok('and as spki', hex(await S.exportKey('raw', await S.importKey('spki', await S.exportKey('spki', q.publicKey), { name: 'ECDH', namedCurve: 'P-256' }, true, []))) === hex(await S.exportKey('raw', q.publicKey)));
	await fails('usages of a public ECDH key', 'SyntaxError', function () { return S.importKey('jwk', { kty: j.kty, crv: j.crv, x: j.x, y: j.y }, { name: 'ECDH', namedCurve: 'P-256' }, true, ['deriveBits']); });
	await fails('a pair without usages', 'SyntaxError', function () { return S.generateKey({ name: 'ECDH', namedCurve: 'P-256' }, true, []); });
	await fails('more bits than there are', 'OperationError', function () { return S.deriveBits({ name: 'ECDH', public: k }, p.privateKey, 264); });
	await fails('ECDH with two private keys', 'InvalidAccessError', function () { return S.deriveBits({ name: 'ECDH', public: q.privateKey }, p.privateKey, 256); });
	await fails('a point that is not on the curve', 'DataError', function () { var u = new Uint8Array(65).fill(7); u[0] = 4; return S.importKey('raw', u, { name: 'ECDH', namedCurve: 'P-256' }, true, []); });

	for (j of ['P-384', 'P-521']) {
		p = await S.generateKey({ name: 'ECDH', namedCurve: j }, false, ['deriveBits']);
		q = await S.generateKey({ name: 'ECDH', namedCurve: j }, false, ['deriveBits']);
		r = await S.importKey('spki', await S.exportKey('spki', q.publicKey), { name: 'ECDH', namedCurve: j }, true, []);
		k2 = await S.importKey('jwk', await S.exportKey('jwk', p.publicKey), { name: 'ECDH', namedCurve: j }, true, []);
		k = await S.deriveBits({ name: 'ECDH', public: r }, p.privateKey, null);
		ok('ECDH on ' + j, k.byteLength === (j === 'P-384' ? 48 : 66) && hex(k) === hex(await S.deriveBits({ name: 'ECDH', public: k2 }, q.privateKey, null)));
	}
	await fails('ECDH on two curves', 'InvalidAccessError', async function () { return S.deriveBits({ name: 'ECDH', public: (await S.generateKey({ name: 'ECDH', namedCurve: 'P-256' }, false, ['deriveBits'])).publicKey }, q.privateKey, 128); });
	/* RFC 6979 A.2.6, P-384 with SHA-384, "sample" */
	k = await S.importKey('raw', un('04ec3a4e415b4e19a4568618029f427fa5da9a8bc4ae92e02e06aae5286b300c64def8f0ea9055866064a254515480bc138015d9b72d7d57244ea8ef9ac0c621896708a59367f9dfb9f54ca84b3f1c9db1288b231c3ae0d4fe7344fd2533264720'), { name: 'ECDSA', namedCurve: 'P-384' }, true, ['verify']);
	r = un('94edbb92a5ecb8aad4736e56c691916b3f88140666ce9fa73d64c4ea95ad133c81a648152e44acf96e36dd1e80fabe4699ef4aeb15f178cea1fe40db2603138f130e740a19624526203b6351d0a3a94fa329c145786e679e7b82c71a38628ac8');
	ok('ES384', await S.verify({ name: 'ECDSA', hash: 'SHA-384' }, k, r, enc.encode('sample')) === true && await S.verify({ name: 'ECDSA', hash: 'SHA-384' }, k, r, enc.encode('simple')) === false);

	/* a token's signature (JWT): ES256, RS256, HS256 with JWKs. ES256 is the
	 * example of RFC 7515 A.3, RS256 of A.2, HS256 of A.1 */
	var pay = '.eyJpc3MiOiJqb2UiLA0KICJleHAiOjEzMDA4MTkzODAsDQogImh0dHA6Ly9leGFtcGxlLmNvbS9pc19yb290Ijp0cnVlfQ';
	function sig(s) { var t = atob(s.replace(/-/g, '+').replace(/_/g, '/')), u = new Uint8Array(t.length), i; for (i = 0; i < t.length; i++) u[i] = t.charCodeAt(i); return u; }
	k = await S.importKey('jwk', { kty: 'EC', crv: 'P-256', x: 'f83OJ3D2xF1Bg8vub9tLe1gHMzV76e8Tus9uPHvRVEU', y: 'x_FEzRu9m36HLN_tue659LNpXW6pCyStikYjKIWI5a0' },
		{ name: 'ECDSA', namedCurve: 'P-256' }, false, ['verify']);
	ok('ECDSA key', k.algorithm.name === 'ECDSA' && k.algorithm.namedCurve === 'P-256' && k.algorithm.hash === undefined);
	r = sig('DtEhU3ljbEg8L38VWAfUAqOyKAM6-Xx-F4GawxaepmXFCgfTjDxw5djxLa8ISlSApmWQxfKTUJqPP3-Kg6NU1Q');
	ok('ES256', await S.verify({ name: 'ECDSA', hash: { name: 'SHA-256' } }, k, r, enc.encode('eyJhbGciOiJFUzI1NiJ9' + pay)) === true);
	ok('ES256, other text', await S.verify({ name: 'ECDSA', hash: 'SHA-256' }, k, r, enc.encode('eyJhbGciOiJFUzI1NiJ8' + pay)) === false);
	await fails('ECDSA verify without hash', 'TypeError', function () { return S.verify('ECDSA', k, r, pw); });
	k = await S.importKey('jwk', { kty: 'RSA', n: 'ofgWCuLjybRlzo0tZWJjNiuSfb4p4fAkd_wWJcyQoTbji9k0l8W26mPddxHmfHQp-Vaw-4qPCJrcS2mJPMEzP1Pt0Bm4d4QlL-yRT-SFd2lZS-pCgNMsD1W_YpRPEwOWvG6b32690r2jZ47soMZo9wGzjb_7OMg0LOL-bSf63kpaSHSXndS5z5rexMdbBYUsLA9e-KXBdQOS-UTo7WTBEMa2R2CapHg665xsmtdVMTBQY4uDZlxvb3qCo5ZwKh9kG4LT6_I5IhlJH7aGhyxXFvUK-DWNmoudF8NAco9_h9iaGNj8q2ethFkMLs91kzk2PAcDTW9gb54h4FRWyuXpoQ', e: 'AQAB' },
		{ name: 'RSASSA-PKCS1-v1_5', hash: 'SHA-256' }, true, ['verify']);
	ok('RSA key', k.algorithm.modulusLength === 2048 && hex(k.algorithm.publicExponent) === '010001' && k.algorithm.hash.name === 'SHA-256');
	r = sig('cC4hiUPoj9Eetdgtv3hF80EGrhuB__dzERat0XF9g2VtQgr9PJbu3XOiZj5RZmh7AAuHIm4Bh-0Qc_lF5YKt_O8W2Fp5jujGbds9uJdbF9CUAr7t1dnZcAcQjbKBYNX4BAynRFdiuB--f_nZLgrnbyTyWzO75vRK5h6xBArLIARNPvkSjtQBMHlb1L07Qe7K0GarZRmB_eSN9383LcOLn6_dO--xi12jzDwusC-eOkHWEsqtFZESc6BfI7noOPqvhJ1phCnvWh6IeYI2w9QOYEUipUTI8np6LbgGY9Fs98rqVt5AXLIhWkWywlVmtVrBp0igcN_IoypGlUPQGe77Rw');
	ok('RS256', await S.verify('RSASSA-PKCS1-v1_5', k, r, enc.encode('eyJhbGciOiJSUzI1NiJ9' + pay)) === true);
	r[3] ^= 1;
	ok('RS256, other signature', await S.verify('RSASSA-PKCS1-v1_5', k, r, enc.encode('eyJhbGciOiJSUzI1NiJ9' + pay)) === false);
	j = await S.exportKey('jwk', k);
	rsa = j;
	ok('RSA JWK', j.kty === 'RSA' && j.alg === 'RS256' && j.e === 'AQAB' && j.n.length === 342);
	ok('RSA spki', (await S.importKey('spki', await S.exportKey('spki', k), { name: 'RSA-PSS', hash: 'SHA-256' }, true, ['verify'])).algorithm.modulusLength === 2048);
	k2 = await S.importKey('spki', await S.exportKey('spki', k), { name: 'RSA-PSS', hash: 'SHA-256' }, true, ['verify']);
	await fails('PSS without saltLength', 'TypeError', function () { return S.verify('RSA-PSS', k2, r, pw); });
	await fails('PSS with saltLength -1', 'TypeError', function () { return S.verify({ name: 'RSA-PSS', saltLength: -1 }, k2, r, pw); });
	await fails('a PKCS #1 key for PSS', 'InvalidAccessError', function () { return S.verify({ name: 'RSA-PSS', saltLength: 32 }, k, r, pw); });
	j = { kty: 'oct', k: 'AyM1SysPpbyDfgZld3umj1qzKObwVMkoqQ-EstJQLr_T-1qS0gZH75aKtMN3Yj0iPS4hcgUuTwjAzZr1Z9CAow', alg: 'HS256', use: 'sig', key_ops: ['sign', 'verify'] };
	k = await S.importKey('jwk', j, { name: 'HMAC', hash: 'SHA-256' }, true, ['verify']);
	ok('HS256', await S.verify('HMAC', k, sig('dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk'), enc.encode('eyJ0eXAiOiJKV1QiLA0KICJhbGciOiJIUzI1NiJ9' + pay)) === true);
	ok('HMAC JWK', (await S.exportKey('jwk', k)).k === j.k);
	await fails('a JWK for another hash', 'DataError', function () { return S.importKey('jwk', j, { name: 'HMAC', hash: 'SHA-512' }, true, ['verify']); });
	await fails('a JWK without that operation', 'DataError', function () { return S.importKey('jwk', { kty: 'oct', k: j.k, key_ops: ['verify'] }, { name: 'HMAC', hash: 'SHA-256' }, true, ['sign']); });
	k = await S.generateKey({ name: 'HMAC', hash: 'SHA-512' }, true, ['sign', 'verify']);
	ok('HMAC key made', k.algorithm.length === 1024 && k.algorithm.hash.name === 'SHA-512' && (await S.sign('HMAC', k, pw)).byteLength === 64);

	/* what is written down of a key, member by member */
	ok('HMAC members', JSON.stringify(k.algorithm) === '{"name":"HMAC","hash":{"name":"SHA-512"},"length":1024}' && Object.keys(k).length === 0);
	ok('RSA members', Object.keys(k2.algorithm).join() === 'name,hash,modulusLength,publicExponent');
	ok('JWK members', Object.keys(rsa).join() === 'alg,e,ext,key_ops,kty,n');
	ok('pair members', Object.keys(p).join() === 'privateKey,publicKey');

	/* AES keys */
	k = await S.importKey('jwk', { kty: 'oct', k: b64(new Uint8Array(32)) }, 'AES-GCM', false, ['decrypt']);
	ok('AES JWK without alg', k.algorithm.length === 256);
	await fails('key.usages', 'InvalidAccessError', function () { return S.encrypt({ name: 'AES-GCM', iv: iv }, k, pw); });
	k.usages.push('encrypt');
	await fails('usages written to', 'InvalidAccessError', function () { return S.encrypt({ name: 'AES-GCM', iv: iv }, k, pw); });
	await fails('not to be read', 'InvalidAccessError', function () { return S.exportKey('raw', k); });
	await fails('AES-GCM without iv', 'TypeError', function () { return S.decrypt({ name: 'AES-GCM' }, k, new Uint8Array(20)); });
	await fails('less than a tag', 'OperationError', function () { return S.decrypt({ name: 'AES-GCM', iv: iv }, k, new Uint8Array(4)); });
	await fails('a tag of 40 bits', 'OperationError', function () { return S.decrypt({ name: 'AES-GCM', iv: iv, tagLength: 40 }, k, new Uint8Array(40)); });
	await fails('secret without usages', 'SyntaxError', function () { return S.importKey('raw', new Uint8Array(16), 'AES-GCM', true, []); });
	await fails('AES-GCM 100 bits', 'OperationError', function () { return S.generateKey({ name: 'AES-GCM', length: 100 }, true, ['encrypt']); });
	await fails('something else as a key', 'TypeError', function () { return S.encrypt({ name: 'AES-GCM', iv: iv }, {}, pw); });
	await fails('no such format', 'TypeError', function () { return S.importKey('pkcs1', pw, 'PBKDF2', false, ['deriveBits']); });
	await fails('no such usage', 'TypeError', function () { return S.importKey('raw', pw, 'PBKDF2', false, ['derive']); });
	await fails('no such hash', 'NotSupportedError', function () { return S.digest('MD5', pw); });
	ok('digest', hex(await S.digest({ name: 'sha-256' }, new Uint8Array(0))) === 'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855');
	return [good, N, bad];
}
