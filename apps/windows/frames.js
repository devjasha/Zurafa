// The daemon's frames: a four-byte big-endian length, then JSON.
const MAX = 16 * 1024 * 1024;

function encode(msg) {
  const body = Buffer.from(JSON.stringify(msg));
  const head = Buffer.alloc(4);
  head.writeUInt32BE(body.length);
  return Buffer.concat([head, body]);
}

/** A function that takes chunks as they arrive and calls `onMessage` for each whole frame. */
function decoder(onMessage) {
  let parts = [], size = 0;
  return (chunk) => {
    parts.push(chunk);
    size += chunk.length;
    while (size >= 4) {
      if (parts[0].length < 4) parts = [Buffer.concat(parts)];
      const n = parts[0].readUInt32BE(0);
      if (n > MAX) throw new Error('frame too large');
      if (size < 4 + n) return;
      const all = Buffer.concat(parts);
      onMessage(JSON.parse(all.subarray(4, 4 + n).toString()));
      parts = [all.subarray(4 + n)];
      size -= 4 + n;
    }
  };
}

module.exports = { encode, decoder };
