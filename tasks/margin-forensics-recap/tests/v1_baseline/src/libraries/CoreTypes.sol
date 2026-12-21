// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

library FixedPointMath {
    uint256 internal constant WAD = 1e18;
    uint256 internal constant RAY = 1e27;
    uint256 internal constant BPS = 10_000;

    function mulDivDown(uint256 a, uint256 b, uint256 denominator) internal pure returns (uint256) {
        require(denominator > 0, "div by zero");
        return (a * b) / denominator;
    }

    function mulDivUp(uint256 a, uint256 b, uint256 denominator) internal pure returns (uint256) {
        require(denominator > 0, "div by zero");
        uint256 prod = a * b;
        return prod == 0 ? 0 : ((prod - 1) / denominator) + 1;
    }

    function rayMulDown(uint256 a, uint256 b) internal pure returns (uint256) {
        return mulDivDown(a, b, RAY);
    }

    function rayMulUp(uint256 a, uint256 b) internal pure returns (uint256) {
        return mulDivUp(a, b, RAY);
    }

    function rayDivDown(uint256 a, uint256 b) internal pure returns (uint256) {
        return mulDivDown(a, RAY, b);
    }

    function rayDivUp(uint256 a, uint256 b) internal pure returns (uint256) {
        return mulDivUp(a, RAY, b);
    }
}

library MerkleLib {
    function leafHash(
        uint256 index,
        address account,
        uint256 baselineAssets,
        uint256 haircutAssets
    ) internal pure returns (bytes32) {
        return keccak256(bytes.concat(keccak256(abi.encode(index, account, baselineAssets, haircutAssets))));
    }

    function verifySorted(
        bytes32[] calldata proof,
        bytes32 root,
        bytes32 leaf
    ) internal pure returns (bool) {
        bytes32 computed = leaf;
        for (uint256 i = 0; i < proof.length; ++i) {
            bytes32 sibling = proof[i];
            computed = computed <= sibling
                ? keccak256(abi.encodePacked(computed, sibling))
                : keccak256(abi.encodePacked(sibling, computed));
        }
        return computed == root;
    }
}

contract CollateralToken {
    string public constant name = "Margin USD";
    string public constant symbol = "mUSD";
    uint8 public constant decimals = 18;

    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    address public immutable owner;

    event Transfer(address indexed from, address indexed to, uint256 amount);
    event Approval(address indexed owner, address indexed spender, uint256 amount);

    constructor(address owner_) {
        require(owner_ != address(0), "zero owner");
        owner = owner_;
    }

    function mint(address to, uint256 amount) external {
        require(msg.sender == owner, "only owner");
        require(to != address(0), "zero recipient");
        totalSupply += amount;
        balanceOf[to] += amount;
        emit Transfer(address(0), to, amount);
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        emit Approval(msg.sender, spender, amount);
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        _transfer(msg.sender, to, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        uint256 allowed = allowance[from][msg.sender];
        if (allowed != type(uint256).max) {
            require(allowed >= amount, "insufficient allowance");
            allowance[from][msg.sender] = allowed - amount;
        }
        _transfer(from, to, amount);
        return true;
    }

    function _transfer(address from, address to, uint256 amount) internal {
        require(to != address(0), "zero recipient");
        require(balanceOf[from] >= amount, "insufficient balance");
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        emit Transfer(from, to, amount);
    }
}

interface IStrategyAdapter {
    function asset() external view returns (address);
    function managedAssets() external view returns (uint256);
    function deposit(uint256 assets) external;
    function withdraw(uint256 assets, address receiver) external returns (uint256 actualOut);
}

interface IStrategyCallback {
    function onStrategyWithdraw(uint256 assets) external;
}

interface IVaultHook {
    function afterVaultOp(address caller, uint256 assetsDelta) external;
}

interface IMarginVault {
    function asset() external view returns (address);
    function paused() external view returns (bool);
    function totalShares() external view returns (uint256);
    function totalAssets() external view returns (uint256);
    function balanceOf(address account) external view returns (uint256);
    function convertToShares(uint256 assets) external view returns (uint256);
    function convertToAssets(uint256 shares) external view returns (uint256);
    function recordInterestAccrued(uint256 interestAssets) external;
    function lendToMargin(address borrower, uint256 assets) external;
    function transferOutToStrategy(address adapter, uint256 assets) external;
    function seizeBorrowerShares(address borrower, address recipient, uint256 shares) external;
}

interface IStrategyController {
    function totalManagedAssets() external view returns (uint256);
}

interface IOracleAggregator {
    function getCollateralPriceWad() external view returns (uint256);
    function valueVaultShares(uint256 shares) external view returns (uint256);
}

interface ICrossMarginEngine {
    function accrueInterest() external;
    function totalBorrowsCurrent() external view returns (uint256);
    function currentDebtOf(address account) external view returns (uint256);
    function maxBorrowable(address account) external view returns (uint256);
    function isAccountHealthy(address account, uint256 candidateShares) external view returns (bool);
    function settleAuctionRepay(
        address liquidator,
        address borrower,
        uint256 repayAssets,
        uint256 seizeShares
    ) external;
}
