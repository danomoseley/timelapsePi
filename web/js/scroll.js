// Camp archive viewer: one day of the camera's minute-by-minute photos (archive/photo/YYMMDD/
// YYMMDDHHMM.jpg in S3), stepped through with the slider, Play, swipes, the wheel or the arrow keys.
// The URL follows the picture (#YYMMDD-HHMM) so a moment can be bookmarked or shared, and the
// picture can be zoomed and panned; the zoom stays put while stepping, to watch one spot.

var sorted_files = [];
var current_index = 0;
var current_date = null;
var touch = false;

$(document).ready(function() {
  // each touch is its own gesture: steps left over from an earlier swipe can't carry on
  $(document).bind("touchstart", function(){
    touch = true;
    gesture++;
  }).bind("touchend touchcancel", function(e){
    touch = e.originalEvent.touches.length > 0;
    gesture++;
  });
  $("#date").change(function(){
    openDay($(this).val(), null);
  });
  // time scrubber: drag to any minute of the day; play steps through it
  $("#scrubber").on("input change", function(){
    stopPlay();
    current_index = parseInt($(this).val());
    loadPic(current_index);
  });
  $("#play").click(togglePlay);
  $(document).keydown(function(e) {
    if ($(e.target).is('select') || e.ctrlKey || e.metaKey || e.altKey) {
      return;
    }
    switch(e.key) {
      case 'ArrowLeft': loadPreviousPic(); break;
      case 'ArrowRight': loadNextPic(); break;
      case ' ': togglePlay(); break;
      case '+': case '=': zoomBy(1.5); break;
      case '-': zoomBy(1/1.5); break;
      case '0': case 'Escape': resetZoom(); break;
      default: return;
    }
    e.preventDefault();
  });
  // 'wheel' works in every browser ('mousewheel' never fired in Firefox); one picture per 40 ms
  // at most, so a trackpad's burst of small events doesn't race through the day. Ctrl+wheel (and a
  // trackpad pinch, which browsers report as one) zooms instead.
  var last_wheel = 0;
  window.addEventListener('wheel', function(e){
    if (e.ctrlKey) {
      e.preventDefault();  // not the browser's page zoom
      var p = stagePoint(e.clientX, e.clientY);
      zoomAt(p.x, p.y, view.s * Math.exp(-e.deltaY * 0.01));
      return;
    }
    var now = Date.now();
    if (e.deltaY == 0 || now - last_wheel < 40) {
      return;
    }
    last_wheel = now;
    if (e.deltaY < 0) {
      loadNextPic();
    } else {
      loadPreviousPic();
    }
  }, {passive: false});
  $(window).on('hashchange', function(){
    var want = parseHash();
    if (want) {
      openDay(want.date, want.time);
    }
  });
  $(window).on('resize', function(){ applyView(); });
  bindZoom();

  const identity_pool_id = 'YOUR_IDENTITY_POOL_ID'
  AWS.config.region = 'us-east-1';

  var cognito_identity = new AWS.CognitoIdentity();
  cognito_identity.getId({
    IdentityPoolId: identity_pool_id,
  }, function(err, data) {
    if (err) {
      console.log(err);
      showMessage("Couldn't connect to the archive");
    } else {
      var identityId = data.IdentityId;
      var credentials = new AWS.CognitoIdentityCredentials({
        IdentityPoolId: identity_pool_id,
        IdentityId: identityId,
      });

      credentials.get(function(err) {
        if (err) {
          console.log(err);
          showMessage("Couldn't connect to the archive");
        } else {
          AWS.config.update({
            accessKeyId: credentials.accessKeyId,
            secretAccessKey: credentials.secretAccessKey,
            sessionToken: credentials.sessionToken,
          });
          var want = parseHash();
          openDay(want ? want.date : moment().format('YYMMDD'), want ? want.time : null);
          getDays();
        }
      });
    }
  });
});

// ---- shareable links: #YYMMDD-HHMM (or just #YYMMDD) ----

function parseHash() {
  var m = /^#(\d{6})(?:-(\d{4}))?$/.exec(window.location.hash);
  return m ? {date: m[1], time: m[2] || null} : null;
}

// Keep the address bar on the picture shown. replaceState, so the back button doesn't walk
// through every minute; only once the picture settles (browsers limit how often it may be called).
var hash_timer = null;
function updateHash() {
  clearTimeout(hash_timer);
  hash_timer = setTimeout(function() {
    if (playing || sorted_files.length == 0) {
      return;
    }
    var name = keyName(sorted_files[current_index].Key);
    var hash = '#' + name.substring(0, 6) + '-' + name.substring(6, 10);
    if (window.location.hash != hash) {
      history.replaceState(null, '', hash);
    }
  }, 300);
}

