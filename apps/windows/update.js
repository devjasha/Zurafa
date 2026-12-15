// Update feeds are signed with the release key (scripts/package-windows.sh); the app downloads only what it signed.
// The feed's own sha512 can't vouch for itself: whoever edits the feed could change both it and the URL.
const crypto = require('crypto');

const KEY = `-----BEGIN PUBLIC KEY-----
MCowBQYDK2VwAyEAy1m/ELw9hWcz4yFbGuhy50RDfe+qg32bGCHFZP1EKfA=
-----END PUBLIC KEY-----`;
const RELEASES = 'https://github.com/devjasha/Zurafa/releases/download/';

/** What the release key signs: the version, then each file's URL and sha512, a line each. */
const signedText = (info) => [info.version, ...(info.files || []).flatMap((f) => [f.url, f.sha512])].join('\n');

/** Whether a feed's update came from the release key and downloads only from this repo's GitHub releases. */
function trusted(info, key = KEY) {
  const files = info?.files || [];
  if (!files.length || !files.every((f) => typeof f.url === 'string' && f.url.startsWith(RELEASES) && !f.url.includes('..'))) return false;
  try {
    return crypto.verify(null, Buffer.from(signedText(info)), key, Buffer.from(String(info.signature), 'base64'));
  } catch {
    return false;
  }
}

/** The website's signed feed for this OS and CPU (scripts/package-windows.sh, package-linux.sh); none for the Mac, which has its own. */
const FEEDS = { win32: 'windows', linux: 'linux' };
const feedURL = (platform, arch) => (FEEDS[platform] ? `https://zurafa-website.vercel.app/${FEEDS[platform]}/${arch}/` : null);

module.exports = { trusted, signedText, feedURL };
