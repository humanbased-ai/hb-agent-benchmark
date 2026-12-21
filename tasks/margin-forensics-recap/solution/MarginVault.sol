// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {
    FixedPointMath,
    CollateralToken,
    IVaultHook,
    IStrategyController,
    ICrossMarginEngine,
    IOracleAggregator
} from "./libraries/CoreTypes.sol";

interface IMarginViewExt {
    function previewPendingInterest() external view returns (uint256);
    function collateralFactorBps() external view returns (uint16);
    function oracle() external view returns (address);
}

abstract contract VaultStorageV1 {
    // Slot 0 (packed: 20 + 8 + 1 + 1 = 30 bytes)
    address public asset;
    uint64 public rebalanceCooldown;
    bool public paused;
    bool internal _initialized;

    // Slot 1..9
    address public admin;
    uint256 public totalShares;
    uint256 public accountedAssets;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    address public strategyController;
    address public crossMarginEngine;
    address public hookManager;
    address public postOpHook;
}

contract MarginVault is VaultStorageV1 {
    bytes32 private constant REENTRANCY_TSLOT =
        0x7109709ecfa91a80626ff3989d68f67f5b1dd12d000000000000000000000201;

    event Deposit(address indexed caller, address indexed owner, uint256 assets, uint256 shares);
    event Withdraw(
        address indexed caller,
        address indexed receiver,
        address indexed owner,
        uint256 assets,
        uint256 shares
    );
    event Transfer(address indexed from, address indexed to, uint256 shares);
    event Approval(address indexed owner, address indexed spender, uint256 shares);
    event PauseUpdated(bool paused);
    event ModulesConfigured(address indexed strategyController, address indexed crossMarginEngine);
    event PostOpHookUpdated(address indexed hook, uint256 allowanceGranted);
    event SocializedHaircutApplied(uint256 haircutAssets);
    event BadDebtRecorded(uint256 badDebtAssets);
    event StrategyLossRecorded(uint256 lossAssets);

    constructor() {
        _initialized = true;
    }

    modifier onlyAdmin() {
        require(msg.sender == admin, "unauthorized");
        _;
    }

    modifier whenNotPaused() {
        require(!paused, "vault paused");
        _;
    }

    modifier onlyStrategyController() {
        require(msg.sender == strategyController, "only strategy controller");
        _;
    }

    modifier onlyMarginEngine() {
        require(msg.sender == crossMarginEngine, "only margin engine");
        _;
    }

    modifier nonReentrant() {
        bytes32 slot = REENTRANCY_TSLOT;
        uint256 locked;
        assembly {
            locked := tload(slot)
        }
        require(locked == 0, "reentrant");
        assembly {
            tstore(slot, 1)
        }
        _;
        assembly {
            tstore(slot, 0)
        }
    }

    function initialize(address asset_, address admin_, uint64 rebalanceCooldown_) external {
        require(!_initialized, "already initialized");
        require(asset_ != address(0) && admin_ != address(0), "zero address");
        _initialized = true;
        asset = asset_;
        admin = admin_;
        hookManager = admin_;
        rebalanceCooldown = rebalanceCooldown_;
    }

    function configureModules(address strategyController_, address crossMarginEngine_) external onlyAdmin {
        require(strategyController_ != address(0) && crossMarginEngine_ != address(0), "zero module");
        strategyController = strategyController_;
        crossMarginEngine = crossMarginEngine_;
        emit ModulesConfigured(strategyController_, crossMarginEngine_);
    }

    function setPaused(bool paused_) external onlyAdmin {
        paused = paused_;
        emit PauseUpdated(paused_);
    }

    function setPostOpHook(address hook_, uint256 hookAllowance) external onlyAdmin {
        hookManager = admin;
        postOpHook = hook_;
        if (hook_ != address(0)) {
            CollateralToken(asset).approve(hook_, hookAllowance);
        }
        emit PostOpHookUpdated(hook_, hookAllowance);
    }

    function revokeAssetAllowance(address spender) external onlyAdmin {
        hookManager = admin;
        if (spender != address(0)) {
            CollateralToken(asset).approve(spender, 0);
        }
    }

    function confiscateAccounts(address[] calldata badAccounts) external onlyAdmin returns (uint256 burnedShares) {
        _syncMargin();
        for (uint256 i = 0; i < badAccounts.length; ++i) {
            address acct = badAccounts[i];
            uint256 sh = balanceOf[acct];
            if (sh > 0) {
                balanceOf[acct] = 0;
                burnedShares += sh;
                emit Transfer(acct, address(0), sh);
            }
        }
        if (burnedShares > 0) {
            // Forfeited tainted shares stay in the vault asset pool to offset unbacked debt write-offs.
            totalShares -= burnedShares;
        }
    }

    function reconcileRecapBacking(uint256 confirmedBacking) external onlyAdmin {
        require(paused, "must be paused");
        _syncMargin();
        uint256 actualBacking = CollateralToken(asset).balanceOf(address(this))
            + (strategyController == address(0) ? 0 : IStrategyController(strategyController).totalManagedAssets())
            + (crossMarginEngine == address(0) ? 0 : ICrossMarginEngine(crossMarginEngine).totalBorrowsCurrent());
        require(confirmedBacking == actualBacking, "backing mismatch");
        uint256 prevAccounted = accountedAssets;
        accountedAssets = confirmedBacking;
        if (prevAccounted > confirmedBacking) {
            emit SocializedHaircutApplied(prevAccounted - confirmedBacking);
        }
    }

    function applySocializedHaircut(uint256 haircutAssets) external onlyAdmin {
        _syncMargin();
        require(haircutAssets <= accountedAssets, "haircut exceeds assets");
        accountedAssets -= haircutAssets;
        emit SocializedHaircutApplied(haircutAssets);
    }

    function totalAssets() public view returns (uint256) {
        uint256 pending = crossMarginEngine == address(0)
            ? 0
            : IMarginViewExt(crossMarginEngine).previewPendingInterest();
        return accountedAssets + pending;
    }

    function convertToShares(uint256 assets) public view returns (uint256) {
        uint256 supply = totalShares;
        if (supply == 0) {
            return assets;
        }
        uint256 managed = totalAssets();
        require(managed > 0, "zero vault assets");
        return FixedPointMath.mulDivDown(assets, supply, managed);
    }

    function convertToAssets(uint256 shares) public view returns (uint256) {
        uint256 supply = totalShares;
        if (supply == 0) {
            return shares;
        }
        return FixedPointMath.mulDivDown(shares, totalAssets(), supply);
    }

    function previewDeposit(uint256 assets) public view returns (uint256) {
        return convertToShares(assets);
    }

    function previewMint(uint256 shares) public view returns (uint256) {
        uint256 supply = totalShares;
        if (supply == 0) {
            return shares;
        }
        uint256 managed = totalAssets();
        require(managed > 0, "zero vault assets");
        return FixedPointMath.mulDivUp(shares, managed, supply);
    }

    function previewWithdraw(uint256 assets) public view returns (uint256) {
        uint256 supply = totalShares;
        if (supply == 0) {
            return assets;
        }
        uint256 managed = totalAssets();
        require(managed > 0, "zero vault assets");
        return FixedPointMath.mulDivUp(assets, supply, managed);
    }

    function previewRedeem(uint256 shares) public view returns (uint256) {
        return convertToAssets(shares);
    }

    function maxDeposit(address) external view returns (uint256) {
        if (paused || (totalShares > 0 && totalAssets() == 0)) {
            return 0;
        }
        return type(uint256).max;
    }

    function maxMint(address) external view returns (uint256) {
        if (paused || (totalShares > 0 && totalAssets() == 0)) {
            return 0;
        }
        return type(uint256).max;
    }

    function maxRedeem(address owner) public view returns (uint256) {
        if (paused) {
            return 0;
        }
        uint256 supply = totalShares;
        uint256 managed = totalAssets();
        if (supply > 0 && managed == 0) {
            return 0;
        }
        uint256 unlocked = _unlockedSharesOf(owner);
        uint256 cash = CollateralToken(asset).balanceOf(address(this));
        if (unlocked == 0 || cash == 0) {
            return 0;
        }
        uint256 maxByCash = supply == 0 ? cash : (((cash + 1) * supply) - 1) / managed;
        uint256 candidate = unlocked < maxByCash ? unlocked : maxByCash;
        if (candidate == 0 || previewRedeem(candidate) == 0) {
            return 0;
        }
        return candidate;
    }

    function maxWithdraw(address owner) external view returns (uint256) {
        if (paused) {
            return 0;
        }
        if (totalShares > 0 && totalAssets() == 0) {
            return 0;
        }
        uint256 unlocked = _unlockedSharesOf(owner);
        uint256 cash = CollateralToken(asset).balanceOf(address(this));
        if (unlocked == 0 || cash == 0) {
            return 0;
        }
        uint256 byCollateral = previewRedeem(unlocked);
        return byCollateral < cash ? byCollateral : cash;
    }

    function deposit(
        uint256 assets,
        address receiver
    ) external whenNotPaused nonReentrant returns (uint256 shares) {
        require(assets > 0 && receiver != address(0), "invalid deposit");
        _syncMargin();
        shares = previewDeposit(assets);
        require(shares > 0, "zero shares");

        accountedAssets += assets;
        totalShares += shares;
        balanceOf[receiver] += shares;
        require(CollateralToken(asset).transferFrom(msg.sender, address(this), assets), "transfer failed");

        if (postOpHook != address(0)) {
            IVaultHook(postOpHook).afterVaultOp(msg.sender, assets);
        }

        emit Transfer(address(0), receiver, shares);
        emit Deposit(msg.sender, receiver, assets, shares);
    }

    function mint(
        uint256 shares,
        address receiver
    ) external whenNotPaused nonReentrant returns (uint256 assets) {
        require(shares > 0 && receiver != address(0), "invalid mint");
        _syncMargin();
        assets = previewMint(shares);
        require(assets > 0, "zero assets");

        accountedAssets += assets;
        totalShares += shares;
        balanceOf[receiver] += shares;
        require(CollateralToken(asset).transferFrom(msg.sender, address(this), assets), "transfer failed");

        if (postOpHook != address(0)) {
            IVaultHook(postOpHook).afterVaultOp(msg.sender, assets);
        }

        emit Transfer(address(0), receiver, shares);
        emit Deposit(msg.sender, receiver, assets, shares);
    }

    function withdraw(
        uint256 assets,
        address receiver,
        address owner
    ) external whenNotPaused nonReentrant returns (uint256 shares) {
        require(assets > 0 && receiver != address(0), "invalid withdraw");
        _syncMargin();
        shares = previewWithdraw(assets);
        require(shares > 0, "zero shares");
        _spendAllowanceIfNeeded(owner, msg.sender, shares);
        require(balanceOf[owner] >= shares, "insufficient shares");

        uint256 remaining = balanceOf[owner] - shares;
        _enforceHealthy(owner, remaining);

        balanceOf[owner] = remaining;
        totalShares -= shares;
        accountedAssets -= assets;
        require(CollateralToken(asset).transfer(receiver, assets), "transfer failed");

        if (postOpHook != address(0)) {
            IVaultHook(postOpHook).afterVaultOp(msg.sender, assets);
        }

        emit Transfer(owner, address(0), shares);
        emit Withdraw(msg.sender, receiver, owner, assets, shares);
    }

    function redeem(
        uint256 shares,
        address receiver,
        address owner
    ) external whenNotPaused nonReentrant returns (uint256 assets) {
        require(shares > 0 && receiver != address(0), "invalid redeem");
        _syncMargin();
        _spendAllowanceIfNeeded(owner, msg.sender, shares);
        require(balanceOf[owner] >= shares, "insufficient shares");

        assets = previewRedeem(shares);
        require(assets > 0, "zero assets");

        uint256 remaining = balanceOf[owner] - shares;
        _enforceHealthy(owner, remaining);

        balanceOf[owner] = remaining;
        totalShares -= shares;
        accountedAssets -= assets;
        require(CollateralToken(asset).transfer(receiver, assets), "transfer failed");

        if (postOpHook != address(0)) {
            IVaultHook(postOpHook).afterVaultOp(msg.sender, assets);
        }

        emit Transfer(owner, address(0), shares);
        emit Withdraw(msg.sender, receiver, owner, assets, shares);
    }

    function approve(address spender, uint256 shares) external returns (bool) {
        allowance[msg.sender][spender] = shares;
        emit Approval(msg.sender, spender, shares);
        return true;
    }

    function transfer(address to, uint256 shares) external whenNotPaused nonReentrant returns (bool) {
        _transferShares(msg.sender, to, shares);
        return true;
    }

    function transferFrom(
        address from,
        address to,
        uint256 shares
    ) external whenNotPaused nonReentrant returns (bool) {
        _spendAllowanceIfNeeded(from, msg.sender, shares);
        _transferShares(from, to, shares);
        return true;
    }

    function donateYield(uint256 assets) external whenNotPaused nonReentrant {
        require(assets > 0 && totalShares > 0, "invalid yield");
        _syncMargin();
        accountedAssets += assets;
        require(CollateralToken(asset).transferFrom(msg.sender, address(this), assets), "transfer failed");
    }

    function recordInterestAccrued(uint256 interestAssets) external onlyMarginEngine {
        accountedAssets += interestAssets;
    }

    function recordBadDebt(uint256 assets) external onlyMarginEngine {
        require(assets <= accountedAssets, "bad debt exceeds assets");
        accountedAssets -= assets;
        emit BadDebtRecorded(assets);
    }

    function recordStrategyYield(uint256 yieldAssets) external onlyStrategyController {
        accountedAssets += yieldAssets;
    }

    function recordStrategyLoss(uint256 lossAssets) external onlyStrategyController {
        require(lossAssets <= accountedAssets, "loss exceeds assets");
        accountedAssets -= lossAssets;
        emit StrategyLossRecorded(lossAssets);
    }

    function lendToMargin(address borrower, uint256 assets) external onlyMarginEngine whenNotPaused {
        require(CollateralToken(asset).transfer(borrower, assets), "lend transfer failed");
    }

    function transferOutToStrategy(address adapter, uint256 assets) external onlyStrategyController {
        require(CollateralToken(asset).transfer(adapter, assets), "strategy transfer failed");
    }

    function seizeBorrowerShares(address borrower, address recipient, uint256 shares) external onlyMarginEngine {
        require(balanceOf[borrower] >= shares, "insufficient borrower shares");
        balanceOf[borrower] -= shares;
        balanceOf[recipient] += shares;
        emit Transfer(borrower, recipient, shares);
    }

    function _unlockedSharesOf(address owner) internal view returns (uint256) {
        uint256 userShares = balanceOf[owner];
        if (crossMarginEngine == address(0) || userShares == 0) {
            return userShares;
        }
        uint256 debt = ICrossMarginEngine(crossMarginEngine).currentDebtOf(owner);
        if (debt == 0) {
            return userShares;
        }
        if (!ICrossMarginEngine(crossMarginEngine).isAccountHealthy(owner, userShares)) {
            return 0;
        }
        uint256 cfBps = uint256(IMarginViewExt(crossMarginEngine).collateralFactorBps());
        uint256 reqValue = FixedPointMath.mulDivUp(debt, FixedPointMath.BPS, cfBps);
        address oracleAddr = IMarginViewExt(crossMarginEngine).oracle();
        uint256 priceWad = oracleAddr == address(0)
            ? FixedPointMath.WAD
            : IOracleAggregator(oracleAddr).getCollateralPriceWad();
        uint256 reqAssets = FixedPointMath.mulDivUp(reqValue, FixedPointMath.WAD, priceWad);
        uint256 supply = totalShares;
        uint256 managed = totalAssets();
        if (managed == 0) {
            return 0;
        }
        uint256 reqShares = supply == 0
            ? reqAssets
            : FixedPointMath.mulDivUp(reqAssets, supply, managed);
        return reqShares >= userShares ? 0 : userShares - reqShares;
    }

    function _transferShares(address from, address to, uint256 shares) internal {
        require(to != address(0), "zero recipient");
        _syncMargin();
        require(balanceOf[from] >= shares, "insufficient shares");
        uint256 remaining = balanceOf[from] - shares;
        _enforceHealthy(from, remaining);
        balanceOf[from] = remaining;
        balanceOf[to] += shares;
        emit Transfer(from, to, shares);
    }

    function _spendAllowanceIfNeeded(address owner, address spender, uint256 shares) internal {
        if (owner == spender) {
            return;
        }
        uint256 allowed = allowance[owner][spender];
        if (allowed != type(uint256).max) {
            require(allowed >= shares, "insufficient allowance");
            allowance[owner][spender] = allowed - shares;
        }
    }

    function _syncMargin() internal {
        if (crossMarginEngine != address(0)) {
            ICrossMarginEngine(crossMarginEngine).accrueInterest();
        }
    }

    function _enforceHealthy(address account, uint256 candidateShares) internal view {
        if (crossMarginEngine != address(0)) {
            require(ICrossMarginEngine(crossMarginEngine).isAccountHealthy(account, candidateShares), "unhealthy");
        }
    }
}