function keyName(key) {
  return key.split('/').pop();
}

// ---- days and photos ----

function openDay(date, time) {
  if (date == current_date && sorted_files.length > 0) {
    if (time) {
      stopPlay();
      current_index = indexForTime(time);
      loadPic(current_index);
    }
    return;
  }
  current_date = date;
  if ($('#date option[value="' + date + '"]').length) {
    $('#date').val(date);
  }
  getPics(date, time);
}

function getDays(ContinuationToken = null, days = []) {
  var s3 = new AWS.S3();
  var params = {
    Bucket: "camp.danomoseley.com",
    Prefix: "archive/photo/",
    Delimiter: "/"
  };
  if (ContinuationToken !== null) {
    params['ContinuationToken'] = ContinuationToken
  }
  s3.listObjectsV2(params, function(err, data) {
    if (err) {
      console.log(err, err.stack);
      return;
    }
    for (const i in data.CommonPrefixes) {
      days.push(data.CommonPrefixes[i].Prefix.split("/")[2]);
    }
    if (data.IsTruncated) {
      getDays(data.NextContinuationToken, days);
      return;
    }
    var select = $('#date').empty();
    days.forEach(function(d) {
      select.append($('<option>').val(d).text(moment(d, 'YYMMDD').format('ddd MMM D, YYYY')));
    });
    // a linked day that's no longer in the archive still shows in the list, with its "no photos"
    if (current_date && days.indexOf(current_date) < 0) {
      select.append($('<option>').val(current_date).text(moment(current_date, 'YYMMDD').format('ddd MMM D, YYYY')));
    }
    select.val(current_date);
  });
}

// S3 lists at most 1000 files per request, so keep asking until the listing is complete.
// pics_request makes a slow listing for a day no longer selected stop.
var pics_request = 0;
function getPics(date, time, ContinuationToken = null, files = [], request = ++pics_request) {
  if (ContinuationToken === null) {
    stopPlay();
    showMessage('Loading…');
  }
  var s3 = new AWS.S3();
  var params = {
    Bucket: "camp.danomoseley.com",
    Prefix: "archive/photo/"+date+"/"
  };
  if (ContinuationToken !== null) {
    params['ContinuationToken'] = ContinuationToken
  }
  s3.listObjectsV2(params, function(err, data) {
    if (request != pics_request) {
      return;
    }
    if (err) {
      console.log(err, err.stack);
      showMessage("Couldn't list the photos");
      return;
    }
    files = files.concat(data.Contents);
    if (data.IsTruncated) {
      getPics(date, time, data.NextContinuationToken, files, request);
      return;
    }
    stopPlay();
    sorted_files = files;
    $('#scrubber').attr('max', Math.max(sorted_files.length-1, 0));
    if (sorted_files.length == 0) {
      $('#pic').hide();
      $('#time').text('');
      showMessage('No photos for ' + moment(date, 'YYMMDD').format('MMM D, YYYY'));
      return;
    }
    if (time) {
      current_index = indexForTime(time);
    } else if (date == moment().format('YYMMDD')) {
      current_index = sorted_files.length-1;
    } else {
      current_index = parseInt(sorted_files.length/2)
    }
    loadPic(current_index);
  });
}

// the first photo at or after HHMM (the last one if the day ended earlier)
function indexForTime(time) {
  for (var i = 0; i < sorted_files.length; i++) {
    if (keyName(sorted_files[i].Key).substring(6, 10) >= time) {
      return i;
    }
  }
  return sorted_files.length - 1;
}

function showMessage(text) {
  $('#msg').text(text).toggle(text != '');
}

// Swipe to step one photo; keep the finger down after swiping to keep going that way, one photo
// every HOLD_STEP_MS once it has loaded.
var gesture = 0;
var HOLD_STEP_MS = 50;

function step(dir, g) {
  stopPlay();
  var next = current_index + dir;
  if (next < 0 || next >= sorted_files.length) {
    return;
  }
  current_index = next;
  loadPic(current_index, function() {
    if (touch && g == gesture) {
      setTimeout(function() {
        if (touch && g == gesture) {
          step(dir, g);
        }
      }, HOLD_STEP_MS);
    }
  });
}

function loadNextPic() {
  step(1, -1);  // -1: never the current gesture, so one step only
}

