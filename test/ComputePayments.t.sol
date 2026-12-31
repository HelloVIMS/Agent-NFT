// SPDX-License-Identifier: AGPL-3.0-or-later
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import {ComputePayments} from "../src/ComputePayments.sol";
import {MockUSDC3009} from "./audit/AgentX402Receiver.fuzz.t.sol";

contract ComputePaymentsTest is Test {
    ComputePayments pay;
    MockUSDC3009 usdc;
    address treasury = makeAddr("treasury");
    address owner = makeAddr("owner");
    uint256 payerKey = 0xA11CE;
    address payer;
    address serverA = makeAddr("serverA");
    address serverB = makeAddr("serverB");

    function setUp() public {
        usdc = new MockUSDC3009();
        pay = new ComputePayments(usdc, treasury, 500, owner);
        payer = vm.addr(payerKey);
        usdc.mint(payer, 10_000_000); // 10 USDC
        vm.startPrank(payer);
        usdc.approve(address(pay), type(uint256).max);
        pay.deposit(5_000_000);
        vm.stopPrank();
    }

    bytes32 constant CH = keccak256("server-identity");

    function voucher(uint256 key, address payee, uint256 cumulative) internal view returns (bytes memory) {
        return voucherOn(key, payee, CH, cumulative);
    }

    function voucherOn(uint256 key, address payee, bytes32 channel, uint256 cumulative) internal view returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, pay.voucherDigest(vm.addr(key), payee, channel, cumulative));
        return abi.encodePacked(r, s, v);
    }

    function testRedeemPaysTheIncrementLessTheFee() public {
        bytes memory sig1 = voucher(payerKey, serverA, 1_000_000);
        vm.prank(serverA);
        uint256 paid = pay.redeem(payer, CH, 1_000_000, sig1);
        assertEq(paid, 1_000_000);
        assertEq(usdc.balanceOf(serverA), 950_000);
        assertEq(usdc.balanceOf(treasury), 50_000);
        (uint256 bal,,) = pay.accountOf(payer);
        assertEq(bal, 4_000_000);

        // a later voucher pays only what it adds
        bytes memory sig2 = voucher(payerKey, serverA, 1_500_000);
        vm.prank(serverA);
        pay.redeem(payer, CH, 1_500_000, sig2);
        assertEq(usdc.balanceOf(serverA), 950_000 + 475_000);
        assertEq(pay.redeemed(payer, serverA, CH), 1_500_000);
    }

    function testVouchersCantBeReplayedOrUsedBySomeoneElse() public {
        bytes memory sig = voucher(payerKey, serverA, 1_000_000);
        vm.prank(serverA);
        pay.redeem(payer, CH, 1_000_000, sig);
        vm.prank(serverA);
        vm.expectRevert(ComputePayments.NothingToRedeem.selector);
        pay.redeem(payer, CH, 1_000_000, sig);
        // another payee can't use A's voucher
        vm.prank(serverB);
        vm.expectRevert(ComputePayments.BadSignature.selector);
        pay.redeem(payer, CH, 1_000_000, sig);
        // nor a forged amount
        vm.prank(serverA);
        vm.expectRevert(ComputePayments.BadSignature.selector);
        pay.redeem(payer, CH, 2_000_000, sig);
        // nor a voucher signed by someone else for this payer
        bytes memory sig3 = voucher(0xB0B, serverA, 3_000_000);
        vm.prank(serverA);
        vm.expectRevert(ComputePayments.BadSignature.selector);
        pay.redeem(payer, CH, 3_000_000, sig3);
    }

    function testChannelsSharingAPayoutWalletKeepSeparateTotals() public {
        bytes32 other = keccak256("second-server");
        bytes memory a = voucherOn(payerKey, serverA, CH, 700_000);
        bytes memory b = voucherOn(payerKey, serverA, other, 300_000);
        vm.prank(serverA);
        pay.redeem(payer, CH, 700_000, a);
        vm.prank(serverA);
        pay.redeem(payer, other, 300_000, b); // not swallowed by the first server's total
        assertEq(usdc.balanceOf(serverA), 950_000);
        // and a voucher for one channel can't be redeemed on another
        bytes memory c = voucherOn(payerKey, serverA, CH, 900_000);
        vm.prank(serverA);
        vm.expectRevert(ComputePayments.BadSignature.selector);
        pay.redeem(payer, other, 900_000, c);
    }

    function testAnOlderVoucherIsWorthless() public {
        bytes memory older = voucher(payerKey, serverA, 400_000);
        bytes memory sig4 = voucher(payerKey, serverA, 900_000);
        vm.prank(serverA);
        pay.redeem(payer, CH, 900_000, sig4);
        vm.prank(serverA);
        vm.expectRevert(ComputePayments.NothingToRedeem.selector);
        pay.redeem(payer, CH, 400_000, older);
    }

    function testOverdrawnVoucherWaitsForADeposit() public {
        bytes memory big = voucher(payerKey, serverA, 6_000_000);
        vm.prank(serverA);
        vm.expectRevert(ComputePayments.InsufficientBalance.selector);
        pay.redeem(payer, CH, 6_000_000, big);
        vm.prank(payer);
        pay.deposit(1_000_000);
        vm.prank(serverA);
        pay.redeem(payer, CH, 6_000_000, big);
        (uint256 bal,,) = pay.accountOf(payer);
        assertEq(bal, 0);
    }

    function testRedeemManyPaysEveryPayer() public {
        uint256 otherKey = 0xCAFE;
        address other = vm.addr(otherKey);
        usdc.mint(other, 1_000_000);
        vm.startPrank(other);
        usdc.approve(address(pay), type(uint256).max);
        pay.deposit(1_000_000);
        vm.stopPrank();
        ComputePayments.Claim[] memory claims = new ComputePayments.Claim[](2);
        claims[0] = ComputePayments.Claim(payer, CH, 200_000, voucher(payerKey, serverA, 200_000));
        claims[1] = ComputePayments.Claim(other, CH, 300_000, voucher(otherKey, serverA, 300_000));
        vm.prank(serverA);
        assertEq(pay.redeemMany(claims), 500_000);
        assertEq(usdc.balanceOf(serverA), 475_000);
    }

    function testWithdrawWaitsAndServersCanStillRedeem() public {
        vm.prank(payer);
        pay.requestWithdraw(5_000_000);
        vm.prank(payer);
        vm.expectRevert(ComputePayments.WithdrawalNotReady.selector);
        pay.withdraw();
        // during the delay a signed voucher is still honoured
        bytes memory sig5 = voucher(payerKey, serverA, 1_000_000);
        vm.prank(serverA);
        pay.redeem(payer, CH, 1_000_000, sig5);
        vm.warp(block.timestamp + pay.WITHDRAW_DELAY());
        uint256 before = usdc.balanceOf(payer);
        vm.prank(payer);
        pay.withdraw();
        assertEq(usdc.balanceOf(payer) - before, 4_000_000); // what was left, not the 5 asked
        (uint256 bal, uint256 amt, uint64 at) = pay.accountOf(payer);
        assertEq(bal, 0);
        assertEq(amt, 0);
        assertEq(at, 0);
    }

    function testReplacingWithdrawalRestartsDelayAndPreservesOtherCredits() public {
        vm.prank(payer);
        pay.requestWithdraw(5_000_000);
        (, , uint64 first) = pay.accountOf(payer);
        vm.warp(first - 1);
        vm.prank(payer);
        pay.requestWithdraw(2_000_000);
        (, , uint64 second) = pay.accountOf(payer);
        assertEq(second, first - 1 + pay.WITHDRAW_DELAY());
        vm.warp(first);
        vm.prank(payer);
        vm.expectRevert(ComputePayments.WithdrawalNotReady.selector);
        pay.withdraw();
        bytes memory sig = voucher(payerKey, serverA, 1_000_001);
        vm.prank(serverA);
        pay.redeem(payer, CH, 1_000_001, sig);
        vm.warp(second);
        vm.prank(payer);
        pay.withdraw();
        (uint256 balance, uint256 requested, uint64 at) = pay.accountOf(payer);
        assertEq(balance, 1_999_999);
        assertEq(usdc.balanceOf(address(pay)), balance);
        assertEq(usdc.balanceOf(payer), 7_000_000);
        assertEq(usdc.balanceOf(treasury), 50_000);
        assertEq(usdc.balanceOf(serverA), 950_001);
        assertEq(requested, 0);
        assertEq(at, 0);
    }

    function testWithdrawCanBeCancelledAndNeedsARequest() public {
        vm.prank(payer);
        vm.expectRevert(ComputePayments.NoWithdrawal.selector);
        pay.withdraw();
        vm.prank(payer);
        pay.requestWithdraw(1_000_000);
        vm.prank(payer);
        pay.cancelWithdraw();
        vm.warp(block.timestamp + 2 days);
        vm.prank(payer);
        vm.expectRevert(ComputePayments.NoWithdrawal.selector);
        pay.withdraw();
        vm.prank(payer);
        vm.expectRevert(ComputePayments.InsufficientBalance.selector);
        pay.requestWithdraw(6_000_000);
    }

    function testOnlyThePayerWithdrawsAndOnlyTheOwnerSetsTheFee() public {
        vm.prank(serverA);
        vm.expectRevert(ComputePayments.NoWithdrawal.selector);
        pay.withdraw(); // serverA has no account; it can't touch the payer's
        vm.prank(serverA);
        vm.expectRevert();
        pay.setFeeBps(100);
        vm.prank(owner);
        vm.expectRevert(ComputePayments.FeeTooHigh.selector);
        pay.setFeeBps(2001);
        vm.prank(owner);
        pay.setFeeBps(0);
        bytes memory sig6 = voucher(payerKey, serverA, 1_000_000);
        vm.prank(serverA);
        pay.redeem(payer, CH, 1_000_000, sig6);
        assertEq(usdc.balanceOf(serverA), 1_000_000);
        assertEq(usdc.balanceOf(treasury), 0);
    }

    function testFuzzBalanceIsConserved(uint96 a, uint96 b, uint96 w) public {
        uint256 ca = bound(a, 1, 2_000_000);
        uint256 cb = bound(b, 1, 2_000_000);
        bytes memory sig7 = voucher(payerKey, serverA, ca);
        vm.prank(serverA);
        pay.redeem(payer, CH, ca, sig7);
        bytes memory sig8 = voucher(payerKey, serverB, cb);
        vm.prank(serverB);
        pay.redeem(payer, CH, cb, sig8);
        (uint256 bal,,) = pay.accountOf(payer);
        uint256 amount = bound(w, 1, bal);
        vm.prank(payer);
        pay.requestWithdraw(amount);
        vm.warp(block.timestamp + 1 days);
        vm.prank(payer);
        pay.withdraw();
        assertEq(usdc.balanceOf(address(pay)), 5_000_000 - ca - cb - amount);
        assertEq(usdc.balanceOf(serverA) + usdc.balanceOf(serverB) + usdc.balanceOf(treasury), ca + cb);
    }

    // ─── delegates ──────────────────────────────────────────────────────

    uint256 delegateKey = 0xDE1E6A7E;

    function delegateVoucher(address payee, uint256 cumulative) internal view returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(delegateKey, pay.voucherDigest(payer, payee, CH, cumulative));
        return abi.encodePacked(r, s, v);
    }

    function testADelegateSpendsUpToItsCapAndNoFurther() public {
        address delegate = vm.addr(delegateKey);
        // an unknown key's voucher is just a bad signature
        bytes memory unknown = delegateVoucher(serverA, 100_000);
        vm.prank(serverA);
        vm.expectRevert(ComputePayments.BadSignature.selector);
        pay.redeem(payer, CH, 100_000, unknown);

        vm.prank(payer);
        pay.setDelegate(delegate, 1_000_000, uint64(block.timestamp + 7 days));
        bytes memory first = delegateVoucher(serverA, 600_000);
        vm.prank(serverA);
        assertEq(pay.redeem(payer, CH, 600_000, first), 600_000);
        (uint256 bal,,) = pay.accountOf(payer);
        assertEq(bal, 4_400_000);
        (, uint256 spent,) = pay.delegations(payer, delegate);
        assertEq(spent, 600_000);

        // the cap counts across payees
        bytes memory over = delegateVoucher(serverB, 500_000);
        bytes memory within = delegateVoucher(serverB, 400_000);
        vm.prank(serverB);
        vm.expectRevert(ComputePayments.DelegationExceeded.selector);
        pay.redeem(payer, CH, 500_000, over);
        vm.prank(serverB);
        pay.redeem(payer, CH, 400_000, within);

        // the payer's own vouchers are not bound by a delegate's cap
        bytes memory own = voucher(payerKey, serverB, 2_000_000);
        vm.prank(serverB);
        pay.redeem(payer, CH, 2_000_000, own);
    }

    function testADelegationExpiresAndOnlyGrowsUntilRevoked() public {
        address delegate = vm.addr(delegateKey);
        uint64 until = uint64(block.timestamp + 7 days);
        vm.startPrank(payer);
        pay.setDelegate(delegate, 1_000_000, until);
        vm.expectRevert(ComputePayments.DelegationReduced.selector);
        pay.setDelegate(delegate, 500_000, until);
        vm.expectRevert(ComputePayments.DelegationReduced.selector);
        pay.setDelegate(delegate, 1_000_000, until - 1);
        pay.setDelegate(delegate, 2_000_000, until + 1 days);
        // revoking leaves a day for servers to redeem what was signed
        pay.revokeDelegate(delegate);
        vm.stopPrank();
        (,, uint64 expires) = pay.delegations(payer, delegate);
        assertEq(expires, uint64(block.timestamp) + pay.WITHDRAW_DELAY());

        bytes memory sig = delegateVoucher(serverA, 300_000);
        vm.warp(block.timestamp + 1 days - 1);
        vm.prank(serverA);
        pay.redeem(payer, CH, 300_000, sig);
        bytes memory late = delegateVoucher(serverA, 400_000);
        vm.warp(block.timestamp + 2);
        vm.prank(serverA);
        vm.expectRevert(ComputePayments.DelegationExpired.selector);
        pay.redeem(payer, CH, 400_000, late);

        // once expired it can be set afresh, but never below what was spent
        vm.startPrank(payer);
        vm.expectRevert(ComputePayments.DelegationReduced.selector);
        pay.setDelegate(delegate, 100_000, uint64(block.timestamp + 1 days));
        pay.setDelegate(delegate, 500_000, uint64(block.timestamp + 1 days));
        vm.stopPrank();
        vm.prank(serverA);
        pay.redeem(payer, CH, 400_000, late);
    }

    function testAnyoneCanTopUpAPayer() public {
        address friend = makeAddr("friend");
        usdc.mint(friend, 1_000_000);
        vm.startPrank(friend);
        usdc.approve(address(pay), 1_000_000);
        pay.depositFor(payer, 1_000_000);
        vm.stopPrank();
        (uint256 bal,,) = pay.accountOf(payer);
        assertEq(bal, 6_000_000);
        (uint256 theirs,,) = pay.accountOf(friend);
        assertEq(theirs, 0);
    }
}
