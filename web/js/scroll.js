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
  $(document).keydown(function(e) {
    switch(e.which) {
      case 37:
        loadPreviousPic();
      break;
      case 39:
        loadNextPic();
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
    sorted_files = files;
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
  if (current_index < sorted_files.length-1) {
    current_index = current_index + 1;
    loadPic(current_index, loadNextPic);
  }
}

function loadPreviousPic() {
  if (current_index > 0) {
    current_index = current_index - 1;
    loadPic(current_index, loadPreviousPic);
  }
}

function loadPic(i, callback) {
  imgPath = sorted_files[i].Key
  $('<img style="max-height:100%;" src="/'+ imgPath +'">').load(function() {
    $('#container img').remove();
    $(this).appendTo('#container');
    if (touch && callback !== undefined) {
      setTimeout(callback, 17); // 60fps - 1 hour in timelapse per second 
    }
   });
}
