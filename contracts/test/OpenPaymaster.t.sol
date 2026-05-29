// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// External
import {EntryPoint} from "@eth-infinitism/account-abstraction/contracts/core/EntryPoint.sol";
import {ERC4337Utils} from "@openzeppelin/contracts/account/utils/draft-ERC4337Utils.sol";
import {PackedUserOperation} from "@openzeppelin/contracts/interfaces/draft-IERC4337.sol";
import {IEntryPoint} from "@openzeppelin/contracts/interfaces/draft-IERC4337.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {IERC1271} from "@openzeppelin/contracts/interfaces/IERC1271.sol";
// Internal
import {OpenPaymaster} from "../contracts/core/OpenPaymaster.sol";
import {IOpenPaymaster} from "../contracts/interfaces/IOpenPaymaster.sol";
import {IOracle} from "../contracts/interfaces/IOracle.sol";
import {UserOpHelper} from "../test/utils/UserOpHelper.sol";
// Mocks
import {SimpleAccount7702Mock} from "../test/mocks/SimpleAccount7702Mock.sol";
import {ERC20Mock} from "../test/mocks/ERC20Mock.sol";
import {OracleMock} from "../test/mocks/OracleMock.sol";
// Test
import {Test, Vm} from "forge-std/Test.sol";
import {console} from "forge-std/console.sol";

