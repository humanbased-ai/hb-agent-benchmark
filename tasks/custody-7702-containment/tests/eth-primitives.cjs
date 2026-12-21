'use strict';

const crypto = require('crypto');

// ---- Keccak-256 (Ethereum 0x01 padding, pure BigInt Keccak-f[1600]) ----

const RC = [
  0x0000000000000001n, 0x0000000000008082n, 0x800000000000808an, 0x8000000080008000n,
  0x000000000000808bn, 0x0000000080000001n, 0x8000000080008081n, 0x8000000000008009n,
  0x000000000000008an, 0x0000000000000088n, 0x0000000080008009n, 0x000000008000000an,
  0x000000008000808bn, 0x800000000000008bn, 0x8000000000008089n, 0x8000000000008003n,
  0x8000000000008002n, 0x8000000000000080n, 0x000000000000800an, 0x800000008000000an,
  0x8000000080008081n, 0x8000000000008080n, 0x0000000080000001n, 0x8000000080008008n,
];

const ROTC = [
  1, 3, 6, 10, 15, 21, 28, 36, 45, 55, 2, 14,
  27, 41, 56, 8, 25, 43, 62, 18, 39, 61, 20, 44,
];

const PILN = [
  10, 7, 11, 17, 18, 3, 5, 16, 8, 21, 24, 4,
  15, 23, 19, 13, 12, 2, 20, 14, 22, 9, 6, 1,
];

const MASK64 = 0xffffffffffffffffn;

function rotl64(x, n) {
  const s = BigInt(n);
  return ((x << s) | (x >> (64n - s))) & MASK64;
}

function keccakF1600(state) {
  const C = new Array(5);
  for (let round = 0; round < 24; round++) {
    for (let x = 0; x < 5; x++) {
      C[x] = state[x] ^ state[x + 5] ^ state[x + 10] ^ state[x + 15] ^ state[x + 20];
    }
    for (let x = 0; x < 5; x++) {
      const d = C[(x + 4) % 5] ^ rotl64(C[(x + 1) % 5], 1);
      for (let y = 0; y < 25; y += 5) state[x + y] = (state[x + y] ^ d) & MASK64;
    }
    let cur = state[1];
    for (let i = 0; i < 24; i++) {
      const j = PILN[i];
      const tmp = state[j];
      state[j] = rotl64(cur, ROTC[i]);
      cur = tmp;
    }
    for (let y = 0; y < 25; y += 5) {
      const a0 = state[y], a1 = state[y + 1], a2 = state[y + 2], a3 = state[y + 3], a4 = state[y + 4];
      state[y]     = (a0 ^ ((~a1 & MASK64) & a2)) & MASK64;
      state[y + 1] = (a1 ^ ((~a2 & MASK64) & a3)) & MASK64;
      state[y + 2] = (a2 ^ ((~a3 & MASK64) & a4)) & MASK64;
      state[y + 3] = (a3 ^ ((~a4 & MASK64) & a0)) & MASK64;
      state[y + 4] = (a4 ^ ((~a0 & MASK64) & a1)) & MASK64;
    }
    state[0] = (state[0] ^ RC[round]) & MASK64;
  }
}

function keccak256(input) {
  const msg = Buffer.isBuffer(input) ? input : Buffer.from(input);
  const rate = 136; // (1600 - 256*2) / 8
  const padLen = rate - (msg.length % rate);
  const padded = Buffer.alloc(msg.length + padLen);
  msg.copy(padded, 0);
  padded[msg.length] ^= 0x01;
  padded[padded.length - 1] ^= 0x80;

  const state = new Array(25).fill(0n);
  for (let off = 0; off < padded.length; off += rate) {
    for (let i = 0; i < 17; i++) {
      state[i] ^= padded.readBigUInt64LE(off + i * 8);
    }
    keccakF1600(state);
  }
  const out = Buffer.alloc(32);
  for (let i = 0; i < 4; i++) out.writeBigUInt64LE(state[i], i * 8);
  return out;
}

// ---- Hex & Canonical Integer Helpers ----

function toBuffer(v) {
  if (Buffer.isBuffer(v)) return v;
  if (typeof v === 'string') {
    const h = v.startsWith('0x') || v.startsWith('0X') ? v.slice(2) : v;
    if (h.length % 2 !== 0 || !/^[0-9a-fA-F]*$/.test(h)) {
      throw new Error('invalid hex string');
    }
    return Buffer.from(h, 'hex');
  }
  throw new Error('unsupported byte value');
}

function toHex(buf) {
  return '0x' + Buffer.from(buf).toString('hex');
}

function bigintToMinimalBuffer(n) {
  const v = BigInt(n);
  if (v < 0n) throw new Error('negative integer');
  if (v === 0n) return Buffer.alloc(0);
  let hex = v.toString(16);
  if (hex.length % 2 !== 0) hex = '0' + hex;
  return Buffer.from(hex, 'hex');
}

