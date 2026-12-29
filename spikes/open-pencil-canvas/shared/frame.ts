/** A room message on the socket: one byte of channel-name length, the name, the payload. */
export function encodeFrame(ns: string, data: Uint8Array): Uint8Array<ArrayBuffer> {
  const name = new TextEncoder().encode(ns);
  const out = new Uint8Array(1 + name.length + data.length);
  out[0] = name.length;
  out.set(name, 1);
  out.set(data, 1 + name.length);
  return out;
}

export function decodeFrame(raw: Uint8Array): { ns: string; data: Uint8Array } {
  const end = 1 + (raw[0] ?? 0);
  return { ns: new TextDecoder().decode(raw.subarray(1, end)), data: raw.slice(end) };
}
