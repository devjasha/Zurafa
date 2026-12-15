// An AppImage runs from a /tmp/.mount_* folder that vanishes when the app quits and moves on every launch,
// but the daemon it starts outlives it. So the daemon, CLI and remote binaries run from a copy that stays.
const fs = require('fs');
const path = require('path');

/** Copies RESOURCES/{bin,Resources/remote} to ~/.zurafa/app/VERSION once, and returns the bin folder to run from. */
function copyOut(resources, home, version) {
  const to = path.join(home, '.zurafa', 'app', version);
  const bin = path.join(to, 'bin');
  if (fs.existsSync(to)) return bin;
  // Copied aside and renamed into place, so a half copy is never run and two launches don't mix.
  const tmp = `${to}.${process.pid}.tmp`;
  try {
    fs.cpSync(path.join(resources, 'bin'), path.join(tmp, 'bin'), { recursive: true });
    fs.cpSync(path.join(resources, 'Resources', 'remote'), path.join(tmp, 'Resources', 'remote'), { recursive: true });
    fs.renameSync(tmp, to);
  } catch {
    fs.rmSync(tmp, { recursive: true, force: true });
    // Another launch got there first, or the disk refused: then run from the mount, as before.
    if (!fs.existsSync(to)) return path.join(resources, 'bin');
  }
  return bin;
}

module.exports = { copyOut };
