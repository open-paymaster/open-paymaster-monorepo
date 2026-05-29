// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IPaymaster} from "@openzeppelin/contracts/interfaces/draft-IERC4337.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IOracle} from "./IOracle.sol";
import {PackedUserOperation} from "@openzeppelin/contracts/interfaces/draft-IERC4337.sol";
import {IEntryPoint} from "@openzeppelin/contracts/interfaces/draft-IERC4337.sol";

interface IOpenPaymaster is IPaymaster {
    struct Pool {
        // the token that the pool accepts as gas payment
        IERC20 token;
        // the oracle that provides the token price in ETH
        IOracle oracle;
        // the pool LP fee expressed in basis points (bps), i.e: 100 bps = 1%
        uint24 lpFeeBps;
        // the pool rebalancing fee expressed in basis points (bps), i.e: 100 bps = 1%
        uint24 rebalancingFeeBps;
    }

    enum PaymentMode {
        ERC20_TRANSFER_FROM,
        ERC2612_PERMIT,
        ERC3009_AUTHORIZATION,
        PERMIT2_SIGNATURE_TRANSFER
    }

    /// @dev Emitted when a new pool is initialized
    event PoolInitialized(
        uint256 indexed poolId,
        address indexed token,
        address oracle,
        uint24 lpFeeBps,
        uint24 rebalancingFeeBps
    );

    /// @dev Emitted when a pool is rebalanced
    event PoolRebalanced(uint256 indexed poolId, uint256 ethAmount, uint256 tokenAmount);

    /// @dev Thrown when a pool is already initialized
    error PoolAlreadyInitialized(uint256 poolId);

    /// @dev Thrown when a pool is not initialized
    error PoolNotInitialized(uint256 poolId);

    /// @dev Thrown when a pool does not have enough eth reserves
    error PoolNotEnoughEthReserves(uint256 ethRequired);

    /// @dev Thrown when a pool does not have enough token reserves
    error PoolNotEnoughTokenReserves(uint256 tokensRequired);

    /// @dev Thrown when an invalid token is provided
    error InvalidToken(address token);

    /// @dev Thrown when an invalid oracle is provided
    error InvalidOracle(address oracle);

    /// @dev Thrown when an invalid pool fee configuration is provided
    error InvalidPoolFeeBps(uint24 lpFeeBps, uint24 rebalancingFeeBps);

    /// @dev Thrown when not enough eth is sent
    error NotEnoughEthSent(uint256 ethSent, uint256 ethRequired);

    /// @dev Thrown when an invalid amount is provided
    error InvalidAmount(uint256 amount);

    /// @dev Thrown when an unsupported payment mode is provided
    error UnsupportedPaymentMode(uint8 mode);

    // function poolId(IERC20 token, IOracle oracle, uint24 lpFeeBps, uint24 rebalancingFeeBps) public pure returns (uint256);

    // function initializePool(IERC20 token, IOracle oracle, uint24 lpFeeBps, uint24 rebalancingFeeBps) public;

    // function _validatePaymasterUserOp(PackedUserOperation calldata userOp, bytes32, uint256 maxCost) internal virtual returns (bytes memory context, uint256 validationData);

    // function _prefund(address sender, address token, uint8 mode, bytes memory paymentData, uint256 amount) internal virtual returns (bool);

    // function _postOp(PostOpMode mode, bytes calldata context, uint256 actualGasCost, uint256 actualUserOpFeePerGas) internal virtual;

    // function _refund(address sender, address token, uint256 amount) internal virtual;

    // function _gasCost(uint256 cost, uint256 feePerGas) internal view virtual returns (uint256 gasCost);

    // function _erc20Cost(uint256 gasCost, uint256 tokenPrice, uint256 feesBps) internal view virtual returns (uint256 erc20CostWithFees);

    // function _tokenPriceDenominator() internal view virtual returns (uint256);

    // function _postOpCost() internal pure virtual returns (uint256);

    // function rebalance(uint256 poolId_, uint256 tokenAmount, address receiver) public payable returns (uint256 ethAmountAfterDiscount);

    // function getPoolTokenReserves(uint256 poolId_) public view virtual returns (uint256);

    // function getPoolEthReserves(uint256 poolId_) public view virtual returns (uint256);

    // function entryPoint() public view virtual returns (IEntryPoint);
}
