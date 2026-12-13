// Firebase's file for this app (google-services.json) is yours, from your own Firebase project, and stays out of git.
// The README says how to get it. Without it the app still builds, but cannot get a push token. With it, the app takes
// the package name you registered in Firebase, so the two always match.
const fs = require('fs');
const path = require('path');

module.exports = ({ config }) => {
  const firebase = path.join(__dirname, 'google-services.json');
  if (fs.existsSync(firebase)) {
    const clients = JSON.parse(fs.readFileSync(firebase, 'utf8')).client ?? [];
    const registered = clients.map((c) => c.client_info?.android_client_info?.package_name).filter(Boolean);
    const android = { ...config.android, googleServicesFile: './google-services.json' };
    if (registered.length && !registered.includes(android.package)) android.package = registered[0];
    config.android = android;
  }
  return config;
};
