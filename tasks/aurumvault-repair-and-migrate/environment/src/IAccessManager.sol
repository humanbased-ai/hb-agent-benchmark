// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.24;

interface IVaultAccessManager {
    function UPGRADER() external view returns (bytes32);
    function hasRole(address account, bytes32 role) external view returns (bool);
    function grantRole(address account, bytes32 role) external;
}