function minimalBufferToBigint(buf) {
  if (!Buffer.isBuffer(buf)) throw new Error('expected byte buffer');
  if (buf.length === 0) return 0n;
  if (buf[0] === 0) throw new Error('non-canonical integer leading zero');
  return BigInt('0x' + buf.toString('hex'));
}

// ---- Canonical RLP Encoder / Decoder ----

function encodeLength(len, offset) {
  if (len < 56) return Buffer.from([len + offset]);
  const lenBuf = bigintToMinimalBuffer(BigInt(len));
  return Buffer.concat([Buffer.from([offset + 55 + lenBuf.length]), lenBuf]);
}

function rlpEncode(input) {
  if (Array.isArray(input)) {
    const body = Buffer.concat(input.map(rlpEncode));
    return Buffer.concat([encodeLength(body.length, 0xc0), body]);
  }
  const buf = typeof input === 'bigint' || typeof input === 'number'
    ? bigintToMinimalBuffer(BigInt(input))
    : toBuffer(input);
  if (buf.length === 1 && buf[0] < 0x80) return buf;
  return Buffer.concat([encodeLength(buf.length, 0x80), buf]);
}

function rlpDecodeItem(buf, pos) {
  if (pos >= buf.length) throw new Error('RLP unexpected EOF');
  const b0 = buf[pos];
  if (b0 < 0x80) {
    return { value: buf.subarray(pos, pos + 1), next: pos + 1 };
  }
  if (b0 <= 0xb7) {
    const len = b0 - 0x80;
    if (pos + 1 + len > buf.length) throw new Error('RLP string truncated');
    const slice = buf.subarray(pos + 1, pos + 1 + len);
    if (len === 1 && slice[0] < 0x80) throw new Error('non-canonical single byte RLP');
    return { value: Buffer.from(slice), next: pos + 1 + len };
  }
  if (b0 <= 0xbf) {
    const lenOfLen = b0 - 0xb7;
    if (pos + 1 + lenOfLen > buf.length) throw new Error('RLP string length truncated');
    const lenSlice = buf.subarray(pos + 1, pos + 1 + lenOfLen);
    if (lenSlice[0] === 0) throw new Error('non-canonical RLP length leading zero');
    const len = Number(minimalBufferToBigint(Buffer.from(lenSlice)));
    if (len < 56) throw new Error('non-canonical long RLP string');
    const start = pos + 1 + lenOfLen;
    if (start + len > buf.length) throw new Error('RLP long string truncated');
    return { value: Buffer.from(buf.subarray(start, start + len)), next: start + len };
  }
  if (b0 <= 0xf7) {
    const len = b0 - 0xc0;
    const start = pos + 1;
    const end = start + len;
    if (end > buf.length) throw new Error('RLP list truncated');
    const items = [];
    let cur = start;
    while (cur < end) {
      const r = rlpDecodeItem(buf, cur);
      items.push(r.value);
      cur = r.next;
    }
    return { value: items, next: end };
  }
  const lenOfLen = b0 - 0xf7;
  if (pos + 1 + lenOfLen > buf.length) throw new Error('RLP list length truncated');
  const lenSlice = buf.subarray(pos + 1, pos + 1 + lenOfLen);
  if (lenSlice[0] === 0) throw new Error('non-canonical RLP list length leading zero');
  const len = Number(minimalBufferToBigint(Buffer.from(lenSlice)));
  if (len < 56) throw new Error('non-canonical long RLP list');
  const start = pos + 1 + lenOfLen;
  const end = start + len;
  if (end > buf.length) throw new Error('RLP long list truncated');
  const items = [];
  let cur = start;
  while (cur < end) {
    const r = rlpDecodeItem(buf, cur);
    items.push(r.value);
    cur = r.next;
  }
  return { value: items, next: end };
}

function rlpDecode(input) {
  const buf = toBuffer(input);
  if (buf.length === 0) throw new Error('empty RLP input');
  const { value, next } = rlpDecodeItem(buf, 0);
  if (next !== buf.length) throw new Error('RLP trailing bytes');
  return value;
}

// ---- secp256k1 ECDSA (RFC 6979 + EIP-2 low-s + recovery) ----

const SECP_P  = 0xfffffffffffffffffffffffffffffffffffffffffffffffffffffffefffffc2fn;
const SECP_N  = 0xfffffffffffffffffffffffffffffffebaaedce6af48a03bbfd25e8cd0364141n;
const SECP_GX = 0x79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798n;
const SECP_GY = 0x483ada7726a3c4655da4fbfc0e1108a8fd17b448a68554199c47d08ffb10d4b8n;
const HALF_N  = SECP_N >> 1n;

