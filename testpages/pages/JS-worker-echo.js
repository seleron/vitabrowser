/* Unit 682: http worker script for JS-worker.html (check 11). */
onmessage = function (e) {
	postMessage({ echo: e.data, from: 'http-worker' });
};
