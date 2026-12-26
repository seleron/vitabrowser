/* VitaBrowser unit 860: a classic script that is read back from the card, compiled, on the second visit. What it leaves
 * behind must be the same: r860(name, value) is called for each thing. */
var r860 = [], n860 = 0;
function row(name, value) { r860.push(name + '=' + value); }
let lex860 = 'a global let';
const con860 = { a: 1, get b() { return this.a + 1; }, ['c' + 1]: 3, 4: 'four', __proto__: { p: 'proto' } };
class Base860 { static made = 0; #x = 7; constructor(y) { this.y = y; Base860.made++; } get x() { return this.#x; } set x(v) { this.#x = v * 2; } static #hid() { return 'hidden'; } static hid() { return Base860.#hid(); } #m() { return this.#x + this.y; } m() { return this.#m(); } has(o) { return #x in o; } static { this.block = 'static block'; } }
class Sub860 extends Base860 { constructor(...a) { super(...a); this.t = new.target.name; } m() { return super.m() + 100; } toString() { return `Sub860(${this.y})`; } }
function tag860(s, ...v) { return s.raw.join('|') + '/' + s.join('|') + '/' + v.join(',') + '/' + Object.isExtensible(s); }
function same860() { return tag860`x\n${1}y\u0041${2}z`; }
function cooked860() { return (function (s) { return s; })`same`; }
function* gen860(n) { let r = 0; try { for (let i = 0; i < n; i++) r += (yield i * i) || 0; } finally { row('generator closed', r); } }
async function wait860(v) { await null; for await (const x of [v, Promise.resolve(v + 1)]) v = x; return v; }
function sloppy860(a, b = a + 1, { c = b + 1, ...rest } = {}, [d, , e = 9] = [5]) { arguments[0] = 50; return [a, b, c, d, e, Object.keys(rest).length, arguments.length].join(); }
function strict860(a) { 'use strict'; arguments[0] = 2; try { undeclared860 = 1; } catch (x) { return a + x.name; } }
function evals860() { var q = 'local'; return eval('var z = q + "!"; z') + typeof z; }
function labels860() { var s = ''; outer: for (var i = 0; i < 5; i++) { for (var j = 0; j < 5; j++) { if (j == 3) continue outer; if (i == 3) break outer; s += i * j; } } return s; }
function switch860(v) { switch (v) { case 'a': case 1n: return 'one'; case NaN: return 'never'; default: return 'other'; case /x/: return 're'; } }
function closures860() { var f = []; for (let i = 0; i < 3; i++) f.push(() => i++); f[1](); return f.map(g => g()).join(); }
function where860() { try { null.x; } catch (e) { return /JS-860-lib\.js:(\d+)/.exec(e.stack)[1]; } }
function deep860(n) { return n ? deep860(n - 1) + 1 : 0; }
var fnexpr860 = function named860() { return typeof named860; }, arrow860 = async (x) => x ** 2;
row('hoisted', typeof later860 + later860()); function later860() { return 'later'; }
row('let', lex860 + ('lex860' in window)); row('object', [con860.a, con860.b, con860.c1, con860[4], con860.p]);
var o860 = new Sub860(5); o860.x = 4; row('class', [o860, o860.x, o860.m(), o860.t, o860.has(o860), o860.has({}), Base860.hid(), Base860.made, Base860.block]);
row('template', same860()); row('template kept', cooked860() === cooked860());
var g860 = gen860(9); g860.next(); g860.next(5); g860.next(6); g860.return(); row('spread', [...gen860(4)]);
row('arguments', sloppy860(1) + ';' + sloppy860(1, 2, { c: 3, d: 4, e: 5 }, [6, 7, 8])); row('strict', strict860(1)); row('eval', evals860());
row('labels', labels860()); row('switch', ['a', 1n, NaN, 3].map(switch860)); row('closures', closures860()); row('line', where860()); row('deep', deep860(500));
row('regexp', 'aXbx1\u00e9\u{1F600}'.replace(/(?<l>[a-z])(?=x)|\u{1F600}/giu, m => '<' + m + '>') + /a+/y.flags); row('bigint', 2n ** 70n + 1n); row('numbers', [0.1 + 0.2, -0 === 0, Object.is(-0, 0), 1e21, 0x1fffffffffffff, 1 / 3]);
row('strings', 'caf\u00e9 \u4e2d\u6587 \u{1F600} \0 \ud800'.length + encodeURIComponent('\u00e9\u4e2d\u{1F600}')); row('optional', con860?.zz?.y ?? 'none'); row('named', fnexpr860() + typeof named860);
row('source', later860.toString() + String(arrow860).length); row('names', [Sub860.name, arrow860.name, tag860.length, sloppy860.length]); row('destructured', (([a, ...b], { length }) => a + b + length)('xyz', 'four'));
row('comma', (1, 2) + (void 0 ?? 3) + (typeof null)); try { ({}).x.y; } catch (e) { row('error', e instanceof TypeError); } finally { row('finally', 1); } var with860 = Function('o', 'with (o) return k')({ k: 'with' }); row('with', with860);
wait860(1).then(v => arrow860(v)).then(v => { row('async', v); done860(); });
var table860 = ['abejqzkxmdwronorwdmxkzqj', 'hilqxgretkdyvuvydktergxq', 'opsxenylarkfcbcfkralynex', 'vwzelufshyrmjijmryhsfule', 'cdglsbmzofytqpqtyfozmbsl', 'jknszitgvmfaxwxafmvgtizs',
'qruzgpanctmhedehmtcnapgz', 'xybgnwhujatolklotajuhwng', 'efinudobqhavsrsvahqbodun', 'lmpubkvixohczyzchoxivkbu', 'stwbircpevojgfgjovepcrib', 'zadipyjwlcvqnmnqvclwjypi',
'ghkpwfqdsjcxutuxcjsdqfwp', 'norwdmxkzqjebabejqzkxmdw', 'uvydktergxqlihilqxgretkd', 'bcfkralynexspopsxenylark', 'ijmryhsfulezwvwzelufshyr', 'pqtyfozmbslgdcdglsbmzofy',
'wxafmvgtizsnkjknszitgvmf', 'dehmtcnapgzurqruzgpanctm', 'klotajuhwngbyxybgnwhujat', 'rsvahqbodunifefinudobqha', 'yzchoxivkbupmlmpubkvixoh', 'fgjovepcribwtstwbircpevo',
'mnqvclwjypidazadipyjwlcv', 'tuxcjsdqfwpkhghkpwfqdsjc', 'abejqzkxmdwronorwdmxkzqj', 'hilqxgretkdyvuvydktergxq', 'opsxenylarkfcbcfkralynex', 'vwzelufshyrmjijmryhsfule',
'cdglsbmzofytqpqtyfozmbsl', 'jknszitgvmfaxwxafmvgtizs', 'qruzgpanctmhedehmtcnapgz', 'xybgnwhujatolklotajuhwng', 'efinudobqhavsrsvahqbodun', 'lmpubkvixohczyzchoxivkbu',
'stwbircpevojgfgjovepcrib', 'zadipyjwlcvqnmnqvclwjypi', 'ghkpwfqdsjcxutuxcjsdqfwp', 'norwdmxkzqjebabejqzkxmdw', 'uvydktergxqlihilqxgretkd', 'bcfkralynexspopsxenylark',
'ijmryhsfulezwvwzelufshyr', 'pqtyfozmbslgdcdglsbmzofy', 'wxafmvgtizsnkjknszitgvmf', 'dehmtcnapgzurqruzgpanctm', 'klotajuhwngbyxybgnwhujat', 'rsvahqbodunifefinudobqha',
'yzchoxivkbupmlmpubkvixoh', 'fgjovepcribwtstwbircpevo', 'mnqvclwjypidazadipyjwlcv', 'tuxcjsdqfwpkhghkpwfqdsjc', 'abejqzkxmdwronorwdmxkzqj', 'hilqxgretkdyvuvydktergxq',
'opsxenylarkfcbcfkralynex', 'vwzelufshyrmjijmryhsfule', 'cdglsbmzofytqpqtyfozmbsl', 'jknszitgvmfaxwxafmvgtizs', 'qruzgpanctmhedehmtcnapgz', 'xybgnwhujatolklotajuhwng',
'efinudobqhavsrsvahqbodun', 'lmpubkvixohczyzchoxivkbu', 'stwbircpevojgfgjovepcrib', 'zadipyjwlcvqnmnqvclwjypi', 'ghkpwfqdsjcxutuxcjsdqfwp', 'norwdmxkzqjebabejqzkxmdw',
'uvydktergxqlihilqxgretkd', 'bcfkralynexspopsxenylark', 'ijmryhsfulezwvwzelufshyr', 'pqtyfozmbslgdcdglsbmzofy', 'wxafmvgtizsnkjknszitgvmf', 'dehmtcnapgzurqruzgpanctm',
'klotajuhwngbyxybgnwhujat', 'rsvahqbodunifefinudobqha', 'yzchoxivkbupmlmpubkvixoh', 'fgjovepcribwtstwbircpevo', 'mnqvclwjypidazadipyjwlcv', 'tuxcjsdqfwpkhghkpwfqdsjc',
'abejqzkxmdwronorwdmxkzqj', 'hilqxgretkdyvuvydktergxq', 'opsxenylarkfcbcfkralynex', 'vwzelufshyrmjijmryhsfule', 'cdglsbmzofytqpqtyfozmbsl', 'jknszitgvmfaxwxafmvgtizs',
'qruzgpanctmhedehmtcnapgz', 'xybgnwhujatolklotajuhwng', 'efinudobqhavsrsvahqbodun', 'lmpubkvixohczyzchoxivkbu', 'stwbircpevojgfgjovepcrib', 'zadipyjwlcvqnmnqvclwjypi',
'ghkpwfqdsjcxutuxcjsdqfwp', 'norwdmxkzqjebabejqzkxmdw', 'uvydktergxqlihilqxgretkd', 'bcfkralynexspopsxenylark', 'ijmryhsfulezwvwzelufshyr', 'pqtyfozmbslgdcdglsbmzofy',
'wxafmvgtizsnkjknszitgvmf', 'dehmtcnapgzurqruzgpanctm', 'klotajuhwngbyxybgnwhujat', 'rsvahqbodunifefinudobqha', 'yzchoxivkbupmlmpubkvixoh', 'fgjovepcribwtstwbircpevo',
'mnqvclwjypidazadipyjwlcv', 'tuxcjsdqfwpkhghkpwfqdsjc', 'abejqzkxmdwronorwdmxkzqj', 'hilqxgretkdyvuvydktergxq', 'opsxenylarkfcbcfkralynex', 'vwzelufshyrmjijmryhsfule',
'cdglsbmzofytqpqtyfozmbsl', 'jknszitgvmfaxwxafmvgtizs', 'qruzgpanctmhedehmtcnapgz', 'xybgnwhujatolklotajuhwng', 'efinudobqhavsrsvahqbodun', 'lmpubkvixohczyzchoxivkbu',
'stwbircpevojgfgjovepcrib', 'zadipyjwlcvqnmnqvclwjypi', 'ghkpwfqdsjcxutuxcjsdqfwp', 'norwdmxkzqjebabejqzkxmdw', 'uvydktergxqlihilqxgretkd', 'bcfkralynexspopsxenylark',
'ijmryhsfulezwvwzelufshyr', 'pqtyfozmbslgdcdglsbmzofy', 'wxafmvgtizsnkjknszitgvmf', 'dehmtcnapgzurqruzgpanctm', 'klotajuhwngbyxybgnwhujat', 'rsvahqbodunifefinudobqha',
'yzchoxivkbupmlmpubkvixoh', 'fgjovepcribwtstwbircpevo', 'mnqvclwjypidazadipyjwlcv', 'tuxcjsdqfwpkhghkpwfqdsjc', 'abejqzkxmdwronorwdmxkzqj', 'hilqxgretkdyvuvydktergxq',
'opsxenylarkfcbcfkralynex', 'vwzelufshyrmjijmryhsfule', 'cdglsbmzofytqpqtyfozmbsl', 'jknszitgvmfaxwxafmvgtizs', 'qruzgpanctmhedehmtcnapgz', 'xybgnwhujatolklotajuhwng',
'efinudobqhavsrsvahqbodun', 'lmpubkvixohczyzchoxivkbu', 'stwbircpevojgfgjovepcrib', 'zadipyjwlcvqnmnqvclwjypi', 'ghkpwfqdsjcxutuxcjsdqfwp', 'norwdmxkzqjebabejqzkxmdw',
'uvydktergxqlihilqxgretkd', 'bcfkralynexspopsxenylark', 'ijmryhsfulezwvwzelufshyr', 'pqtyfozmbslgdcdglsbmzofy', 'wxafmvgtizsnkjknszitgvmf', 'dehmtcnapgzurqruzgpanctm',
'klotajuhwngbyxybgnwhujat', 'rsvahqbodunifefinudobqha', 'yzchoxivkbupmlmpubkvixoh', 'fgjovepcribwtstwbircpevo', 'mnqvclwjypidazadipyjwlcv', 'tuxcjsdqfwpkhghkpwfqdsjc',
'abejqzkxmdwronorwdmxkzqj', 'hilqxgretkdyvuvydktergxq', 'opsxenylarkfcbcfkralynex', 'vwzelufshyrmjijmryhsfule', 'cdglsbmzofytqpqtyfozmbsl', 'jknszitgvmfaxwxafmvgtizs',
'qruzgpanctmhedehmtcnapgz', 'xybgnwhujatolklotajuhwng', 'efinudobqhavsrsvahqbodun', 'lmpubkvixohczyzchoxivkbu', 'stwbircpevojgfgjovepcrib', 'zadipyjwlcvqnmnqvclwjypi',
'ghkpwfqdsjcxutuxcjsdqfwp', 'norwdmxkzqjebabejqzkxmdw', 'uvydktergxqlihilqxgretkd', 'bcfkralynexspopsxenylark', 'ijmryhsfulezwvwzelufshyr', 'pqtyfozmbslgdcdglsbmzofy',
'wxafmvgtizsnkjknszitgvmf', 'dehmtcnapgzurqruzgpanctm', 'klotajuhwngbyxybgnwhujat', 'rsvahqbodunifefinudobqha', 'yzchoxivkbupmlmpubkvixoh', 'fgjovepcribwtstwbircpevo',
'mnqvclwjypidazadipyjwlcv', 'tuxcjsdqfwpkhghkpwfqdsjc', 'abejqzkxmdwronorwdmxkzqj', 'hilqxgretkdyvuvydktergxq', 'opsxenylarkfcbcfkralynex', 'vwzelufshyrmjijmryhsfule',
'cdglsbmzofytqpqtyfozmbsl', 'jknszitgvmfaxwxafmvgtizs', 'qruzgpanctmhedehmtcnapgz', 'xybgnwhujatolklotajuhwng', 'efinudobqhavsrsvahqbodun', 'lmpubkvixohczyzchoxivkbu',
'stwbircpevojgfgjovepcrib', 'zadipyjwlcvqnmnqvclwjypi', 'ghkpwfqdsjcxutuxcjsdqfwp', 'norwdmxkzqjebabejqzkxmdw', 'uvydktergxqlihilqxgretkd', 'bcfkralynexspopsxenylark',
'ijmryhsfulezwvwzelufshyr', 'pqtyfozmbslgdcdglsbmzofy', 'wxafmvgtizsnkjknszitgvmf', 'dehmtcnapgzurqruzgpanctm', 'klotajuhwngbyxybgnwhujat', 'rsvahqbodunifefinudobqha',
'yzchoxivkbupmlmpubkvixoh', 'fgjovepcribwtstwbircpevo', 'mnqvclwjypidazadipyjwlcv', 'tuxcjsdqfwpkhghkpwfqdsjc', 'abejqzkxmdwronorwdmxkzqj', 'hilqxgretkdyvuvydktergxq',
'opsxenylarkfcbcfkralynex', 'vwzelufshyrmjijmryhsfule', 'cdglsbmzofytqpqtyfozmbsl', 'jknszitgvmfaxwxafmvgtizs', 'qruzgpanctmhedehmtcnapgz', 'xybgnwhujatolklotajuhwng',
'efinudobqhavsrsvahqbodun', 'lmpubkvixohczyzchoxivkbu', 'stwbircpevojgfgjovepcrib', 'zadipyjwlcvqnmnqvclwjypi', 'ghkpwfqdsjcxutuxcjsdqfwp', 'norwdmxkzqjebabejqzkxmdw',
'uvydktergxqlihilqxgretkd', 'bcfkralynexspopsxenylark', 'ijmryhsfulezwvwzelufshyr', 'pqtyfozmbslgdcdglsbmzofy', 'wxafmvgtizsnkjknszitgvmf', 'dehmtcnapgzurqruzgpanctm',
'klotajuhwngbyxybgnwhujat', 'rsvahqbodunifefinudobqha', 'yzchoxivkbupmlmpubkvixoh', 'fgjovepcribwtstwbircpevo', 'mnqvclwjypidazadipyjwlcv', 'tuxcjsdqfwpkhghkpwfqdsjc',
'abejqzkxmdwronorwdmxkzqj', 'hilqxgretkdyvuvydktergxq', 'opsxenylarkfcbcfkralynex', 'end'];
row('table', table860.length + table860[table860.length - 2]);