function mod(a, m = SECP_P) {
  const r = a % m;
  return r >= 0n ? r : r + m;
}

function modPow(base, exp, m = SECP_P) {
  let result = 1n;
  let b = mod(base, m);
  let e = exp;
  while (e > 0n) {
    if (e & 1n) result = (result * b) % m;
    b = (b * b) % m;
    e >>= 1n;
  }
  return result;
}

function modInv(a, m = SECP_P) {
  let [oldR, r] = [mod(a, m), m];
  let [oldS, s] = [1n, 0n];
  while (r !== 0n) {
    const q = oldR / r;
    [oldR, r] = [r, oldR - q * r];
    [oldS, s] = [s, oldS - q * s];
  }
  if (oldR !== 1n) throw new Error('modular inverse does not exist');
  return mod(oldS, m);
}

// Jacobian coordinates (X, Y, Z) representing (X/Z^2, Y/Z^3)
function jacDouble(pt) {
  const [X1, Y1, Z1] = pt;
  if (Z1 === 0n || Y1 === 0n) return [0n, 1n, 0n];
  const Y1_2 = mod(Y1 * Y1);
  const S = mod(4n * X1 * Y1_2);
  const M = mod(3n * mod(X1 * X1));
  const X3 = mod(M * M - 2n * S);
  const Y3 = mod(M * (S - X3) - 8n * mod(Y1_2 * Y1_2));
  const Z3 = mod(2n * Y1 * Z1);
  return [X3, Y3, Z3];
}

function jacAdd(p1, p2) {
  const [X1, Y1, Z1] = p1;
  const [X2, Y2, Z2] = p2;
  if (Z1 === 0n) return p2;
  if (Z2 === 0n) return p1;
  const Z1Z1 = mod(Z1 * Z1);
  const Z2Z2 = mod(Z2 * Z2);
  const U1 = mod(X1 * Z2Z2);
  const U2 = mod(X2 * Z1Z1);
  const S1 = mod(Y1 * mod(Z2 * Z2Z2));
  const S2 = mod(Y2 * mod(Z1 * Z1Z1));
  if (U1 === U2) {
    return S1 === S2 ? jacDouble(p1) : [0n, 1n, 0n];
  }
  const H = mod(U2 - U1);
  const I = mod(4n * H * H);
  const J = mod(H * I);
  const r = mod(2n * (S2 - S1));
  const V = mod(U1 * I);
  const X3 = mod(r * r - J - 2n * V);
  const Y3 = mod(r * (V - X3) - 2n * S1 * J);
  const Z3 = mod(((Z1 + Z2) * (Z1 + Z2) - Z1Z1 - Z2Z2) * H);
  return [X3, Y3, Z3];
}

function jacToAffine(pt) {
  const [X, Y, Z] = pt;
  if (Z === 0n) return null;
  const zInv = modInv(Z);
  const zInv2 = mod(zInv * zInv);
  const zInv3 = mod(zInv2 * zInv);
  return [mod(X * zInv2), mod(Y * zInv3)];
}

function pointMul(k, base = [SECP_GX, SECP_GY]) {
  let n = mod(k, SECP_N);
  if (n === 0n) return null;
  let acc = [0n, 1n, 0n];
  let addend = [base[0], base[1], 1n];
  while (n > 0n) {
    if (n & 1n) acc = jacAdd(acc, addend);
    addend = jacDouble(addend);
    n >>= 1n;
  }
  return jacToAffine(acc);
}

function bigintTo32Bytes(n) {
  return Buffer.from(n.toString(16).padStart(64, '0'), 'hex');
}

function rfc6979K(privInt, hashBuf) {
  const x = bigintTo32Bytes(privInt);
  const h1 = bigintTo32Bytes(mod(BigInt('0x' + hashBuf.toString('hex')), SECP_N));
  let v = Buffer.alloc(32, 0x01);
  let k = Buffer.alloc(32, 0x00);
  const hmac = (key, data) => crypto.createHmac('sha256', key).update(data).digest();
  k = hmac(k, Buffer.concat([v, Buffer.from([0x00]), x, h1]));
  v = hmac(k, v);
  k = hmac(k, Buffer.concat([v, Buffer.from([0x01]), x, h1]));
  v = hmac(k, v);
  while (true) {
    v = hmac(k, v);
    const cand = BigInt('0x' + v.toString('hex'));
    if (cand >= 1n && cand < SECP_N) return cand;
    k = hmac(k, Buffer.concat([v, Buffer.from([0x00])]));
    v = hmac(k, v);
  }
}

function pubPointToAddress(pt) {
  const uncompressed = Buffer.concat([bigintTo32Bytes(pt[0]), bigintTo32Bytes(pt[1])]);
  const h = keccak256(uncompressed);
  return '0x' + h.subarray(12).toString('hex');
}

