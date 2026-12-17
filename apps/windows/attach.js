// Attaching files to a chat: the main process reads them, never the page (see main.js's attach-* handlers).
const fs = require('fs');
const path = require('path');

const MAX = 11 * 1024 * 1024; // the daemon's limit: base64 of more doesn't fit one frame
const MANY = 10;
const OWN = 1e9; // ids of the main process's own requests to the daemon; the page's stay below

/** Reads up to 10 files a drop or the picker named: plain files only, each checked for size before it is read.
 *  `too` ends the over-11-MB message ("to attach", "to send to HOST"). Gives `{file, name, data}` or `{file, name, error}` each. */
async function readFiles(files, too) {
  return Promise.all(files.map(async (file, i) => {
    const name = path.basename(file);
    if (i >= MANY) return { file, name, error: `${name}: at most ${MANY} files at once` };
    try {
      const st = await fs.promises.lstat(file);
      if (!st.isFile()) return { file, name, error: `${name} is not a file` };
      const big = { file, name, error: `${name} is over 11 MB, too large ${too}` };
      if (st.size > MAX) return big;
      const data = await fs.promises.readFile(file);
      return data.length > MAX ? big : { file, name, data };
    } catch (e) {
      return { file, name, error: `${name}: ${e.code === 'ENOENT' ? 'not found' : e.message}` };
    }
  }));
}

/** A path an agent reads as typed after `@`: no spaces and only ASCII, else the file is copied under a safe name. */
const plainPath = (p) => /^[\x21-\x7e]+$/.test(p);

/** The page may ask for the clipboard's image at any time: at most once in 500 ms and 10 times a minute,
 *  since each one can write 11 MB to a temp folder. */
function gate(now = Date.now) {
  const times = [];
  return () => {
    const t = now();
    while (times.length && t - times[0] > 60000) times.shift();
    if (times.length >= 10 || (times.length && t - times[times.length - 1] < 500)) return false;
    times.push(t);
    return true;
  };
}

/** The main process's own requests to the daemon, numbered from 1e9 so their replies never reach the page. */
function asks(write) {
  let next = OWN;
  const waiting = new Map();
  return {
    ask: (msg) => new Promise((resolve, reject) => {
      const id = next++;
      waiting.set(id, { resolve, reject });
      if (!write({ ...msg, id })) { waiting.delete(id); reject(new Error('Not connected to the Zurafa server')); }
    }),
    /** True when `msg` answers one of these: then it is handled here and not passed on. */
    take: (msg) => {
      const w = waiting.get(msg?.id);
      if (w) { waiting.delete(msg.id); if (msg.type === 'error') w.reject(new Error(msg.message)); else w.resolve(msg); }
      return !!w || msg?.id >= OWN;
    },
    drop: () => { for (const w of waiting.values()) w.reject(new Error('Lost the Zurafa server')); waiting.clear(); },
  };
}

module.exports = { MAX, OWN, readFiles, plainPath, gate, asks };