function loadPreviousPic() {
  step(-1, -1);
}

// Play: one picture after another, each as soon as the previous one has loaded (at most ~12 a
// second, about 12 minutes of the day per second).
var playing = false;
function togglePlay() {
  if (playing) {
    stopPlay();
  } else if (sorted_files.length > 0) {
    if (current_index >= sorted_files.length-1) {
      current_index = 0;
    }
    playing = true;
    $('#play').text('Pause');
    loadPic(current_index);
  }
}

function stopPlay() {
  if (playing) {
    playing = false;
    $('#play').text('Play');
    updateHash();
  }
}

function picTime(key) {
  return moment(keyName(key).substring(0, 10), 'YYMMDDHHmm').format('h:mm A');  // the day is in the menu
}

function loadPic(i, callback) {
  if (i >= sorted_files.length) {
    return;
  }
  var imgPath = sorted_files[i].Key
  $('#scrubber').val(i);
  $('#time').text(picTime(imgPath));
  updateHash();
  // Load off-screen, then show it in the one #pic element. The element is never replaced: a touch
  // that started on a replaced element never reports the finger lifting, so holds never ended.
  var src = '/' + imgPath;
  $(new Image()).load(function() {
    // while dragging, pictures can finish loading out of order: only show the one still wanted
    if (i != current_index) {
      return;
    }
    $('#pic').attr('src', src).show();
    showMessage('');
    for (var k = 1; k <= 5 && i+k < sorted_files.length; k++) {
      new Image().src = '/' + sorted_files[i+k].Key;  // warm the cache for scrubbing and play
    }
    if (playing) {
      if (current_index < sorted_files.length-1) {
        setTimeout(function() {
          if (playing) {
            current_index = current_index + 1;
            loadPic(current_index);
          }
        }, 80);
      } else {
        stopPlay();
      }
      return;
    }
    if (callback !== undefined) {
      callback();
    }
  }).attr('src', src);
}

// ---- zoom and pan ----
// #pic fills #stage (object-fit: contain) and is moved with transform: translate(x,y) scale(s).
// Touch: pinch to zoom, double-tap to zoom in or out, drag to pan when zoomed (swipes step
// pictures only when not zoomed). Mouse: double-click, ctrl+wheel or trackpad pinch, drag.

var view = {s: 1, x: 0, y: 0};

function stagePoint(clientX, clientY) {
  var r = document.getElementById('stage').getBoundingClientRect();
  return {x: clientX - r.left, y: clientY - r.top};
}

// where the photo sits inside #stage at scale 1
function fitBox() {
  var stage = document.getElementById('stage'), pic = document.getElementById('pic');
  var W = stage.clientWidth, H = stage.clientHeight;
  var iw = pic.naturalWidth || 2304, ih = pic.naturalHeight || 1536;
  var fit = Math.min(W / iw, H / ih);
  return {W: W, H: H, fit: fit, w: iw * fit, h: ih * fit, ox: (W - iw * fit) / 2, oy: (H - ih * fit) / 2};
}

function maxScale(b) {
  return Math.max(2, 3 / b.fit);  // up to 3 screen pixels per photo pixel
}

// keep the photo covering the stage (or centred when smaller than it) and redraw
function applyView() {
  var b = fitBox();
  view.s = Math.min(Math.max(view.s, 1), maxScale(b));
  if (view.s < 1.01) {
    view = {s: 1, x: 0, y: 0};
  } else {
    var clamp = function(t, size, off, stageSize) {
      var lo = stageSize - view.s * (off + size), hi = -view.s * off;
      return view.s * size <= stageSize ? (stageSize - view.s * size) / 2 - view.s * off : Math.min(hi, Math.max(lo, t));
    };
    view.x = clamp(view.x, b.w, b.ox, b.W);
    view.y = clamp(view.y, b.h, b.oy, b.H);
  }
  $('#pic').css('transform', 'translate(' + view.x + 'px,' + view.y + 'px) scale(' + view.s + ')');
  $('#stage').toggleClass('zoomed', view.s > 1);
}

// zoom to scale s keeping the stage point (px, py) still
function zoomAt(px, py, s) {
  s = Math.min(Math.max(s, 1), maxScale(fitBox()));
  view.x = px - (px - view.x) * (s / view.s);
  view.y = py - (py - view.y) * (s / view.s);
  view.s = s;
  applyView();
}

function zoomBy(f) {
  var b = fitBox();
  zoomAt(b.W / 2, b.H / 2, view.s * f);
}