function privateKeyToAddress(privKeyHex) {
  const privBuf = toBuffer(privKeyHex);
  if (privBuf.length !== 32) throw new Error('private key must be 32 bytes');
  const d = BigInt('0x' + privBuf.toString('hex'));
  if (d <= 0n || d >= SECP_N) throw new Error('private key out of range');
  return pubPointToAddress(pointMul(d));
}

function signDigest(digestInput, privKeyHex) {
  const digest = toBuffer(digestInput);
  if (digest.length !== 32) throw new Error('digest must be 32 bytes');
  const privBuf = toBuffer(privKeyHex);
  if (privBuf.length !== 32) throw new Error('private key must be 32 bytes');
  const d = BigInt('0x' + privBuf.toString('hex'));
  const z = BigInt('0x' + digest.toString('hex'));
  const k = rfc6979K(d, digest);
  const R = pointMul(k);
  const r = R[0] % SECP_N;
  if (r === 0n) throw new Error('invalid r');
  // In rare cases R[0] >= SECP_N adds +2 to recovery id; only bit 0 is yParity for EIP-1559 when R[0] < SECP_N
  let yParity = Number(R[1] & 1n);
  let s = mod(modInv(k, SECP_N) * mod(z + r * d, SECP_N), SECP_N);
  if (s === 0n) throw new Error('invalid s');
  if (s > HALF_N) {
    s = SECP_N - s;
    yParity ^= 1;
  }
  return {
    yParity,
    r: '0x' + r.toString(16).padStart(64, '0'),
    s: '0x' + s.toString(16).padStart(64, '0'),
  };
}

function ecrecover(digestInput, yParity, rInput, sInput) {
  const digest = toBuffer(digestInput);
  if (digest.length !== 32) throw new Error('digest must be 32 bytes');
  const r = typeof rInput === 'bigint' ? rInput : BigInt(rInput);
  const s = typeof sInput === 'bigint' ? sInput : BigInt(sInput);
  const yp = Number(yParity);
  if ((yp !== 0 && yp !== 1) || r <= 0n || r >= SECP_N || s <= 0n || s > HALF_N) {
    throw new Error('invalid signature parameters');
  }
  const x = r;
  const yCubed = mod(mod(x * x) * x + 7n);
  let y = modPow(yCubed, (SECP_P + 1n) >> 2n);
  if (mod(y * y) !== yCubed) throw new Error('point not on curve');
  if (Number(y & 1n) !== yp) y = SECP_P - y;
  const z = mod(BigInt('0x' + digest.toString('hex')), SECP_N);
  const rInv = modInv(r, SECP_N);
  const u1 = mod(-z * rInv, SECP_N);
  const u2 = mod(s * rInv, SECP_N);
  const p1 = pointMul(u1);
  const p2 = pointMul(u2, [x, y]);
  const Q = jacToAffine(jacAdd(
    p1 ? [p1[0], p1[1], 1n] : [0n, 1n, 0n],
    p2 ? [p2[0], p2[1], 1n] : [0n, 1n, 0n]
  ));
  if (!Q) throw new Error('recovered point at infinity');
  return pubPointToAddress(Q);
}

// ---- EIP-1559 (0x02) Transaction Builders ----

function encodeUnsignedEip1559(tx) {
  const fields = [
    BigInt(tx.chainId),
    BigInt(tx.nonce),
    BigInt(tx.maxPriorityFeePerGas ?? 0n),
    BigInt(tx.maxFeePerGas ?? 0n),
    BigInt(tx.gasLimit),
    tx.to ? toBuffer(tx.to) : Buffer.alloc(0),
    BigInt(tx.value ?? 0n),
    tx.data ? toBuffer(tx.data) : Buffer.alloc(0),
    tx.accessList ?? [],
  ];
  return Buffer.concat([Buffer.from([0x02]), rlpEncode(fields)]);
}

function attachSigToUnsignedEip1559(unsignedPayload, sig) {
  const buf = toBuffer(unsignedPayload);
  if (buf[0] !== 0x02) throw new Error('not an EIP-1559 payload');
  const items = rlpDecode(buf.subarray(1));
  if (!Array.isArray(items) || items.length !== 9) throw new Error('malformed EIP-1559 RLP');
  const signedFields = [
    ...items,
    BigInt(sig.yParity),
    BigInt(sig.r),
    BigInt(sig.s),
  ];
  return Buffer.concat([Buffer.from([0x02]), rlpEncode(signedFields)]);
}

module.exports = {
  keccak256,
  toBuffer,
  toHex,
  bigintToMinimalBuffer,
  minimalBufferToBigint,
  rlpEncode,
  rlpDecode,
  privateKeyToAddress,
  signDigest,
  ecrecover,
  encodeUnsignedEip1559,
  attachSigToUnsignedEip1559,
};
