(function () {
  if (window.__vdSniffer) return;
  window.__vdSniffer = true;

  function post(payload) {
    try {
      window.webkit.messageHandlers.vd.postMessage({ type: 'detect', payload: payload });
    } catch (e) {}
  }

  function kindFor(url) {
    var clean = url.split('?')[0].toLowerCase();
    if (clean.indexOf('.m3u8') !== -1) return 'hls';
    if (clean.indexOf('.mp4') !== -1 || clean.indexOf('.webm') !== -1 || clean.indexOf('.mov') !== -1) return 'video';
    return 'page';
  }

  var seen = Object.create(null);

  function report(url, kind, title) {
    if (!url || seen[url]) return;
    seen[url] = true;
    var payload = { url: url, kind: kind || kindFor(url) };
    if (title) payload.title = title;
    post(payload);
  }

  function collect() {
    var title = document.title;
    var locationHref = (window.location && window.location.href) ? window.location.href : '';
    var videos = document.querySelectorAll('video');
    for (var i = 0; i < videos.length; i++) {
      var video = videos[i];
      var src = video.currentSrc || video.src;
      // YouTube serves media through blob: URLs (MSE + MediaSource), which are
      // not fetchable/analyzable as real streams. Fall back to the page URL so
      // the downloader gets a real, analyzable target (e.g. youtube.com/watch?v=…).
      if (src && src.indexOf('blob:') === 0) src = locationHref;
      if (src) report(src, kindFor(src), title);
      var sources = video.querySelectorAll('source');
      for (var j = 0; j < sources.length; j++) {
        var s = sources[j];
        if (s.src) {
          var t = (s.type || '').toLowerCase();
          var ssrc = s.src.indexOf('blob:') === 0 ? locationHref : s.src;
          report(ssrc, t.indexOf('mpegurl') !== -1 ? 'hls' : kindFor(ssrc), title);
        }
      }
    }
    try {
      var entries = performance.getEntriesByType('resource');
      for (var k = 0; k < entries.length; k++) {
        var name = entries[k].name;
        var kind = kindFor(name);
        if (kind !== 'page') report(name, kind, title);
      }
    } catch (e) {}
  }

  var timer = null;
  function schedule() {
    if (timer) return;
    timer = setTimeout(function () {
      timer = null;
      collect();
    }, 400);
  }

  try {
    new MutationObserver(schedule).observe(document.documentElement, {
      childList: true,
      subtree: true,
    });
  } catch (e) {}
  document.addEventListener('play', schedule, true);
  window.addEventListener('load', schedule);
  schedule();

  // Any touch inside the page tucks the native nav rail (throttled; the
  // > handle slides it back out). Same contract as the Expo shell.
  var lastInteract = 0;
  function interactPing() {
    var now = Date.now();
    if (now - lastInteract < 400) return;
    lastInteract = now;
    try {
      window.webkit.messageHandlers.vd.postMessage({ type: 'interact' });
    } catch (e) {}
  }
  ['touchstart', 'mousedown', 'wheel'].forEach(function (ev) {
    window.addEventListener(ev, interactPing, { passive: true, capture: true });
  });
})();
