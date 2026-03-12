// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// External
import {PackedUserOperation} from "@openzeppelin/contracts/interfaces/draft-IERC4337.sol";
import {ERC4337Utils} from "@openzeppelin/contracts/account/utils/draft-ERC4337Utils.sol";
import {Test} from "forge-std/Test.sol";

/**
 * @title UserOpHelper
 * @notice Helper contract for constructing and signing UserOperations in tests
 */
contract UserOpHelper is Test {
    using ERC4337Utils for PackedUserOperation;

    struct GasConfiguration {
        uint256 callGasLimit; // The amount of gas to allocate the main execution call
        uint256 verificationGasLimit; //The amount of gas to allocate for the verification step
        uint256 preVerificationGas; // Extra gas to pay the bundler
        uint256 paymasterVerificationGasLimit; // The amount of gas to allocate for the paymaster validation code (only if paymaster exists)
        uint256 paymasterPostOpGasLimit; // The amount of gas to allocate for the paymaster post-operation code (only if paymaster exists)
        uint256 maxFeePerGas; // Maximum fee per gas (similar to EIP-1559 max_fee_per_gas)
        uint256 maxPriorityFeePerGas; // Maximum priority fee per gas (similar to EIP-1559 max_priority_fee_per_gas)
    }

    /**
     * @dev Constructs a basic UserOperation for testing
     */
    function buildUserOp(
        address sender,
        uint256 nonce,
        bytes memory callData,
        bytes memory paymasterAndData,
        uint256 verificationGasLimit,
        uint256 callGasLimit,
        uint256 preVerificationGas,
        uint256 maxPriorityFeePerGas,
        uint256 maxFeePerGas
    ) public pure returns (PackedUserOperation memory userOp) {
        userOp = PackedUserOperation({
            sender: sender,
            nonce: nonce,
            initCode: "",
            callData: callData,
            accountGasLimits: bytes32(
                abi.encodePacked(uint128(verificationGasLimit), uint128(callGasLimit))
            ),
            preVerificationGas: preVerificationGas,
            gasFees: bytes32(
                abi.encodePacked(uint128(maxPriorityFeePerGas), uint128(maxFeePerGas))
            ),
            paymasterAndData: paymasterAndData,
            signature: ""
        });
    }

    /**
     * @dev Builds paymaster data for the OpenPaymaster.
     *
     * paymasterData layout (after the paymaster address + gas limit prefix):
     *   abi.encode(uint256 poolId, uint8 mode, bytes paymentData)
     *
     * poolId is computed via OpenPaymaster.poolIdFor(token, oracle, lpFeeBps, rebalancingFeeBps).
     *
     * mode 0 — TRANSFER_FROM:          paymentData = ""
     * mode 1 — ERC2612_PERMIT:         paymentData = abi.encode(deadline, v, r, s)
     * mode 2 — ERC3009_AUTHORIZATION:  paymentData = abi.encode(validAfter, validBefore, nonce, v, r, s)
     * mode 3 — PERMIT2:                paymentData = abi.encode(nonce, deadline, signature)
     */
    function buildPaymasterData(
        address paymaster,
        uint128 paymasterVerificationGasLimit,
        uint128 paymasterPostOpGasLimit,
        uint256 poolId,
        uint8 mode,
        bytes memory paymentData
    ) public pure returns (bytes memory) {
        return abi.encodePacked(
            paymaster,
            paymasterVerificationGasLimit,
            paymasterPostOpGasLimit,
            abi.encode(poolId, mode, paymentData)
        );
    }

    /**
     * @dev Signs a UserOperation with the given private key
     */
    function signUserOp(PackedUserOperation calldata userOp, uint256 privateKey, address entryPoint)
        public
        view
        returns (PackedUserOperation memory signedUserOp)
    {
        bytes32 userOpHash = userOp.hash(entryPoint);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(privateKey, userOpHash);

        return PackedUserOperation({
            sender: userOp.sender,
            nonce: userOp.nonce,
            initCode: userOp.initCode,
            callData: userOp.callData,
            accountGasLimits: userOp.accountGasLimits,
            preVerificationGas: userOp.preVerificationGas,
            gasFees: userOp.gasFees,
            paymasterAndData: userOp.paymasterAndData,
            signature: abi.encodePacked(r, s, v)
        });
    }
}
