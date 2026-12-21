// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {
    FixedPointMath,
    CollateralToken,
    IMarginVault,
    IStrategyController,
    ICrossMarginEngine
} from "./libraries/CoreTypes.sol";

interface IStrategyRebalanceGuard {
    function isRebalancing() external view returns (bool);
}

abstract contract OracleStorageV1 {
    // Slot 0 (packed: 20 + 8 + 1 + 1 = 30 bytes)
    address public vault;
    uint64 public maxStaleness;
    bool public paused;
    bool internal _initialized;

    // Slot 1..3
    address public admin;
    address public strategyController;
    address public crossMarginEngine;

    // Slot 4..5 (packed: 24 + 8 = 32 bytes each)
    uint192 public primaryPriceWad;
    uint64 public primaryUpdatedAt;
    uint192 public fallbackTwapWad;
    uint64 public fallbackUpdatedAt;
}

contract OracleAggregator is OracleStorageV1 {
    event PrimaryPriceUpdated(uint256 priceWad, uint64 updatedAt);
    event FallbackTwapUpdated(uint256 priceWad, uint64 updatedAt);
    event ModulesLinked(address indexed strategyController, address indexed crossMarginEngine);
    event PauseUpdated(bool paused);

    constructor() {
        _initialized = true;
    }

    modifier onlyAdmin() {
        require(msg.sender == admin, "unauthorized");
        _;
    }

    function initialize(
        address vault_,
        address admin_,
        uint64 maxStaleness_,
        uint192 initialPriceWad_
    ) external {
        require(!_initialized, "already initialized");
        require(vault_ != address(0) && admin_ != address(0) && initialPriceWad_ > 0, "invalid init");
        _initialized = true;
        vault = vault_;
        admin = admin_;
        maxStaleness = maxStaleness_;
        primaryPriceWad = initialPriceWad_;
        primaryUpdatedAt = uint64(block.timestamp);
        fallbackTwapWad = initialPriceWad_;
        fallbackUpdatedAt = uint64(block.timestamp);
    }

    function linkModules(address strategyController_, address crossMarginEngine_) external onlyAdmin {
        require(strategyController_ != address(0) && crossMarginEngine_ != address(0), "zero module");
        strategyController = strategyController_;
        crossMarginEngine = crossMarginEngine_;
        emit ModulesLinked(strategyController_, crossMarginEngine_);
    }

    function setPaused(bool paused_) external onlyAdmin {
        paused = paused_;
        emit PauseUpdated(paused_);
    }

    function setPrimaryPrice(uint192 priceWad_) external onlyAdmin {
        require(priceWad_ > 0, "zero price");
        primaryPriceWad = priceWad_;
        primaryUpdatedAt = uint64(block.timestamp);
        emit PrimaryPriceUpdated(priceWad_, uint64(block.timestamp));
    }

    function setFallbackTwap(uint192 priceWad_) external onlyAdmin {
        require(priceWad_ > 0, "zero price");
        fallbackTwapWad = priceWad_;
        fallbackUpdatedAt = uint64(block.timestamp);
        emit FallbackTwapUpdated(priceWad_, uint64(block.timestamp));
    }

    function getCollateralPriceWad() public view returns (uint256) {
        if (block.timestamp <= uint256(primaryUpdatedAt) + uint256(maxStaleness)) {
            return uint256(primaryPriceWad);
        }
        require(
            block.timestamp <= uint256(fallbackUpdatedAt) + uint256(maxStaleness),
            "oracle stale"
        );
        return uint256(fallbackTwapWad);
    }

    function valueVaultShares(uint256 shares) external view returns (uint256) {
        if (strategyController != address(0)) {
            require(!IStrategyRebalanceGuard(strategyController).isRebalancing(), "rebalance in progress");
        }
        uint256 supply = IMarginVault(vault).totalShares();
        if (supply == 0 || shares == 0) {
            return shares;
        }
        address token = IMarginVault(vault).asset();
        uint256 liveNav = CollateralToken(token).balanceOf(vault)
            + (strategyController == address(0) ? 0 : IStrategyController(strategyController).totalManagedAssets())
            + (crossMarginEngine == address(0) ? 0 : ICrossMarginEngine(crossMarginEngine).totalBorrowsCurrent());
        uint256 accounted = IMarginVault(vault).totalAssets();
        uint256 conservativeNav = liveNav < accounted ? liveNav : accounted;
        uint256 rawAssets = FixedPointMath.mulDivDown(shares, conservativeNav, supply);
        return FixedPointMath.mulDivDown(rawAssets, getCollateralPriceWad(), FixedPointMath.WAD);
    }
}
