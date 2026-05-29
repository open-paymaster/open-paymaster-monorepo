// SPDX-License-Identifier: MIT

pragma solidity ^0.8.28;

// External
import {
    ERC4337Utils,
    PackedUserOperation
} from "@openzeppelin/contracts/account/utils/draft-ERC4337Utils.sol";
import {IEntryPoint} from "@openzeppelin/contracts/interfaces/draft-IERC4337.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Permit.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
// Internal
import {PaymasterCore} from "./PaymasterCore.sol";
import {ERC6909NativeVault} from "./ERC6909NativeVault.sol";
import {IOracle} from "../interfaces/IOracle.sol";
import {IERC3009} from "../interfaces/IERC3009.sol";
import {IPermit2} from "../interfaces/IPermit2.sol";
import {ISignatureTransfer} from "../interfaces/IPermit2.sol";
import {IOpenPaymaster} from "../interfaces/IOpenPaymaster.sol";

/// @title OpenPaymaster
/// @notice A trustless paymaster that allows users to pay for gas fees with any token.
///
/// While most ERC-4337 paymasters are designed to be owned and operated by a third party and support a single token,
/// this paymaster is fully decentralized and ungoverned, and supports any token by initializing new pools.
///
/// Roles:
/// - Liquidity Providers: provides ETH to the paymaster determining which tokens they're willing to support,
///  earning a yield from LPFees paid by the users. LP's can add and withdraw liquidity at any time.
///
/// - Users: uses the paymaster to pay for gas with any token, paying a premium price of LPFees + RebalancingFees,
///  to the LP's and Rebalancers respectively, which maintains the system economically sustainable and healthy.
///
/// - Rebalancers: refill the pool with ETH by buying tokens at a discount price of RebalancingFees, leveraging
/// arbitrage opportunities by reselling on the secondary market, while keeping the pools filled with native reserves.
///
/// TODO:
/// - Optionally invest idle ETH and token reserves into a yield-bearing protocol, to generate an extra yield for the LP's.
/// - Rework `rebalancingFeeBps` to be a relationship between the token reserves and the eth reserves.
///   A curve may be implemented where the rebalancing the fee is maximum at minimun eth reserves and minimum at maximum eth reserves.
///
contract OpenPaymaster is PaymasterCore, ERC6909NativeVault, IOpenPaymaster {
    using ERC4337Utils for PackedUserOperation;
    using SafeERC20 for IERC20;
    using Math for *;

    /// @dev The address of the designated staker who can unstake the paymaster's stake.
    address immutable designatedStaker;

    /// @dev Mapping of initialized pools keyed by `poolId`
    mapping(uint256 poolId => Pool pool) public pools;

    constructor(address _designatedStaker) {
        designatedStaker = _designatedStaker;
    }

    /// @dev Deterministic pool identifier derived from its parameters.
    function poolId(IERC20 token, IOracle oracle, uint24 lpFeeBps, uint24 rebalancingFeeBps)
        public
        pure
        returns (uint256)
    {
        return uint256(keccak256(abi.encode(token, oracle, lpFeeBps, rebalancingFeeBps)));
    }

    /// @dev Initializes a new pool for `token` with a specific `oracle` and fee configuration.
    function initializePool(IERC20 token, IOracle oracle, uint24 lpFeeBps, uint24 rebalancingFeeBps)
        public
    {
        uint256 id = poolId(token, oracle, lpFeeBps, rebalancingFeeBps);
        require(address(pools[id].token) == address(0), PoolAlreadyInitialized(id));

        require(address(token) != address(0), InvalidToken(address(token)));
        require(address(oracle) != address(0), InvalidOracle(address(oracle)));
        require(
            lpFeeBps + rebalancingFeeBps <= 10000, InvalidPoolFeeBps(lpFeeBps, rebalancingFeeBps)
        );

        pools[id] = Pool({
            token: token, oracle: oracle, lpFeeBps: lpFeeBps, rebalancingFeeBps: rebalancingFeeBps
        });

        emit PoolInitialized(id, address(token), address(oracle), lpFeeBps, rebalancingFeeBps);
    }

    /// @dev Disable since depositors needs to specify which pool they're depositing liquidity for.
    function deposit() public payable virtual override {
        revert("Use deposit(uint256 assets, address receiver, uint256 id) instead.");
    }

    /// @dev Disable since depositors needs to specify which pool they're withdrawing liquidity from.
    function withdraw(address payable, uint256) public virtual override {
        revert("Use withdraw(uint256 assets, address receiver, address owner, uint256 id) instead.");
    }

    /// @dev Deposits `assets` of ETH into the paymaster for the specified `receiver` and `id`.
    function deposit(uint256 assets, address receiver, uint256 id)
        public
        payable
        virtual
        override
        returns (uint256)
    {
        // deposit ETH to the entry point in name of this paymaster.
        PaymasterCore.deposit();
        // accounts the assets and mints shares to the caller.
        return super.deposit(uint256(assets), receiver, id);
    }

    /// @dev Withdraws `assets` of ETH from the paymaster for the specified `receiver` and `id`.
    function withdraw(uint256 assets, address receiver, address owner, uint256 id)
        public
        virtual
        override
        returns (uint256)
    {
        // burns shares and decreases the assets.
        uint256 shares = super.withdraw(uint256(assets), receiver, owner, id);
        // withdraw ETH from the entry point in name of this paymaster.
        PaymasterCore.withdraw(payable(receiver), uint256(assets));
        return shares;
    }

    /// @inheritdoc PaymasterCore
    function _authorizeWithdraw() internal virtual override {
        // no-op.
    }

    /// @inheritdoc PaymasterCore
    function _authorizeUnstake() internal virtual override {
        require(msg.sender == designatedStaker, "msg.sender!=designatedStaker");
    }

    /// @dev Validates the user operation and returns the context and validation data.
    ///
    /// The paymaster is prefunded with the selected payment mode that must be encoded in the `paymasterData`.
    ///
    /// Paymaster data layout: abi.encode(uint256 poolId, uint8 mode, bytes paymentData)
    ///  uint256 poolId        — identifies the pool (use {poolId} to compute it off-chain)
    ///  uint8 paymentMode            — payment collection method (see {PaymentMode})
    ///  bytes paymentData     — ABI-encoded, mode-specific authorization data (empty for TRANSFER_FROM)
    ///
    function _validatePaymasterUserOp(PackedUserOperation calldata userOp, bytes32, uint256 maxCost)
        internal
        virtual
        override
        returns (bytes memory context, uint256 validationData)
    {
        // decode the pool id, payment mode, and mode-specific authorization data
        (uint256 poolId_, uint8 paymentMode, bytes memory paymentData) =
            abi.decode(userOp.paymasterData(), (uint256, uint8, bytes));

        // verify the pool is initialized
        Pool memory pool = pools[poolId_];
        require(address(pool.token) != address(0), PoolNotInitialized(poolId_));

        // verify the pool has enough eth reserves to cover the gas cost
        require(getPoolEthReserves(poolId_) >= maxCost, PoolNotEnoughEthReserves(maxCost));

        // query the token price from oracle
        uint256 tokenPriceInEth = pool.oracle.getTokenPriceInEth(address(pool.token));

        // query the fees in basis points for the token pool
        uint24 feesBps = pool.lpFeeBps + pool.rebalancingFeeBps;

        // calculate the max possible user operation cost to prefund
        uint256 gasCost = _gasCost(maxCost, userOp.maxFeePerGas());
        uint256 prefund = _erc20Cost(gasCost, tokenPriceInEth, feesBps);

        // collect the prefund from the user according to the payment mode
        if (!_prefund(userOp.sender, address(pool.token), paymentMode, paymentData, prefund)) {
            return (bytes(""), ERC4337Utils.SIG_VALIDATION_FAILED);
        }

        // encode context for postOp
        context = abi.encode(userOp.sender, poolId_, pool.token, tokenPriceInEth, feesBps, prefund);

        return (context, validationData);
    }

    /// @dev Collects `amount` of `token` from `sender` using the given payment mode.
    ///
    /// Supported payment modes:
    /// - 0: {PaymentMode.ERC20_TRANSFER_FROM} plain ERC-20 transferFrom (requires prior ERC20 approval)
    /// - 1: {PaymentMode.ERC2612_PERMIT} EIP-2612 permit + transferFrom (gasless)
    /// - 2: {PaymentMode.ERC3009_AUTHORIZATION} ERC-3009 receiveWithAuthorization (gasless)
    /// - 3: {PaymentMode.PERMIT2_SIGNATURE_TRANSFER} Uniswap Permit2 SignatureTransfer (requires prior Permit2 ERC20 approval)
    ///
    /// TBD: Maybe turn into a library, like "PaymentMode.sol" or "Modded transfer from"
    ///
    function _prefund(
        address sender,
        address token,
        uint8 paymentMode,
        bytes memory paymentData,
        uint256 amount
    ) internal virtual returns (bool) {
        if (paymentMode == uint8(PaymentMode.ERC20_TRANSFER_FROM)) {
            return IERC20(token).trySafeTransferFrom(sender, address(this), amount);
        }

        if (paymentMode == uint8(PaymentMode.ERC2612_PERMIT)) {
            (uint256 deadline, uint8 v, bytes32 r, bytes32 s) =
                abi.decode(paymentData, (uint256, uint8, bytes32, bytes32));
            IERC20Permit(token).permit(sender, address(this), amount, deadline, v, r, s);
            IERC20(token).safeTransferFrom(sender, address(this), amount);
            return true;
        }

        if (paymentMode == uint8(PaymentMode.ERC3009_AUTHORIZATION)) {
            (
                uint256 validAfter,
                uint256 validBefore,
                bytes32 nonce,
                uint8 v,
                bytes32 r,
                bytes32 s
            ) = abi.decode(paymentData, (uint256, uint256, bytes32, uint8, bytes32, bytes32));
            IERC3009(token)
                .receiveWithAuthorization(
                    sender, address(this), amount, validAfter, validBefore, nonce, v, r, s
                );
            return true;
        }

        if (paymentMode == uint8(PaymentMode.PERMIT2_SIGNATURE_TRANSFER)) {
            (uint256 nonce, uint256 deadline, bytes memory signature) =
                abi.decode(paymentData, (uint256, uint256, bytes));
            permit2()
                .permitTransferFrom(
                    ISignatureTransfer.PermitTransferFrom({
                        permitted: ISignatureTransfer.TokenPermissions({
                            token: token, amount: amount
                        }),
                        nonce: nonce,
                        deadline: deadline
                    }),
                    ISignatureTransfer.SignatureTransferDetails({
                            to: address(this), requestedAmount: amount
                        }),
                    sender,
                    signature
                );
            return true;
        } else {
            revert UnsupportedPaymentMode(paymentMode);
        }
    }

    /// @dev Refunds the excess token amount to the user and tracks the token reserves and eth consumed by this pool.
    function _postOp(
        PostOpMode,
        bytes calldata context,
        uint256 actualGasCost,
        uint256 actualUserOpFeePerGas
    ) internal virtual override {
        (
            address sender,
            uint256 poolId_,
            address token,
            uint256 tokenPriceInEth,
            uint256 feesBps,
            uint256 prefund
        ) = abi.decode(context, (address, uint256, address, uint256, uint256, uint256));

        // NOTE: `actualGasCostInEth` depends on `postOpCost`, which MUST be observed in runtime and adjusted in {_gasCost}.
        // If the adjusted `postOpCost` doesn't match the actual `postOpCost`, the paymaster will refund an incorrect amount.
        uint256 actualGasCostInEth = _gasCost(actualGasCost, actualUserOpFeePerGas);
        uint256 actualTokenAmount = _erc20Cost(actualGasCostInEth, tokenPriceInEth, feesBps);

        // refund the excess token amount to the user
        _refund(sender, token, prefund - actualTokenAmount);

        // track token reserves and eth consumed by this pool
        _decreaseAssets(poolId_, actualGasCostInEth);
    }

    /// @dev Refunds `amount` of `token` to `sender`.
    function _refund(address sender, address token, uint256 amount) internal virtual {
        IERC20(token).safeTransfer(sender, amount);
    }

    /// @dev Calculates the gas cost of the user operation.
    function _gasCost(uint256 cost, uint256 feePerGas)
        internal
        view
        virtual
        returns (uint256 gasCost)
    {
        return (cost + _postOpCost() * feePerGas);
    }

    /// @dev Calculates the cost of the user operation in tokens.
    /// @param gasCost The cost of the user operation in ETH (wei).
    /// @param tokenPrice The price of the token in ETH (wei per 1e18 token units).
    /// @param feesBps The fees in basis points. i.e 100bps = 1%
    /// @return erc20CostWithFees The cost of the user operation in token base units, including fees.
    /// NOTE: If 1 token costs 0.0004 ETH, tokenPrice = 4e14 wei per 1e18 token units.
    /// To get tokens needed: tokens = gasCost * 1e18 / tokenPrice
    function _erc20Cost(uint256 gasCost, uint256 tokenPrice, uint256 feesBps)
        internal
        view
        virtual
        returns (uint256 erc20CostWithFees)
    {
        uint256 baseErc20Cost = gasCost.mulDiv(_tokenPriceDenominator(), tokenPrice);
        erc20CostWithFees = baseErc20Cost + ((baseErc20Cost * feesBps) / 10000);
    }

    /// @dev Denominator used for interpreting the `tokenPrice` returned by {_fetchDetails}
    // as "fixed point" in {_erc20Cost}.
    function _tokenPriceDenominator() internal view virtual returns (uint256) {
        return 1e18;
    }

    /// @dev Sets the post-operation cost.
    /// WARNING: This value must be calibrated empirically.
    function _postOpCost() internal pure returns (uint256) {
        return 19_137;
    }

    /// @dev Allows any permissionless rebalancer to buy token reserves from a pool at a discount,
    /// replenishing its ETH reserves. The discount is `rebalancingFeeBps` of the oracle price,
    /// providing an arbitrage incentive to keep pools solvent.
    function rebalance(uint256 poolId_, uint256 tokenAmount, address receiver)
        public
        payable
        returns (uint256 ethAmountAfterDiscount)
    {
        require(tokenAmount > 0, InvalidAmount(tokenAmount));

        Pool memory pool = pools[poolId_];
        require(address(pool.oracle) != address(0), PoolNotInitialized(poolId_));
        require(
            getPoolTokenReserves(poolId_) >= tokenAmount, PoolNotEnoughTokenReserves(tokenAmount)
        );

        // query the token price from oracle
        uint256 tokenPriceInEth = pool.oracle.getTokenPriceInEth(address(pool.token));

        // calculate the required eth amount for buying the token amount
        uint256 ethAmount = (tokenAmount * tokenPriceInEth) / 1e18;

        // The rebalancer pays base cost + LP fee only, keeping the rebalancing fee as profit.
        // ethAmount already includes both fees (it was priced as gas × (1 + lpFee + rebalancingFee)).
        // Stripping out the rebalancing fee portion: ethAmount × (1 + lpFee) / (1 + lpFee + rebalancingFee).
        // This ensures LP earns exactly lpFee and rebalancer earns exactly rebalancingFee of actual gas cost.
        uint256 totalFeeBps = uint256(pool.lpFeeBps) + uint256(pool.rebalancingFeeBps);
        ethAmountAfterDiscount = (ethAmount * (10000 + pool.lpFeeBps)) / (10000 + totalFeeBps);

        require(
            msg.value >= ethAmountAfterDiscount, NotEnoughEthSent(msg.value, ethAmountAfterDiscount)
        );

        // track the eth added to the pool and the tokens leaving it
        _increaseAssets(poolId_, ethAmountAfterDiscount);

        // put the eth into the entrypoint
        entryPoint().depositTo{value: ethAmountAfterDiscount}(address(this));

        // send the bought tokens to the receiver
        IERC20(pool.token).safeTransfer(receiver, tokenAmount);

        // refund any excess eth to the rebalancer
        uint256 excessEth = msg.value - ethAmountAfterDiscount;
        if (excessEth > 0) payable(msg.sender).transfer(excessEth);

        emit PoolRebalanced(poolId_, ethAmountAfterDiscount, tokenAmount);
    }

    // returns the ETH reserves for a given pool
    function getPoolEthReserves(uint256 poolId_) public view returns (uint256) {
        return totalAssets(poolId_);
    }

    // returns the token reserves for a given pool
    function getPoolTokenReserves(uint256 poolId_) public view returns (uint256) {
        return pools[poolId_].token.balanceOf(address(this));
    }

    /// @dev Canonical Uniswap Permit2 deployment address
    function permit2() public view virtual returns (IPermit2) {
        return IPermit2(0x000000000022D473030F116dDEE9F6B43aC78BA3);
    }
}
