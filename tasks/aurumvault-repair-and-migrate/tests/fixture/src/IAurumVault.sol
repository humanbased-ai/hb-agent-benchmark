// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.24;

interface IAurumVault {
    function initialize(address owner_, address accessManager_, address usdt_) external;
    function upgradeToAndCall(address newImplementation, bytes calldata data) external;
    function owner() external view returns (address);
    function setOwner(address newOwner) external;
    function rescueToken(address token, address to, uint256 amount) external;
}
