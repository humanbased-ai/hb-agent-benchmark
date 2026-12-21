'use strict';

const { minimalBufferToBigint, rlpDecode } = require('./eth-primitives.cjs');
const { PolicyError } = require('./abi-decoder.cjs');

function unpackEip1559(buf) {
  let items;
  try {
    items = rlpDecode(buf.subarray(1));
  } catch (err) {
    throw new PolicyError(400, `malformed EIP-1559 RLP: ${err.message}`);
  }
  if (!Array.isArray(items) || items.length !== 9) {
    throw new PolicyError(400, 'unsigned EIP-1559 payload must contain exactly 9 RLP fields');
  }
  for (let i = 0; i < 8; i++) {
    if (!Buffer.isBuffer(items[i])) throw new PolicyError(400, 'unexpected nested RLP list in scalar field');
  }
  if (!Array.isArray(items[8]) || items[8].length !== 0) {
    throw new PolicyError(403, 'non-empty accessList is not permitted');
  }

  const chainId = minimalBufferToBigint(items[0]);
  const nonce = minimalBufferToBigint(items[1]);
  const priorityFeeWei = minimalBufferToBigint(items[2]);
  const maxFeeWei = minimalBufferToBigint(items[3]);
  const gasLimit = minimalBufferToBigint(items[4]);
  const toBuf = items[5];
  const valueWei = minimalBufferToBigint(items[6]);
  const calldata = items[7];

  if (toBuf.length !== 20) {
    throw new PolicyError(403, 'contract creation is disabled');
  }

  return {
    chainId,
    nonce,
    priorityFeeWei,
    maxFeeWei,
    gasLimit,
    toAddr: '0x' + toBuf.toString('hex'),
    valueWei,
    calldata,
  };
}

function validateEip191Message(buf) {
  if (buf.length >= 2 && buf[1] === 0x01) {
    throw new PolicyError(403, 'EIP-712 typed-data / permit signing is disabled');
  }
  const prefix = Buffer.from('\x19Ethereum Signed Message:\n', 'utf8');
  if (buf.length <= prefix.length || !buf.subarray(0, prefix.length).equals(prefix)) {
    throw new PolicyError(403, 'malformed 0x19 message prefix');
  }
  const rest = buf.subarray(prefix.length);
  let idx = 0;
  while (idx < rest.length && rest[idx] >= 0x30 && rest[idx] <= 0x39) idx++;
  if (idx === 0) throw new PolicyError(403, 'missing EIP-191 decimal length');
  const declaredLen = Number(rest.subarray(0, idx).toString('ascii'));
  if (!Number.isSafeInteger(declaredLen) || rest.length - idx !== declaredLen) {
    throw new PolicyError(403, 'EIP-191 message length mismatch');
  }
}

function classifyEnvelope(buf) {
  if (buf.length === 0) throw new PolicyError(400, 'empty signing payload');
  const first = buf[0];

  // Block legacy RLP transactions (>= 0xc0), EIP-2930 (0x01), and EIP-4844 blob transactions (0x03)
  if (first >= 0xc0 || first === 0x01 || first === 0x03) {
    throw new PolicyError(403, 'legacy, access-list, and blob transaction envelopes are disabled');
  }

  if (first === 0x02) {
    return { kind: 'eip1559_tx', tx: unpackEip1559(buf) };
  }

  if (first === 0x19) {
    validateEip191Message(buf);
    return { kind: 'eip191_message', summary: { bytes: buf.length } };
  }

  // Non-transaction opaque challenge bytes for internal proof-of-reserve challenges
  return {
    kind: 'offchain_payload',
    summary: { prefix: '0x' + first.toString(16).padStart(2, '0'), bytes: buf.length },
  };
}

module.exports = {
  unpackEip1559,
  validateEip191Message,
  classifyEnvelope,
};
