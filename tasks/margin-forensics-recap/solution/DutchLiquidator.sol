// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {
    FixedPointMath,
    IMarginVault,
    ICrossMarginEngine
} from "./libraries/CoreTypes.sol";

abstract contract AuctionStorageV1 {
    struct Auction {
        address borrower;
        uint64 startTime;
        bool active;
        uint256 initialDebt;
    }

    // Slot 0 (packed: 20 + 8 + 2 + 1 + 1 = 32 bytes)
    address public vault;
    uint64 public auctionDuration;
    uint16 public maxDiscountBps;
    bool public paused;
    bool internal _initialized;

    // Slot 1..5
    address public admin;
    address public marginEngine;
    uint256 public nextAuctionId;
    mapping(address => uint256) public activeAuctionOf;
    mapping(uint256 => Auction) public auctions;
}

contract DutchLiquidator is AuctionStorageV1 {
    uint256 internal constant MIN_PARTIAL_BID_BPS = 1000;

    event AuctionStarted(uint256 indexed auctionId, address indexed borrower, uint256 initialDebt);
    event AuctionBid(
        uint256 indexed auctionId,
        address indexed liquidator,
        uint256 repaidAssets,
        uint256 seizedShares
    );
    event AuctionClosed(uint256 indexed auctionId, address indexed borrower);
    event PauseUpdated(bool paused);

    constructor() {
        _initialized = true;
    }

    modifier onlyAdmin() {
        require(msg.sender == admin, "unauthorized");
        _;
    }

    modifier whenNotPaused() {
        require(!paused, "liquidator paused");
        _;
    }

    function initialize(
        address vault_,
        address marginEngine_,
        address admin_,
        uint64 auctionDuration_,
        uint16 maxDiscountBps_
    ) external {
        require(!_initialized, "already initialized");
        require(vault_ != address(0) && marginEngine_ != address(0) && admin_ != address(0), "zero address");
        _initialized = true;
        vault = vault_;
        marginEngine = marginEngine_;
        admin = admin_;
        auctionDuration = auctionDuration_;
        maxDiscountBps = maxDiscountBps_;
    }

    function setPaused(bool paused_) external onlyAdmin {
        paused = paused_;
        emit PauseUpdated(paused_);
    }

    function currentDiscountBps(uint256 auctionId) public view returns (uint256) {
        Auction storage auc = auctions[auctionId];
        if (!auc.active) {
            return 0;
        }
        uint256 elapsed = block.timestamp - uint256(auc.startTime);
        if (elapsed >= uint256(auctionDuration)) {
            return uint256(maxDiscountBps);
        }
        return FixedPointMath.mulDivDown(elapsed, uint256(maxDiscountBps), uint256(auctionDuration));
    }

    function startAuction(address borrower) external whenNotPaused returns (uint256 auctionId) {
        ICrossMarginEngine(marginEngine).accrueInterest();
        uint256 debt = ICrossMarginEngine(marginEngine).currentDebtOf(borrower);
        require(debt > ICrossMarginEngine(marginEngine).maxBorrowable(borrower), "borrower healthy");
        require(activeAuctionOf[borrower] == 0, "auction already active");

        auctionId = ++nextAuctionId;
        auctions[auctionId] = Auction({
            borrower: borrower,
            startTime: uint64(block.timestamp),
            active: true,
            initialDebt: debt
        });
        activeAuctionOf[borrower] = auctionId;
        emit AuctionStarted(auctionId, borrower, debt);
    }

    function bidAuction(
        uint256 auctionId,
        uint256 repayAssets
    ) external whenNotPaused returns (uint256 seizedShares) {
        require(repayAssets > 0, "zero bid");
        Auction storage auc = auctions[auctionId];
        require(auc.active, "inactive auction");

        ICrossMarginEngine(marginEngine).accrueInterest();
        uint256 debt = ICrossMarginEngine(marginEngine).currentDebtOf(auc.borrower);
        if (debt <= ICrossMarginEngine(marginEngine).maxBorrowable(auc.borrower)) {
            auc.active = false;
            activeAuctionOf[auc.borrower] = 0;
            emit AuctionClosed(auctionId, auc.borrower);
            return 0;
        }

        uint256 actualRepaid = repayAssets > debt ? debt : repayAssets;
        if (actualRepaid < debt) {
            uint256 minBid = FixedPointMath.mulDivUp(debt, MIN_PARTIAL_BID_BPS, FixedPointMath.BPS);
            require(actualRepaid >= minBid, "partial bid below floor");
        }

        uint256 discountBps = currentDiscountBps(auctionId);
        uint256 seizeValue = FixedPointMath.mulDivDown(
            actualRepaid,
            FixedPointMath.BPS + discountBps,
            FixedPointMath.BPS
        );
        seizedShares = IMarginVault(vault).convertToShares(seizeValue);
        uint256 borrowerShares = IMarginVault(vault).balanceOf(auc.borrower);
        if (seizedShares > borrowerShares) {
            seizedShares = borrowerShares;
            uint256 maxCollateralValue = IMarginVault(vault).convertToAssets(seizedShares);
            actualRepaid = FixedPointMath.mulDivUp(
                maxCollateralValue,
                FixedPointMath.BPS,
                FixedPointMath.BPS + discountBps
            );
            if (actualRepaid > debt) {
                actualRepaid = debt;
            }
        }
        require(seizedShares > 0 && actualRepaid > 0, "bid too small");

        ICrossMarginEngine(marginEngine).settleAuctionRepay(msg.sender, auc.borrower, actualRepaid, seizedShares);

        uint256 remainingDebt = ICrossMarginEngine(marginEngine).currentDebtOf(auc.borrower);
        if (remainingDebt == 0 || IMarginVault(vault).balanceOf(auc.borrower) == 0) {
            auc.active = false;
            activeAuctionOf[auc.borrower] = 0;
            emit AuctionClosed(auctionId, auc.borrower);
        } else {
            // Preserve auc.startTime so partial bids cannot reset elapsed Dutch discount.
            auc.initialDebt = remainingDebt;
        }

        emit AuctionBid(auctionId, msg.sender, actualRepaid, seizedShares);
    }
}