contract OpenPaymasterTest is Test, UserOpHelper {
    using ERC4337Utils for *;
    using SafeCast for *;

    // The ERC-4337 EntryPoint Singleton
    EntryPoint public entryPoint;
    // The ERC-4337 bundler
    address public bundler;

    // Someone providing liquidity to the pool
    address public lp;

    // Someone rebalancing the pool
    address public rebalancer;

    // The OpenPaymaster contract being tested
    OpenPaymaster public paymaster;

    // An ERC-20 token accepted by a particular [ETH, token] pool
    ERC20Mock public token;

    // The ID of the token pool
    uint256 public poolId;

    // The Oracle Mock
    OracleMock public oracleMock;

    // The EOA that will get sponsored by the paymaster
    address EOA;
    // The private key of the EOA used to sign the user operations
    uint256 EOAPrivateKey;

    // An OpenZeppelin ERC-4337 7702 Account Instance to delegate to
    SimpleAccount7702Mock public account;

    // Someone receiving tokens from "EOA" because of the sponsored userop
    address receiver;

    // The address authorized to unstake the paymaster's stake
    address designatedStaker;

    function setUp() public {
        // deploy the entrypoint
        deployCodeTo(
            "account-abstraction/contracts/core/EntryPoint.sol",
            address(ERC4337Utils.ENTRYPOINT_V08)
        );
        entryPoint = EntryPoint(payable(address(ERC4337Utils.ENTRYPOINT_V08)));

        // deploy the oracle mock
        oracleMock = new OracleMock();

        // deploy the paymaster
        designatedStaker = makeAddr("designatedStaker");
        paymaster = new OpenPaymaster(designatedStaker);

        // create a ERC20 with permit (simulating USDC)
        token = new ERC20Mock(18);

        // Set token price: 1 token = 1 ETH (1:1 for readable test output)
        oracleMock.setTokenPriceInEth(address(token), 1e18);

        // Deploy the ECDSA account to delegate to
        account = new SimpleAccount7702Mock();

        // initialize the pool and derive its deterministic id
        paymaster.initializePool(IERC20(address(token)), IOracle(address(oracleMock)), 100, 100);
        poolId = paymaster.poolId(IERC20(address(token)), IOracle(address(oracleMock)), 100, 100);

        // create accounts
        (bundler) = makeAddr("bundler");
        (lp) = makeAddr("lp");
        (rebalancer) = makeAddr("rebalancer");
        (EOA, EOAPrivateKey) = makeAddrAndKey("EOA");
        (receiver) = makeAddr("receiver");

        // fund bundler
        vm.deal(bundler, 1e18);

        // fund lp
        vm.deal(lp, 100e18);

        // fund rebalancer
        vm.deal(rebalancer, 1e18);
    }

    // EIP-7702 tests require Foundry nightly with Vm.SignedDelegation support
    function test_eip7702_delegation() public {
        assertEq(address(EOA).code.length, 0);
        Vm.SignedDelegation memory signedDelegation =
            vm.signDelegation(address(account), EOAPrivateKey);
        vm.attachDelegation(signedDelegation);
        bytes memory expectedCode = abi.encodePacked(hex"ef0100", address(account));
        assertEq(address(EOA).code, expectedCode);
    }

    function test_ERC1271_signature() public {
        Vm.SignedDelegation memory signedDelegation =
            vm.signDelegation(address(account), EOAPrivateKey);
        vm.attachDelegation(signedDelegation);
        string memory text = "Hello, world!";
        bytes32 hash = keccak256(abi.encodePacked("\x19Ethereum Signed Message:\n13", text));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(EOAPrivateKey, hash);
        bytes memory signature = abi.encodePacked(r, s, v);
        bytes4 result = IERC1271(EOA).isValidSignature(hash, signature);
        assertEq(result, IERC1271.isValidSignature.selector);
    }

    function test_sponsor_user_operation_ERC20_TRANSFER_FROM() public {
        // 1. EOA has 1000 tokens but no eth.
        token.mint(EOA, 1000e18);
        assertEq(token.balanceOf(EOA), 1000e18);

        // These doesn't have any native currency at first.
        uint256 userBalanceBefore = EOA.balance;
        uint256 paymasterBalanceBefore = address(paymaster).balance;
        uint256 entrypointBalanceBefore = entryPoint.balanceOf(address(paymaster));
        assertEq(userBalanceBefore, 0, "user balance should be 0");
        assertEq(paymasterBalanceBefore, 0, "paymaster balance should be 0");
        assertEq(entrypointBalanceBefore, 0, "entrypoint balance should be 0");

        // These have some native currency at first.
        uint256 lpBalanceBefore = lp.balance;
        uint256 rebalancerBalanceBefore = rebalancer.balance;
        uint256 bundlerBalanceBefore = bundler.balance;
        assertGt(lpBalanceBefore, 0, "lp balance should be greater than 0");
        assertGt(rebalancerBalanceBefore, 0, "rebalancer balance should be greater than 0");
        assertGt(bundlerBalanceBefore, 0, "bundler balance should be greater than 0");

        // These have some tokens at first.
        uint256 userTokensBefore = token.balanceOf(EOA);
        assertGt(userTokensBefore, 0, "user tokens should be greater than 0");

        // These don't have any tokens at first.
        uint256 lpTokensBefore = token.balanceOf(lp);
        uint256 paymasterTokensBefore = token.balanceOf(address(paymaster));
        uint256 rebalancerTokensBefore = token.balanceOf(rebalancer);
        assertEq(lpTokensBefore, 0, "lp tokens should be 0");
        assertEq(paymasterTokensBefore, 0, "paymaster tokens should be 0");
        assertEq(rebalancerTokensBefore, 0, "rebalancer tokens should be 0");

        // lp deposits 1 eth in the token pool
        vm.prank(lp);
        paymaster.deposit{value: 1e18}(1e18, lp, poolId);

        // paymaster now has 1 eth deposited in the entrypoint
        assertEq(entryPoint.balanceOf(address(paymaster)), 1e18);

        // the poolId now has 1 eth deposited in the paymaster
        assertEq(paymaster.totalAssets(poolId), 1e18);

        // the poolId has emited 1e18 shares for the lp
        assertEq(paymaster.totalSupply(poolId), 1e18);

        // lp now has 1e18 shares of the poolId
        assertEq(paymaster.balanceOf(lp, poolId), 1e18);

        // user approves the paymaster to spend the tokens
        // note: this wouldn't be necessary for ERC-2612 or ERC-3009 payment modes
        vm.prank(EOA);
        token.approve(address(paymaster), type(uint256).max);
        assertEq(
            token.allowance(EOA, address(paymaster)), type(uint256).max, "allowance should be max"
        );

        // 2. Delegate to the smart account implementation to be ERC-4337 compatible
        Vm.SignedDelegation memory signedDelegation =
            vm.signDelegation(address(account), EOAPrivateKey);
        vm.attachDelegation(signedDelegation);

        UserOpHelper.GasConfiguration memory gasConfig = UserOpHelper.GasConfiguration({
            preVerificationGas: 1_000, // Extra gas to pay the bundler operational costs such as bundle tx cost and entrypoint static code execution.
            verificationGasLimit: 49_990, // The amount of gas to allocate for the verification step
            paymasterVerificationGasLimit: 100_000, // The amount of gas to allocate for the paymaster validation code (increased for Pyth oracle calls + token transfer)
            paymasterPostOpGasLimit: 50_000, // The amount of gas to allocate for the paymaster post-operation code (increased for Pyth price updates + calculations + refund)
            callGasLimit: 40_000, // The amount of gas to allocate the main execution call
            maxPriorityFeePerGas: 1 gwei, // Maximum priority fee per gas (similar to EIP-1559 max_priority_fee_per_gas)
            maxFeePerGas: 1 gwei // Maximum fee per gas (similar to EIP-1559 max_fee_per_gas)
        });

        // 3. Build paymaster data
        bytes memory paymasterData = buildPaymasterData(
            address(paymaster),
            uint128(gasConfig.paymasterVerificationGasLimit),
            uint128(gasConfig.paymasterPostOpGasLimit),
            poolId,
            uint8(IOpenPaymaster.PaymentMode.ERC20_TRANSFER_FROM),
            ""
        );

        // 4. Build calldata, where account sends 1 token to receiver
        bytes memory callData = abi.encodeWithSelector(
            SimpleAccount7702Mock.execute.selector,
            address(token),
            0,
            abi.encodeWithSelector(token.transfer.selector, receiver, 1e18)
        );

        // 5. Build UserOperation
        PackedUserOperation memory userOp = buildUserOp(
            EOA,
            SimpleAccount7702Mock(payable(EOA)).getNonce(),
            callData,
            paymasterData,
            gasConfig.verificationGasLimit,
            gasConfig.callGasLimit,
            gasConfig.preVerificationGas,
            gasConfig.maxPriorityFeePerGas,
            gasConfig.maxFeePerGas
        );

        // 6. Sign UserOperation
        userOp = this.signUserOp(userOp, EOAPrivateKey, address(entryPoint));

        // 7. Bundle the user operation
        PackedUserOperation[] memory userOps = new PackedUserOperation[](1);
        userOps[0] = userOp;

        console.log("Sponsoring!");
        vm.startPrank(bundler);
        vm.expectEmit(true, true, true, true);
        emit IERC20.Transfer(EOA, receiver, 1e18);
        IEntryPoint(address(entryPoint)).handleOps(userOps, payable(bundler));
        vm.stopPrank();
        console.log("Sponsoring done!");

        uint256 lpETHAfterSponsoring = paymaster.maxWithdraw(lp, poolId);
        uint256 poolETHAfterSponsoring = paymaster.totalAssets(poolId);
        uint256 entryPointETHAfterSponsoring = entryPoint.balanceOf(address(paymaster));

        int256 entryPointVslpDelta =
            int256(entryPointETHAfterSponsoring) - int256(lpETHAfterSponsoring);
        console.log("entry point vs lp delta: ", entryPointVslpDelta);

        assertEq(poolETHAfterSponsoring, entryPointETHAfterSponsoring, "pool ETH != entrypoint ETH");
        assertEq(lpETHAfterSponsoring, poolETHAfterSponsoring, "lp ETH != pool ETH");

        // 8. Rebalancer rebalances the pool buying all the tokens available
        vm.startPrank(rebalancer);
        uint256 tokenReserves = paymaster.getPoolTokenReserves(poolId);
        paymaster.rebalance{value: 1e18}(poolId, tokenReserves, rebalancer);
        vm.stopPrank();

        // pool should not have tokens any longer
        assertEq(token.balanceOf(address(paymaster)), 0);

        // 9. lp withdraws their eth
        uint256 lpAssets = paymaster.maxWithdraw(lp, poolId);
        uint256 totalAssets = paymaster.totalAssets(poolId);

        assertEq(
            lpAssets,
            totalAssets - 1,
            "lp assets should be the total assets minus the inflation protection"
        );

        vm.startPrank(lp);
        paymaster.withdraw(lpAssets, lp, lp, poolId);
        vm.stopPrank();

        uint256 userBalanceAfter = EOA.balance;
        uint256 paymasterBalanceAfter = address(paymaster).balance;
        uint256 entrypointBalanceAfter = entryPoint.balanceOf(address(paymaster));

        uint256 lpBalanceAfter = lp.balance;
        uint256 rebalancerBalanceAfter = rebalancer.balance;
        uint256 bundlerBalanceAfter = bundler.balance;

        int256 userDelta = int256(userBalanceAfter) - int256(userBalanceBefore);
        int256 lpDelta = int256(lpBalanceAfter) - int256(lpBalanceBefore);
        int256 rebalancerDelta = int256(rebalancerBalanceAfter) - int256(rebalancerBalanceBefore);
        int256 bundlerDelta = int256(bundlerBalanceAfter) - int256(bundlerBalanceBefore);
        int256 entrypointDelta = int256(entrypointBalanceAfter) - int256(entrypointBalanceBefore);
        int256 paymasterDelta = int256(paymasterBalanceAfter) - int256(paymasterBalanceBefore);

        uint256 userTokensAfter = token.balanceOf(EOA);
        uint256 lpTokensAfter = token.balanceOf(lp);
        uint256 paymasterTokensAfter = token.balanceOf(address(paymaster));
        uint256 rebalancerTokensAfter = token.balanceOf(rebalancer);

        int256 lpTokensDelta = int256(lpTokensAfter) - int256(lpTokensBefore);
        int256 userTokensDelta = int256(userTokensAfter) - int256(userTokensBefore);
        int256 rebalancerTokensDelta =
            int256(rebalancerTokensAfter) - int256(rebalancerTokensBefore);
        int256 paymasterTokensDelta = int256(paymasterTokensAfter) - int256(paymasterTokensBefore);

        console.log("user eth delta", userDelta);
        console.log("user tokens delta", userTokensDelta + 1e18);

        console.log("lp tokens delta", lpTokensDelta);
        console.log("lp eth delta", lpDelta);

        console.log("rebalancer eth delta", rebalancerDelta);
        console.log("rebalancer tokens delta", rebalancerTokensDelta);

        console.log("rebalancer profit", rebalancerDelta + rebalancerTokensDelta);

        console.log("bundler eth delta", bundlerDelta);

        console.log("entrypoint eth delta", entrypointDelta);

        console.log("paymaster eth delta", paymasterDelta);
        console.log("paymaster tokens delta", paymasterTokensDelta);

        // user should not have paid neither received any eth
        assertEq(userDelta, 0);

        // lp should not have received any tokens
        assertEq(lpTokensAfter, 0);
    }
}
