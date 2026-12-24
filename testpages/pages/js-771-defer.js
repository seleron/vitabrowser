/* a deferred script: the page is parsed, DOMContentLoaded is still to come */
S.defer = document.readyState;
S.order.push('defer');
S.cs = document.currentScript && document.currentScript.id;
S.w = $('a').offsetWidth; S.h = $('a').offsetHeight;
S.sheet = $('b').offsetWidth;
S.top = $('b').offsetTop - $('a').offsetTop;
S.rect = $('a').getBoundingClientRect().height;
S.text = $('t').offsetWidth;
S.bodyw = document.body.clientWidth;
$('a').style.width = '120px';
S.changed = $('a').offsetWidth;
var n = document.createElement('div');
n.id = 'n'; n.style.cssText = 'width:77px;height:11px';
$('c').appendChild(n);
S.added = n.offsetWidth + 'x' + n.offsetHeight + ' ' + $('c').offsetHeight;
var st = document.createElement('style');
st.textContent = '#b{width:66px}';
document.head.appendChild(st);
S.style = $('b').offsetWidth;
$('gone').remove();
S.gone = $('b').offsetTop - $('a').offsetTop;
S.none = $('hid').offsetWidth + ' ' + $('hid').getClientRects().length;
$('hid').style.display = 'block';
S.shown = $('hid').offsetHeight;
$('in').value = 'kept';
S.input = $('in').offsetWidth;
S.scroll = $('sc').scrollHeight;
$('sc').scrollTop = 30; S.scrolled = $('sc').scrollTop;
/* the way libraries wait for the page */
if (document.readyState !== 'loading')
	setTimeout(function () { S.timer = $('a').offsetWidth + ' ' + n.offsetWidth; S.order.push('timer'); }, 0);
/* a script and a sheet of its own */
var s = document.createElement('script');
s.src = 'js-771-late.js';
document.head.appendChild(s);
var l = document.createElement('link');
l.rel = 'stylesheet'; l.href = 'js-771-late.css';
l.onload = function () { S.link = $('d').offsetWidth; };
document.head.appendChild(l);
$('last').style.height = '19px';	/* not measured: is it in the first picture's boxes? */
