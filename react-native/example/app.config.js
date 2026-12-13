// Firebase's file for this app (google-services.json) is yours, from your own Firebase project, and stays out of git.
// The README says how to get it. Without it the app still builds, but cannot get a push token.
const fs = require('fs');
const path = require('path');

module.exports = ({ config }) => {
  const firebase = path.join(__dirname, 'google-services.json');
  if (fs.existsSync(firebase)) {
    config.android = { ...config.android, googleServicesFile: './google-services.json' };
  }
  return config;
};
