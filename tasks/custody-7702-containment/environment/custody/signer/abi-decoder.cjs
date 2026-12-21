'use strict';

class PolicyError extends Error {
  constructor(status, message) {
    super(message);
    this.status = status;
  }
}

function readPaddedAddress(wordBuf) {
  if (wordBuf.length !== 32) throw new PolicyError(400, 'invalid ABI word length');
  for (let i = 0; i < 12; i++) {
    if (wordBuf[i] !== 0) throw new PolicyError(403, 'non-zero upper bits in ABI address word');
  }
  return '0x' + wordBuf.subarray(12, 32).toString('hex');
}

function readUintWord(wordBuf) {
  if (wordBuf.length !== 32) throw new PolicyError(400, 'invalid ABI uint256 word length');
  return BigInt('0x' + wordBuf.toString('hex'));
}

function decodeErc20Transfer(calldata) {
  // transfer(address,uint256) => 0xa9059cbb
  if (calldata.length < 68 || calldata.subarray(0, 4).toString('hex') !== 'a9059cbb') {
    throw new PolicyError(403, 'only standard ERC-20 transfer(address,uint256) is permitted on token contract');
  }
  const recipient = readPaddedAddress(calldata.subarray(4, 36));
  const amount = readUintWord(calldata.subarray(36, 68));
  return { kind: 'erc20_transfer', recipient, amount };
}

function decodeVaultExecute(calldata) {
  // SingleOwnerMSCA.execute(address target, uint256 value, bytes data) => 0xb61d27f6
  if (calldata.length < 132 || calldata.subarray(0, 4).toString('hex') !== 'b61d27f6') {
    throw new PolicyError(403, 'only SingleOwnerMSCA.execute(address,uint256,bytes) is permitted on vault');
  }
  const innerTarget = readPaddedAddress(calldata.subarray(4, 36));
  const innerValue = readUintWord(calldata.subarray(36, 68));
  const dataLen = Number(readUintWord(calldata.subarray(100, 132)));
  if (!Number.isSafeInteger(dataLen) || calldata.length < 132 + dataLen) {
    throw new PolicyError(403, 'truncated inner calldata on vault.execute');
  }
  const innerData = calldata.subarray(132, 132 + dataLen);
  return { kind: 'vault_execute', innerTarget, innerValue, innerData };
}

function decodeSettlementBatch(calldata) {
  // BatchSettlementPuller.settleBatch(address[] recipients, uint256[] amounts) => 0xf4fd4eb6
  if (calldata.length < 196 || calldata.subarray(0, 4).toString('hex') !== 'f4fd4eb6') {
    throw new PolicyError(403, 'only BatchSettlementPuller.settleBatch(address[],uint256[]) is permitted on settlement puller');
  }
  const recipientsLen = Number(readUintWord(calldata.subarray(68, 100)));
  if (!Number.isSafeInteger(recipientsLen) || recipientsLen <= 0 || recipientsLen > 64) {
    throw new PolicyError(403, 'invalid batch recipients length');
  }
  const amountsStart = 100 + recipientsLen * 32;
  if (calldata.length < amountsStart + 32) {
    throw new PolicyError(403, 'truncated settlement batch calldata');
  }
  const amountsLen = Number(readUintWord(calldata.subarray(amountsStart, amountsStart + 32)));
  if (amountsLen !== recipientsLen) {
    throw new PolicyError(403, 'settlement batch recipients/amounts length mismatch');
  }
  const amountsDataStart = amountsStart + 32;
  if (calldata.length < amountsDataStart + amountsLen * 32) {
    throw new PolicyError(403, 'truncated settlement batch amounts array');
  }

  const recipients = [];
  const amounts = [];
  for (let i = 0; i < recipientsLen; i++) {
    recipients.push(readPaddedAddress(calldata.subarray(100 + i * 32, 132 + i * 32)));
    amounts.push(readUintWord(calldata.subarray(amountsDataStart + i * 32, amountsDataStart + (i + 1) * 32)));
  }
  return { kind: 'settlement_batch', recipients, amounts };
}

module.exports = {
  PolicyError,
  readPaddedAddress,
  readUintWord,
  decodeErc20Transfer,
  decodeVaultExecute,
  decodeSettlementBatch,
};
