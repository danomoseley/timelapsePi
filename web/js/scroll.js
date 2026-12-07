sorted_files=[];
touch = false;

$(document).ready(function() {
  $("body").on("swipeleft",function(){
    loadPreviousPic();
  });
  $("body").on("swiperight",function(){
    loadNextPic();
  });
  $("body").bind("touchstart", function(){
    touch = true;
  }).bind("touchend", function(){
    touch = false;
  });
  $("#date").change(function(){
  	date = $(this).val();
  	getPics(date);
  });
  // time scrubber: drag to any minute of the day; play steps through it
  $("#scrubber").on("input change", function(){
    stopPlay();
    current_index = parseInt($(this).val());
    loadPic(current_index);
  });
  $("#play").click(togglePlay);
  $(document).keydown(function(e) {
    switch(e.which) {
      case 37:
        loadPreviousPic();
      break;
      case 39:
        loadNextPic();
      break;
      case 32:
        togglePlay();
      break;
      default: return;
    }
    e.preventDefault();
  });
  // 'wheel' works in every browser ('mousewheel' never fired in Firefox); one picture per 40 ms
  // at most, so a trackpad's burst of small events doesn't race through the day
  var last_wheel = 0;
  window.addEventListener('wheel', function(e){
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
  });

  const identity_pool_id = 'YOUR_IDENTITY_POOL_ID'
  AWS.config.region = 'us-east-1';
  
  var cognito_identity = new AWS.CognitoIdentity();
  cognito_identity.getId({
    IdentityPoolId: identity_pool_id,
  }, function(err, data) {
    if (err) {
      console.log(err);
    } else {
      var identityId = data.IdentityId;
      console.log("Identity ID:", identityId);
      var credentials = new AWS.CognitoIdentityCredentials({
        IdentityPoolId: identity_pool_id,
        IdentityId: identityId,
      });

      credentials.get(function(err) {
        if (err) {
          console.log(err);
        } else {
          AWS.config.update({
            accessKeyId: credentials.accessKeyId,
            secretAccessKey: credentials.secretAccessKey,
            sessionToken: credentials.sessionToken,
          });
          today_date = parseInt(moment().format('YYMMDD'));
          getPics(today_date);
          getDays();
        }
      });
    }
  });
});

function getDays(ContinuationToken = null) {
  var s3 = new AWS.S3();
  var params = {
    Bucket: "camp.danomoseley.com",
    Prefix: "archive/photo/",
    Delimiter: "/"
  };

  if (ContinuationToken !== null) {
    params['ContinuationToken'] = ContinuationToken
  } else {
    $('#date').find('option').remove();
  }

  s3.listObjectsV2(params, function(err, data) {
   if (err) {
      console.log(err, err.stack);
    } else {
      for (const i in data.CommonPrefixes) {
        date = data.CommonPrefixes[i].Prefix.split("/")[2];
        date_year = date.substring(0,2);
        date_month = date.substring(2,4);
        date_day = date.substring(4);
        $('#date').append('<option value="'+date+'">'+date_month+'/'+date_day+'/'+date_year+'</option>');
      }
      if (data.IsTruncated) {
        getDays(data.NextContinuationToken)
      } else {
        $('#date').val(date).selectmenu("refresh", true);
      }
    }
  });
}

// S3 lists at most 1000 files per request and a day has ~1200 photos, so keep asking until the
// listing is complete. pics_request makes a slow listing for a day no longer selected stop.
var pics_request = 0;
function getPics(date, ContinuationToken = null, files = [], request = ++pics_request) {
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
      return;
    }
    files = files.concat(data.Contents);
    if (data.IsTruncated) {
      getPics(date, data.NextContinuationToken, files, request);
      return;
    }
    stopPlay();
    sorted_files = files;
    $('#scrubber').attr('max', Math.max(sorted_files.length-1, 0));
    if (sorted_files.length == 0) {
      $('#container img').remove();
      $('#time').text('no photos');
      return;
    }
    today_date = moment().format('YYMMDD')
    if (date == today_date) {
      current_index = sorted_files.length-1;
    } else {
      current_index = parseInt(sorted_files.length/2)
    }
    loadCurentPic();
  });
}

function loadCurentPic() {
  loadPic(current_index);
}

function loadNextPic() {
  stopPlay();
  if (current_index < sorted_files.length-1) {
    current_index = current_index + 1;
    loadPic(current_index, loadNextPic);
  }
}

function loadPreviousPic() {
  stopPlay();
  if (current_index > 0) {
    current_index = current_index - 1;
    loadPic(current_index, loadPreviousPic);
  }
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
  playing = false;
  $('#play').text('Play');
}

function picTime(key) {
  return moment(key.split('/').pop().substring(0, 10), 'YYMMDDHHmm').format('MMM D h:mm A');
}

function loadPic(i, callback) {
  if (i >= sorted_files.length) {
    return;
  }
  imgPath = sorted_files[i].Key
  $('#scrubber').val(i);
  $('#time').text(picTime(imgPath));
  $('<img style="max-height:100%;max-width:100%;" src="/'+ imgPath +'">').load(function() {
    // while dragging, pictures can finish loading out of order: only show the one still wanted
    if (i != current_index) {
      return;
    }
    $('#container img').remove();
    $(this).appendTo('#container');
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
    if (touch && callback !== undefined) {
      setTimeout(callback, 17); // 60fps - 1 hour in timelapse per second 
    }
   });
}
