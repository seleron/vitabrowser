log.push('thr');
Promise.resolve().then(function () { log.push('thr-micro'); });
throw new RangeError('from a file');