function resetZoom() {
  view = {s: 1, x: 0, y: 0};
  applyView();
}

// double-click/tap: zoom in to actual photo pixels (at least 2x) there, or back out
function toggleZoom(px, py) {
  if (view.s > 1) {
    resetZoom();
  } else {
    zoomAt(px, py, Math.max(2, 1 / fitBox().fit));
  }
}

function bindZoom() {
  var stage = document.getElementById('stage');
  $('#unzoom').on('click', resetZoom).on('mousedown touchstart', function(e){ e.stopPropagation(); });

  // mouse
  var last_touch = 0;  // some phones also send a dblclick for a double-tap: don't toggle twice
  stage.addEventListener('dblclick', function(e) {
    if (Date.now() - last_touch < 800) {
      return;
    }
    var p = stagePoint(e.clientX, e.clientY);
    toggleZoom(p.x, p.y);
  });
  var drag = null;
  stage.addEventListener('mousedown', function(e) {
    if (e.button != 0 || view.s <= 1) {
      return;
    }
    drag = {x: e.clientX - view.x, y: e.clientY - view.y};
    $('#stage').addClass('dragging');
    e.preventDefault();
  });
  window.addEventListener('mousemove', function(e) {
    if (drag) {
      view.x = e.clientX - drag.x;
      view.y = e.clientY - drag.y;
      applyView();
    }
  });
  window.addEventListener('mouseup', function() {
    drag = null;
    $('#stage').removeClass('dragging');
  });

  // touch
  var t = null, last_tap = null;
  var dist = function(a, b) { return Math.hypot(a.clientX - b.clientX, a.clientY - b.clientY); };
  var mid = function(a, b) { return stagePoint((a.clientX + b.clientX) / 2, (a.clientY + b.clientY) / 2); };
  var begin = function(e) {
    var ts = e.touches;
    if (ts.length >= 2) {
      var m = mid(ts[0], ts[1]);
      t = {pinch: true, d: dist(ts[0], ts[1]), s: view.s, cx: (m.x - view.x) / view.s, cy: (m.y - view.y) / view.s};
    } else if (ts.length == 1) {
      t = {pinch: false, x: ts[0].clientX, y: ts[0].clientY, vx: view.x, vy: view.y,
           time: Date.now(), moved: false, swiped: false};
    } else {
      t = null;
    }
  };
  stage.addEventListener('touchstart', function(e) {
    begin(e);
  }, {passive: true});
  stage.addEventListener('touchmove', function(e) {
    e.preventDefault();
    if (!t) {
      return;
    }
    var ts = e.touches;
    if (t.pinch && ts.length >= 2) {
      var s = Math.min(Math.max(t.s * dist(ts[0], ts[1]) / t.d, 1), maxScale(fitBox()));
      var m = mid(ts[0], ts[1]);
      view.s = s;
      view.x = m.x - t.cx * s;  // the photo point first under the fingers stays under them
      view.y = m.y - t.cy * s;
      applyView();
      return;
    }
    if (t.pinch) {
      return;
    }
    var dx = ts[0].clientX - t.x, dy = ts[0].clientY - t.y;
    if (Math.abs(dx) > 10 || Math.abs(dy) > 10) {
      t.moved = true;
    }
    if (view.s > 1) {
      view.x = t.vx + dx;
      view.y = t.vy + dy;
      applyView();
    } else if (!t.swiped && Math.abs(dx) > 30 && Math.abs(dy) < 75 && Date.now() - t.time < 1000) {
      // a swipe: one picture, more while the finger stays down (finger to the left = back)
      t.swiped = true;
      step(dx < 0 ? -1 : 1, gesture);
    }
  }, {passive: false});
  stage.addEventListener('touchend', function(e) {
    last_touch = Date.now();
    if (t && !t.pinch && !t.moved && e.touches.length == 0 && Date.now() - t.time < 300) {
      var p = stagePoint(t.x, t.y);
      if (last_tap && Date.now() - last_tap.time < 350 && Math.hypot(p.x - last_tap.x, p.y - last_tap.y) < 40) {
        toggleZoom(p.x, p.y);
        last_tap = null;
      } else {
        last_tap = {x: p.x, y: p.y, time: Date.now()};
      }
    }
    begin(e);  // a finger left after a pinch carries on as a pan
    if (t && !t.pinch) {
      t.moved = true;  // ...not as a tap
    }
  });
  stage.addEventListener('touchcancel', function() {
    t = null;
  });
}
