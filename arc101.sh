#!/bin/bash
# ARC101 - Monitor and Manage Google Cloud Resources: Challenge Lab
# Run with: bash arc101.sh  (it will ask for topic, second user and your email)

export PROJECT_ID=$(gcloud config get-value project)
export PROJECT_NUMBER=$(gcloud projects describe $PROJECT_ID --format='value(projectNumber)')
read -p "Enter Region from the lab page (e.g. us-west1): " REGION
export REGION
export BUCKET=travel-bucket-$PROJECT_ID
read -p "Enter Cloud Function Name from the lab page (e.g. travel-thumbnail-creator): " FUNCTION
export FUNCTION
read -p "Enter Topic Name (from lab page, e.g. travel-topic-856): " TOPIC
read -p "Enter second user email (student-xx-...@qwiklabs.net): " USER2
read -p "Enter your personal email for alerts: " EMAIL
export TOPIC USER2 EMAIL

gcloud services enable cloudfunctions.googleapis.com run.googleapis.com eventarc.googleapis.com \
  cloudbuild.googleapis.com artifactregistry.googleapis.com pubsub.googleapis.com \
  storage.googleapis.com monitoring.googleapis.com

# Task 1: bucket + Storage Object Viewer for second user
gcloud storage buckets create gs://$BUCKET --location=$REGION
if ! gcloud storage buckets describe gs://$BUCKET >/dev/null 2>&1; then
  echo "ERROR: bucket gs://$BUCKET could not be created. Check the region on the lab page and rerun."
  exit 1
fi
gcloud projects add-iam-policy-binding $PROJECT_ID --member=user:$USER2 --role=roles/storage.objectViewer

# Task 2: Pub/Sub topic
gcloud pubsub topics create $TOPIC

# Make sure the Storage and Eventarc service agents exist in a fresh project
gcloud storage service-agent --project=$PROJECT_ID
gcloud beta services identity create --service=eventarc.googleapis.com --project=$PROJECT_ID
gcloud beta services identity create --service=pubsub.googleapis.com --project=$PROJECT_ID

# Service-account roles the storage trigger needs (these were the blockers)
gcloud projects add-iam-policy-binding $PROJECT_ID \
  --member=serviceAccount:service-$PROJECT_NUMBER@gs-project-accounts.iam.gserviceaccount.com \
  --role=roles/pubsub.publisher
gcloud projects add-iam-policy-binding $PROJECT_ID \
  --member=serviceAccount:service-$PROJECT_NUMBER@gcp-sa-eventarc.iam.gserviceaccount.com \
  --role=roles/eventarc.serviceAgent
gcloud projects add-iam-policy-binding $PROJECT_ID \
  --member=serviceAccount:$PROJECT_NUMBER-compute@developer.gserviceaccount.com \
  --role=roles/eventarc.eventReceiver
echo "Waiting 90s for IAM to propagate..."; sleep 90

# Task 3: function source
mkdir -p ~/thumb && cd ~/thumb
cat > index.js <<'EOF'
/* globals exports, require */
//jshint strict: false
//jshint esversion: 6
"use strict";
const crc32 = require("fast-crc32c");
const { Storage } = require('@google-cloud/storage');
const gcs = new Storage();
const { PubSub } = require('@google-cloud/pubsub');
const imagemagick = require("imagemagick-stream");

exports.thumbnail = (event, context) => {
  const fileName = event.name;
  const bucketName = event.bucket;
  const size = "64x64"
  const bucket = gcs.bucket(bucketName);
  const topicName = "TOPIC_PLACEHOLDER";
  const pubsub = new PubSub();
  if ( fileName.search("64x64_thumbnail") == -1 ){
    var filename_split = fileName.split('.');
    var filename_ext = filename_split[filename_split.length - 1];
    var filename_without_ext = fileName.substring(0, fileName.length - filename_ext.length );
    if (filename_ext.toLowerCase() == 'png' || filename_ext.toLowerCase() == 'jpg'){
      console.log(`Processing Original: gs://${bucketName}/${fileName}`);
      const gcsObject = bucket.file(fileName);
      let newFilename = filename_without_ext + size + '_thumbnail.' + filename_ext;
      let gcsNewObject = bucket.file(newFilename);
      let srcStream = gcsObject.createReadStream();
      let dstStream = gcsNewObject.createWriteStream();
      let resize = imagemagick().resize(size).quality(90);
      srcStream.pipe(resize).pipe(dstStream);
      return new Promise((resolve, reject) => {
        dstStream
          .on("error", (err) => {
            console.log(`Error: ${err}`);
            reject(err);
          })
          .on("finish", () => {
            console.log(`Success: ${fileName} → ${newFilename}`);
              gcsNewObject.setMetadata(
              {
                contentType: 'image/'+ filename_ext.toLowerCase()
              }, function(err, apiResponse) {});
              pubsub
                .topic(topicName)
                .publisher()
                .publish(Buffer.from(newFilename))
                .then(messageId => {
                  console.log(`Message ${messageId} published.`);
                })
                .catch(err => {
                  console.error('ERROR:', err);
                });
          });
      });
    }
    else {
      console.log(`gs://${bucketName}/${fileName} is not an image I can handle`);
    }
  }
  else {
    console.log(`gs://${bucketName}/${fileName} already has a thumbnail`);
  }
};
EOF
sed -i "s/TOPIC_PLACEHOLDER/$TOPIC/" index.js

cat > package.json <<'EOF'
{
  "name": "thumbnails",
  "version": "1.0.0",
  "description": "Create Thumbnail of uploaded image",
  "scripts": {
    "start": "node index.js"
  },
  "dependencies": {
    "@google-cloud/pubsub": "^2.0.0",
    "@google-cloud/storage": "^5.0.0",
    "fast-crc32c": "1.0.4",
    "imagemagick-stream": "4.1.1"
  },
  "devDependencies": {},
  "engines": {
    "node": ">=4.3.2"
  }
}
EOF

# Deploy (retries while IAM is still propagating)
for i in 1 2 3 4 5; do
  gcloud functions deploy $FUNCTION --gen2 --runtime=nodejs22 --region=$REGION \
    --source=. --entry-point=thumbnail --trigger-bucket=$BUCKET --quiet && break
  echo "Deploy failed (attempt $i of 5), retrying in 30s..."; sleep 30
done

# Upload test image AFTER the function exists
curl -s -o travel.jpg https://storage.googleapis.com/cloud-training/arc101/travel.jpg
gcloud storage cp travel.jpg gs://$BUCKET

# Task 4: email channel + alert policy
CHANNEL=$(gcloud beta monitoring channels create --display-name="Personal Email" \
  --type=email --channel-labels=email_address=$EMAIL --format='value(name)')

cat > ~/policy.json <<EOF
{
  "displayName": "Active Cloud Run Function Instances",
  "combiner": "OR",
  "conditions": [{
    "displayName": "Active instances above 0",
    "conditionThreshold": {
      "filter": "resource.type = \"cloud_function\" AND metric.type = \"cloudfunctions.googleapis.com/function/active_instances\"",
      "comparison": "COMPARISON_GT",
      "thresholdValue": 0,
      "duration": "0s",
      "aggregations": [{"alignmentPeriod": "60s", "perSeriesAligner": "ALIGN_MEAN"}]
    }
  }],
  "notificationChannels": ["$CHANNEL"]
}
EOF
gcloud alpha monitoring policies create --policy-from-file=$HOME/policy.json

echo "Done. Check progress on all four tasks."
