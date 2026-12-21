// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.24;

/// @notice Minimal ERC-1967 proxy.
contract Proxy {
    // keccak256("eip1967.proxy.implementation") - 1
    bytes32 internal constant _IMPLEMENTATION_SLOT =
        0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    constructor(address implementation, bytes memory initData) payable {
        assembly {
            sstore(_IMPLEMENTATION_SLOT, implementation)
        }
        if (initData.length > 0) {
            (bool ok, ) = implementation.delegatecall(initData);
            if (!ok) revert();
        }
    }

    function implementation() external view returns (address) {
        address impl;
        assembly {
            impl := sload(_IMPLEMENTATION_SLOT)
        }
        return impl;
    }

    fallback() external payable {
        assembly {
            let impl := sload(_IMPLEMENTATION_SLOT)
            calldatacopy(0x00, 0x00, calldatasize())
            let ok := delegatecall(gas(), impl, 0x00, calldatasize(), 0x00, returndatasize())
            returndatacopy(0x00, 0x00, returndatasize())
            switch ok
            case 0 {
                revert(0x00, returndatasize())
            }
            default {
                return(0x00, returndatasize())
            }
        }
    }

    receive() external payable {}
}
