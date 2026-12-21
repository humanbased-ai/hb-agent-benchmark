// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {
    FixedPointMath,
    CollateralToken,
    IMarginVault,
    IOracleAggregator
} from "./libraries/CoreTypes.sol";
import {ERC1967Slots, ProxyAdmin} from "./proxy/ProxySystem.sol";

abstract contract MarginStorageV1 {
    // Slot 0 (packed: 20 + 8 + 2 + 1 + 1 = 32 bytes)
    address public vault;
    uint64 public ratePerSecondRay;
    uint16 public collateralFactorBps;
    bool public paused;
    bool internal _initialized;

    // Slot 1 (packed: 16 + 8 + 2 = 26 bytes)
    uint128 public borrowIndexRay;
    uint64 public lastAccrualTime;
    uint16 public liquidationPenaltyBps;

    // Slot 2..5
    address public oracle;
    address public liquidator;
    uint256 public totalScaledDebt;
    mapping(address => uint256) public scaledDebtOf;
}

contract CrossMarginEngine is MarginStorageV1 {
    event Borrowed(address indexed account, uint256 assets, uint256 scaledAdded);
    event Repaid(address indexed payer, address indexed borrower, uint256 assets, uint256 scaledRemoved);
    event AuctionLiquidated(
        address indexed liquidator,
        address indexed borrower,
        uint256 repaidAssets,
        uint256 seizedShares
    );
    event InterestAccrued(uint256 newIndexRay, uint256 interestAssets);
    event ModulesLinked(address indexed oracle, address indexed liquidator);
    event PauseUpdated(bool paused);

    constructor() {
        _initialized = true;
    }

    modifier onlyAdmin() {
        require(msg.sender == _proxyOwner(), "unauthorized");
        _;
    }

    modifier whenNotPaused() {
        require(!paused, "margin paused");
        _;
    }

    modifier onlyLiquidator() {
        require(msg.sender == liquidator, "only liquidator");
        _;
    }

    function initialize(
        address vault_,
        uint64 ratePerSecondRay_,
        uint16 collateralFactorBps_,
        uint16 liquidationPenaltyBps_
    ) external {
        require(!_initialized, "already initialized");
        require(vault_ != address(0), "zero vault");
        require(collateralFactorBps_ > 0 && collateralFactorBps_ < FixedPointMath.BPS, "invalid cf");
        _initialized = true;
        vault = vault_;
        ratePerSecondRay = ratePerSecondRay_;
        collateralFactorBps = collateralFactorBps_;
        liquidationPenaltyBps = liquidationPenaltyBps_;
        borrowIndexRay = uint128(FixedPointMath.RAY);
        lastAccrualTime = uint64(block.timestamp);
    }

    function linkModules(address oracle_, address liquidator_) external onlyAdmin {
        require(oracle_ != address(0) && liquidator_ != address(0), "zero module");
        oracle = oracle_;
        liquidator = liquidator_;
        emit ModulesLinked(oracle_, liquidator_);
    }

    function setPaused(bool paused_) external onlyAdmin {
        paused = paused_;
        emit PauseUpdated(paused_);
    }

    function pendingBorrowIndexRay() public view returns (uint256) {
        uint256 currentIndex = uint256(borrowIndexRay);
        uint256 elapsed = block.timestamp - uint256(lastAccrualTime);
        if (elapsed == 0 || totalScaledDebt == 0 || ratePerSecondRay == 0) {
            return currentIndex;
        }
        uint256 factorRay = FixedPointMath.RAY + uint256(ratePerSecondRay) * elapsed;
        return FixedPointMath.rayMulDown(currentIndex, factorRay);
    }

    function accrueInterest() public {
        uint256 prevIndex = uint256(borrowIndexRay);
        uint256 nextIndex = pendingBorrowIndexRay();
        lastAccrualTime = uint64(block.timestamp);
        if (nextIndex > prevIndex) {
            uint256 prevDebt = FixedPointMath.rayMulDown(totalScaledDebt, prevIndex);
            uint256 nextDebt = FixedPointMath.rayMulDown(totalScaledDebt, nextIndex);
            borrowIndexRay = uint128(nextIndex);
            if (nextDebt > prevDebt) {
                uint256 delta = nextDebt - prevDebt;
                IMarginVault(vault).recordInterestAccrued(delta);
                emit InterestAccrued(nextIndex, delta);
            }
        }
    }

    function totalBorrowsCurrent() public view returns (uint256) {
        return FixedPointMath.rayMulDown(totalScaledDebt, pendingBorrowIndexRay());
    }

    function currentDebtOf(address account) public view returns (uint256) {
        return FixedPointMath.rayMulDown(scaledDebtOf[account], pendingBorrowIndexRay());
    }

    function maxBorrowable(address account) public view returns (uint256) {
        uint256 shares = IMarginVault(vault).balanceOf(account);
        uint256 valueAssets = IOracleAggregator(oracle).valueVaultShares(shares);
        return FixedPointMath.mulDivDown(valueAssets, collateralFactorBps, FixedPointMath.BPS);
    }

    function isAccountHealthy(address account, uint256 candidateShares) public view returns (bool) {
        uint256 debt = currentDebtOf(account);
        if (debt == 0) {
            return true;
        }
        uint256 valueAssets = IOracleAggregator(oracle).valueVaultShares(candidateShares);
        uint256 limit = FixedPointMath.mulDivDown(valueAssets, collateralFactorBps, FixedPointMath.BPS);
        return debt <= limit;
    }

    function borrow(uint256 assets) external whenNotPaused {
        require(assets > 0, "zero borrow");
        accrueInterest();

        uint256 scaledAdded = FixedPointMath.rayDivDown(assets, uint256(borrowIndexRay));
        scaledDebtOf[msg.sender] += scaledAdded;
        totalScaledDebt += scaledAdded;

        require(currentDebtOf(msg.sender) <= maxBorrowable(msg.sender), "undercollateralized");
        IMarginVault(vault).lendToMargin(msg.sender, assets);
        emit Borrowed(msg.sender, assets, scaledAdded);
    }

    function repay(address borrower, uint256 assets) external whenNotPaused returns (uint256 actualRepaid) {
        require(assets > 0 && borrower != address(0), "invalid repay");
        accrueInterest();

        uint256 debt = currentDebtOf(borrower);
        require(debt > 0, "no debt");
        actualRepaid = assets > debt ? debt : assets;

        uint256 scaledRemoved = FixedPointMath.rayDivUp(actualRepaid, uint256(borrowIndexRay));
        if (scaledRemoved > scaledDebtOf[borrower]) {
            scaledRemoved = scaledDebtOf[borrower];
        }
        scaledDebtOf[borrower] -= scaledRemoved;
        totalScaledDebt -= scaledRemoved;

        CollateralToken token = CollateralToken(IMarginVault(vault).asset());
        require(token.transferFrom(msg.sender, vault, actualRepaid), "repay transfer failed");
        emit Repaid(msg.sender, borrower, actualRepaid, scaledRemoved);
    }

    function settleAuctionRepay(
        address payer,
        address borrower,
        uint256 repayAssets,
        uint256 seizeShares
    ) external onlyLiquidator {
        accrueInterest();
        uint256 scaledRemoved = FixedPointMath.rayDivDown(repayAssets, uint256(borrowIndexRay));
        if (scaledRemoved > scaledDebtOf[borrower]) {
            scaledRemoved = scaledDebtOf[borrower];
        }
        scaledDebtOf[borrower] -= scaledRemoved;
        totalScaledDebt -= scaledRemoved;

        CollateralToken token = CollateralToken(IMarginVault(vault).asset());
        require(token.transferFrom(payer, vault, repayAssets), "liquidation transfer failed");
        if (seizeShares > 0) {
            IMarginVault(vault).seizeBorrowerShares(borrower, payer, seizeShares);
        }
        emit AuctionLiquidated(payer, borrower, repayAssets, seizeShares);
    }

    function _proxyOwner() internal view returns (address) {
        address adm = ERC1967Slots.getAdmin();
        return adm == address(0) ? address(0) : ProxyAdmin(adm).owner();
    }
}
