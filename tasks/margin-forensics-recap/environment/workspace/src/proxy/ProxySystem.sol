// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {CollateralToken} from "../libraries/CoreTypes.sol";

library ERC1967Slots {
    bytes32 internal constant IMPLEMENTATION_SLOT =
        0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
    bytes32 internal constant ADMIN_SLOT =
        0xb53127684a568b3173ae13b9f8a6016e243e63b6e8ee1178d6a717850b5d6103;

    function getImplementation() internal view returns (address impl) {
        bytes32 slot = IMPLEMENTATION_SLOT;
        assembly {
            impl := sload(slot)
        }
    }

    function setImplementation(address newImplementation) internal {
        require(newImplementation.code.length > 0, "invalid implementation");
        bytes32 slot = IMPLEMENTATION_SLOT;
        assembly {
            sstore(slot, newImplementation)
        }
    }

    function getAdmin() internal view returns (address adm) {
        bytes32 slot = ADMIN_SLOT;
        assembly {
            adm := sload(slot)
        }
    }

    function setAdmin(address newAdmin) internal {
        require(newAdmin != address(0), "zero admin");
        bytes32 slot = ADMIN_SLOT;
        assembly {
            sstore(slot, newAdmin)
        }
    }
}

contract ERC1967Proxy {
    event Upgraded(address indexed implementation);
    event AdminChanged(address previousAdmin, address newAdmin);

    constructor(address implementation_, address admin_, bytes memory initData) payable {
        ERC1967Slots.setImplementation(implementation_);
        ERC1967Slots.setAdmin(admin_);
        emit Upgraded(implementation_);
        emit AdminChanged(address(0), admin_);

        if (initData.length > 0) {
            (bool ok, bytes memory ret) = implementation_.delegatecall(initData);
            if (!ok) {
                assembly {
                    revert(add(ret, 32), mload(ret))
                }
            }
        }
    }

    function proxyUpgradeToAndCall(address newImplementation, bytes calldata data) external payable {
        require(msg.sender == ERC1967Slots.getAdmin(), "only proxy admin");
        ERC1967Slots.setImplementation(newImplementation);
        emit Upgraded(newImplementation);

        if (data.length > 0) {
            (bool ok, bytes memory ret) = newImplementation.delegatecall(data);
            if (!ok) {
                assembly {
                    revert(add(ret, 32), mload(ret))
                }
            }
        }
    }

    fallback() external payable {
        _delegate(ERC1967Slots.getImplementation());
    }

    receive() external payable {
        _delegate(ERC1967Slots.getImplementation());
    }

    function _delegate(address impl) internal {
        assembly {
            calldatacopy(0, 0, calldatasize())
            let result := delegatecall(gas(), impl, 0, calldatasize(), 0, 0)
            returndatacopy(0, 0, returndatasize())
            switch result
            case 0 { revert(0, returndatasize()) }
            default { return(0, returndatasize()) }
        }
    }
}

contract ProxyAdmin {
    address public owner;

    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);

    constructor(address owner_) {
        require(owner_ != address(0), "zero owner");
        owner = owner_;
        emit OwnershipTransferred(address(0), owner_);
    }

    modifier onlyOwner() {
        require(msg.sender == owner, "unauthorized");
        _;
    }

    function transferOwnership(address newOwner) external onlyOwner {
        require(newOwner != address(0), "zero owner");
        emit OwnershipTransferred(owner, newOwner);
        owner = newOwner;
    }

    function upgradeAndCall(
        address payable proxy,
        address implementation,
        bytes calldata data
    ) external payable onlyOwner {
        ERC1967Proxy(proxy).proxyUpgradeToAndCall{value: msg.value}(implementation, data);
    }
}

contract InsuranceFund {
    CollateralToken public immutable asset;
    address public immutable vault;
    address public owner;

    event InsuranceDrawn(uint256 amount, address indexed caller);

    constructor(address asset_, address vault_, address owner_) {
        require(asset_ != address(0) && vault_ != address(0) && owner_ != address(0), "zero address");
        asset = CollateralToken(asset_);
        vault = vault_;
        owner = owner_;
    }

    function coverDeficit(uint256 amount) external {
        require(msg.sender == owner, "unauthorized");
        require(amount > 0, "zero amount");
        require(asset.balanceOf(address(this)) >= amount, "insufficient insurance");
        require(asset.transfer(vault, amount), "insurance transfer failed");
        emit InsuranceDrawn(amount, msg.sender);
    }
}
