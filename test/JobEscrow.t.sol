// SPDX-License-Identifier: AGPL-3.0-or-later
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import {JobEscrow} from "../src/JobEscrow.sol";
import {MockUSDC3009} from "./audit/AgentX402Receiver.fuzz.t.sol";

contract JobEscrowTest is Test {
    JobEscrow esc;
    MockUSDC3009 usdc;
    address treasury = makeAddr("treasury");
    address owner = makeAddr("owner");
    address payer = makeAddr("payer");
    address worker = makeAddr("worker");
    address stranger = makeAddr("stranger");
    uint256 arbiterKey = 0xA4B1;
    address arbiter;

    bytes32 constant JOB = keccak256("job-1");
    uint256 constant PAY = 100_000_000; // 100 USDC
    uint256 constant ARB_FEE = 5_000_000;
    uint64 constant WINDOW = 3 days;
    uint64 deadline;

    function setUp() public {
        usdc = new MockUSDC3009();
        esc = new JobEscrow(usdc, treasury, 250, owner); // 2.5%
        arbiter = vm.addr(arbiterKey);
        usdc.mint(payer, 1_000_000_000);
        vm.prank(payer);
        usdc.approve(address(esc), type(uint256).max);
        deadline = uint64(block.timestamp + 7 days);
    }

    function fund() internal {
        vm.prank(payer);
        esc.fund(JOB, worker, arbiter, PAY, ARB_FEE, deadline, WINDOW);
    }

    function ruling(uint256 key, bytes32 job, uint256 toWorker) internal view returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, esc.rulingDigest(job, toWorker));
        return abi.encodePacked(r, s, v);
    }

    function held() internal view returns (uint256) { return usdc.balanceOf(address(esc)); }

    function testFundLocksThePay() public {
        fund();
        assertEq(held(), PAY);
        assertEq(usdc.balanceOf(payer), 1_000_000_000 - PAY);
        vm.prank(payer);
        vm.expectRevert(JobEscrow.JobExists.selector);
        esc.fund(JOB, worker, arbiter, PAY, ARB_FEE, deadline, WINDOW);
    }

    function testFundRefusesBadTerms() public {
        vm.startPrank(payer);
        vm.expectRevert(JobEscrow.ZeroAmount.selector);
        esc.fund(JOB, worker, arbiter, 0, 0, deadline, WINDOW);
        vm.expectRevert(JobEscrow.ZeroAddress.selector);
        esc.fund(JOB, worker, address(0), PAY, 0, deadline, WINDOW);
        vm.expectRevert(JobEscrow.BadParties.selector);
        esc.fund(JOB, payer, arbiter, PAY, 0, deadline, WINDOW);
        vm.expectRevert(JobEscrow.BadParties.selector);
        esc.fund(JOB, worker, payer, PAY, 0, deadline, WINDOW);
        vm.expectRevert(JobEscrow.BadParties.selector);
        esc.fund(JOB, worker, worker, PAY, 0, deadline, WINDOW);
        vm.expectRevert(JobEscrow.BadTerms.selector);
        esc.fund(JOB, worker, arbiter, PAY, 0, uint64(block.timestamp), WINDOW);
        vm.expectRevert(JobEscrow.BadTerms.selector);
        esc.fund(JOB, worker, arbiter, PAY, 0, deadline, 10 minutes);
        vm.expectRevert(JobEscrow.BadTerms.selector);
        esc.fund(JOB, worker, arbiter, PAY, 0, deadline, 31 days);
        vm.expectRevert(JobEscrow.BadTerms.selector);
        esc.fund(JOB, worker, arbiter, PAY, PAY / 2 + 1, deadline, WINDOW);
        vm.stopPrank();
    }

    function testAcceptancePaysTheWorkerLessTheFee() public {
        fund();
        vm.prank(worker);
        esc.deliver(JOB, keccak256("the work"));
        vm.prank(payer);
        esc.release(JOB, PAY);
        assertEq(usdc.balanceOf(worker), PAY * 9750 / 10_000);
        assertEq(usdc.balanceOf(treasury), PAY * 250 / 10_000);
        assertEq(usdc.balanceOf(arbiter), 0);
        assertEq(held(), 0);
    }

    function testMilestonesThenSilencePaysTheRest() public {
        fund();
        vm.prank(payer);
        esc.release(JOB, 40_000_000);
        assertEq(usdc.balanceOf(worker), 39_000_000);
        vm.prank(worker);
        esc.deliver(JOB, keccak256("the work"));
        // within the window the worker cannot take it
        vm.expectRevert(JobEscrow.TooEarly.selector);
        esc.claim(JOB);
        vm.warp(block.timestamp + WINDOW + 1);
        // and after it the payer can no longer dispute
        vm.prank(payer);
        vm.expectRevert(JobEscrow.TooLate.selector);
        esc.dispute(JOB);
        vm.prank(stranger); // anyone may send it
        esc.claim(JOB);
        assertEq(usdc.balanceOf(worker), 39_000_000 + 58_500_000);
        assertEq(held(), 0);
        vm.expectRevert(JobEscrow.WrongState.selector);
        esc.claim(JOB);
    }

    function testOnlyThePayerReleasesAndNeverMoreThanIsHeld() public {
        fund();
        vm.prank(worker);
        vm.expectRevert(JobEscrow.NotPayer.selector);
        esc.release(JOB, PAY);
        vm.startPrank(payer);
        vm.expectRevert(JobEscrow.TooMuch.selector);
        esc.release(JOB, PAY + 1);
        vm.expectRevert(JobEscrow.ZeroAmount.selector);
        esc.release(JOB, 0);
        vm.stopPrank();
    }

    function testThePayerCannotTakeItBackWhileTheWorkerHasTime() public {
        fund();
        vm.prank(payer);
        vm.expectRevert(JobEscrow.TooEarly.selector);
        esc.refund(JOB);
        vm.prank(worker);
        esc.deliver(JOB, keccak256("the work"));
        vm.warp(deadline + 1);
        vm.prank(payer);
        vm.expectRevert(JobEscrow.WrongState.selector); // delivered: only release, dispute or silence
        esc.refund(JOB);
    }

    function testAMissedDeadlineReturnsThePay() public {
        fund();
        vm.warp(deadline + 1);
        vm.prank(worker);
        vm.expectRevert(JobEscrow.TooLate.selector);
        esc.deliver(JOB, keccak256("late"));
        vm.prank(stranger);
        vm.expectRevert(JobEscrow.NotPayer.selector);
        esc.refund(JOB);
        vm.prank(payer);
        esc.refund(JOB);
        assertEq(usdc.balanceOf(payer), 1_000_000_000);
        assertEq(held(), 0);
    }

    function testTheWorkerCanGiveTheJobUp() public {
        fund();
        vm.prank(payer);
        vm.expectRevert(JobEscrow.NotWorker.selector);
        esc.giveUp(JOB);
        vm.prank(worker);
        esc.giveUp(JOB);
        assertEq(usdc.balanceOf(payer), 1_000_000_000);
        vm.prank(worker);
        vm.expectRevert(JobEscrow.WrongState.selector);
        esc.deliver(JOB, keccak256("x"));
    }

    function testADisputeIsSettledByTheArbitersRuling() public {
        fund();
        vm.prank(worker);
        esc.deliver(JOB, keccak256("the work"));
        vm.prank(worker);
        vm.expectRevert(JobEscrow.NotPayer.selector);
        esc.dispute(JOB);
        vm.prank(payer);
        esc.dispute(JOB);
        // disputed: silence no longer pays, and the payer cannot release or refund
        vm.warp(block.timestamp + WINDOW + 1);
        vm.expectRevert(JobEscrow.WrongState.selector);
        esc.claim(JOB);
        vm.prank(payer);
        vm.expectRevert(JobEscrow.WrongState.selector);
        esc.refund(JOB);

        uint256 pot = PAY - ARB_FEE; // 95
        uint256 toWorker = 60_000_000;
        // only the named arbiter's word counts, and only for the figure it signed
        bytes memory good = ruling(arbiterKey, JOB, toWorker);
        bytes memory byAnother = ruling(0xBAD, JOB, toWorker);
        bytes memory forAnotherJob = ruling(arbiterKey, keccak256("another job"), toWorker);
        bytes memory tooMuch = ruling(arbiterKey, JOB, pot + 1);
        vm.expectRevert(JobEscrow.BadSignature.selector);
        esc.rule(JOB, toWorker, byAnother);
        vm.expectRevert(JobEscrow.BadSignature.selector);
        esc.rule(JOB, pot, good);
        vm.expectRevert(JobEscrow.BadSignature.selector);
        esc.rule(JOB, toWorker, forAnotherJob);
        vm.expectRevert(JobEscrow.TooMuch.selector);
        esc.rule(JOB, pot + 1, tooMuch);

        uint256 payerBefore = usdc.balanceOf(payer);
        vm.prank(stranger); // anyone may submit the signed ruling
        esc.rule(JOB, toWorker, good);
        assertEq(usdc.balanceOf(arbiter), ARB_FEE);
        assertEq(usdc.balanceOf(worker), toWorker * 9750 / 10_000);
        assertEq(usdc.balanceOf(payer) - payerBefore, pot - toWorker);
        assertEq(held(), 0);
        // a ruling settles it once
        vm.expectRevert(JobEscrow.WrongState.selector);
        esc.rule(JOB, toWorker, good);
    }

    function testDeadlineReviewAndTimeoutBoundariesWithOddRemainder() public {
        fund();
        vm.prank(payer);
        esc.release(JOB, 1);
        vm.warp(deadline);
        vm.prank(payer);
        vm.expectRevert(JobEscrow.TooEarly.selector);
        esc.refund(JOB);
        vm.prank(worker);
        esc.deliver(JOB, keccak256("on time"));
        vm.warp(deadline + WINDOW);
        vm.expectRevert(JobEscrow.TooEarly.selector);
        esc.claim(JOB);
        vm.prank(payer);
        esc.dispute(JOB);
        uint256 cutoff = deadline + WINDOW + esc.ARBITER_TIMEOUT();
        vm.warp(cutoff);
        vm.expectRevert(JobEscrow.TooEarly.selector);
        esc.arbiterTimeout(JOB);
        vm.warp(cutoff + 1);
        esc.arbiterTimeout(JOB);
        assertEq(usdc.balanceOf(payer), 950_000_000);
        assertEq(usdc.balanceOf(worker), 48_750_001);
        assertEq(usdc.balanceOf(treasury), 1_249_999);
        assertEq(usdc.balanceOf(arbiter), 0);
        assertEq(held(), 0);
    }

    function testAnArbiterThatDoesNotRuleIsPassedOver() public {
        fund();
        vm.prank(worker);
        esc.deliver(JOB, keccak256("the work"));
        vm.prank(payer);
        esc.dispute(JOB);
        vm.expectRevert(JobEscrow.TooEarly.selector);
        esc.arbiterTimeout(JOB);
        vm.warp(block.timestamp + 30 days + 1);
        uint256 payerBefore = usdc.balanceOf(payer);
        esc.arbiterTimeout(JOB);
        assertEq(usdc.balanceOf(arbiter), 0);
        assertEq(usdc.balanceOf(payer) - payerBefore, PAY / 2);
        assertEq(usdc.balanceOf(worker), (PAY / 2) * 9750 / 10_000);
        assertEq(held(), 0);
    }

    function testTheArbitersFeeShrinksWithWhatIsLeftToArgueOver() public {
        fund();
        vm.prank(payer);
        esc.release(JOB, 96_000_000); // 4 left; the 5 fee cannot stand
        vm.prank(worker);
        esc.deliver(JOB, keccak256("the work"));
        vm.prank(payer);
        esc.dispute(JOB);
        esc.rule(JOB, 2_000_000, ruling(arbiterKey, JOB, 2_000_000));
        assertEq(usdc.balanceOf(arbiter), 2_000_000);
        assertEq(held(), 0);
    }

    function testTheOwnerSetsOnlyTheFeeAndTreasury() public {
        vm.prank(stranger);
        vm.expectRevert();
        esc.setFeeBps(0);
        vm.startPrank(owner);
        vm.expectRevert(JobEscrow.FeeTooHigh.selector);
        esc.setFeeBps(1001);
        esc.setFeeBps(0);
        vm.expectRevert(JobEscrow.ZeroAddress.selector);
        esc.setTreasury(address(0));
        vm.stopPrank();
        fund();
        vm.prank(payer);
        esc.release(JOB, PAY);
        assertEq(usdc.balanceOf(worker), PAY);
        assertEq(usdc.balanceOf(treasury), 0);
    }

    /// Whatever the amounts and the ruling, every unit funded ends up with
    /// the payer, the worker, the arbiter or the treasury, and none stays.
    function testFuzzNothingIsLostOrMade(uint96 amount, uint96 milestone, uint96 arbFee, uint96 toWorker, uint16 fee, bool disputed) public {
        amount = uint96(bound(amount, 2, 500_000_000));
        milestone = uint96(bound(milestone, 0, amount - 1));
        arbFee = uint96(bound(arbFee, 0, amount / 2));
        fee = uint16(bound(fee, 0, 1000));
        vm.prank(owner);
        esc.setFeeBps(fee);
        uint256 before = usdc.balanceOf(payer);
        vm.prank(payer);
        esc.fund(JOB, worker, arbiter, amount, arbFee, deadline, WINDOW);
        if (milestone > 0) { vm.prank(payer); esc.release(JOB, milestone); }
        vm.prank(worker);
        esc.deliver(JOB, keccak256("w"));
        if (disputed) {
            vm.prank(payer);
            esc.dispute(JOB);
            (, , , uint256 remaining, uint256 feeNow, , , , , , ) = esc.jobs(JOB);
            toWorker = uint96(bound(toWorker, 0, remaining - feeNow));
            esc.rule(JOB, toWorker, ruling(arbiterKey, JOB, toWorker));
        } else {
            vm.warp(block.timestamp + WINDOW + 1);
            esc.claim(JOB);
        }
        assertEq(held(), 0);
        assertEq((before - usdc.balanceOf(payer)), usdc.balanceOf(worker) + usdc.balanceOf(arbiter) + usdc.balanceOf(treasury));
    }
}
