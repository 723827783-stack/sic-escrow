// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {MockUSDC} from "../src/MockUSDC.sol";
import {SICEscrowV04} from "../contracts/SICEscrowV04.sol";

contract BlocklistToken is ERC20 {
    mapping(address account => bool blocked) public blocked;

    constructor() ERC20("Blocklist USDC", "bUSDC") {}

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function setBlocked(address account, bool next) external {
        blocked[account] = next;
    }

    function _update(address from, address to, uint256 value) internal override {
        if (to != address(0) && blocked[to]) revert("blocked recipient");
        super._update(from, to, value);
    }
}

contract SICEscrowV04Test is Test {
    uint64 internal constant REVIEW_WINDOW = 3 days;
    uint256 internal constant TASK = 1_000_000;
    uint256 internal constant WORKER_KEY = 0xA11CE;

    MockUSDC internal usdc;
    SICEscrowV04 internal escrow;
    address internal poster;
    address internal worker;
    address internal other;
    address internal treasury;
    address internal arbiter;

    function setUp() public {
        usdc = new MockUSDC();
        poster = makeAddr("poster");
        worker = vm.addr(WORKER_KEY);
        other = makeAddr("other");
        treasury = makeAddr("treasury");
        arbiter = makeAddr("arbiter");
        escrow = new SICEscrowV04(address(usdc), treasury, arbiter, 50, REVIEW_WINDOW, false);
        usdc.mint(poster, 1_000e6);
        vm.prank(poster);
        usdc.approve(address(escrow), type(uint256).max);
    }

    function test_acceptCreditsPullBalancesAndFeeIsFiftyBps() public {
        uint256 id = _hireAndSubmit(worker);
        vm.prank(poster);
        escrow.acceptTask(id);

        assertEq(uint8(escrow.getTask(id).status), uint8(SICEscrowV04.Status.Accepted));
        assertEq(escrow.claimable(worker), 995_000);
        assertEq(escrow.claimable(treasury), 5_000);
        assertEq(escrow.claimable(poster), 0);
        assertEq(escrow.totalEscrowed(), 0);
        assertEq(escrow.claimableTotal(), TASK);
        assertEq(usdc.balanceOf(address(escrow)), TASK);
        assertEq(usdc.balanceOf(worker), 0);

        vm.prank(worker);
        escrow.claim(worker, 995_000);
        vm.prank(treasury);
        escrow.claim(treasury, 5_000);
        assertEq(usdc.balanceOf(worker), 995_000);
        assertEq(usdc.balanceOf(treasury), 5_000);
        assertEq(usdc.balanceOf(address(escrow)), 0);
        assertEq(escrow.claimableTotal(), 0);
    }

    function test_blockedFeeRecipientDoesNotStallWorkerClaim() public {
        BlocklistToken token = new BlocklistToken();
        token.setBlocked(treasury, true);
        SICEscrowV04 boxed = new SICEscrowV04(address(token), treasury, arbiter, 50, REVIEW_WINDOW, false);
        token.mint(poster, TASK);
        vm.prank(poster);
        token.approve(address(boxed), type(uint256).max);
        vm.prank(poster);
        uint256 id = boxed.postAndAssign(TASK, _deadline(), keccak256("spec"), worker, address(0));
        vm.prank(worker);
        boxed.submitResult(id, keccak256("result"));
        vm.prank(poster);
        boxed.acceptTask(id);

        assertEq(uint8(boxed.getTask(id).status), uint8(SICEscrowV04.Status.Accepted));
        vm.prank(worker);
        boxed.claim(worker, 995_000);
        assertEq(token.balanceOf(worker), 995_000);
        assertEq(boxed.claimable(treasury), 5_000);

        address next = makeAddr("nextTreasury");
        vm.prank(treasury);
        boxed.claim(next, 5_000);
        assertEq(token.balanceOf(next), 5_000);
        assertEq(boxed.claimable(treasury), 0);
    }

    function test_blockedWorkerAfterWindowClaimsToAnAlternateAddress() public {
        BlocklistToken token = new BlocklistToken();
        SICEscrowV04 boxed = new SICEscrowV04(address(token), treasury, arbiter, 50, REVIEW_WINDOW, false);
        token.mint(poster, 100e6);
        vm.prank(poster);
        token.approve(address(boxed), type(uint256).max);
        vm.prank(poster);
        uint256 id = boxed.postAndAssign(100e6, _deadline(), keccak256("spec"), worker, address(0));
        vm.prank(worker);
        boxed.submitResult(id, keccak256("result"));
        token.setBlocked(worker, true);
        vm.warp(block.timestamp + REVIEW_WINDOW);

        boxed.finalizeTask(id);
        assertEq(uint8(boxed.getTask(id).status), uint8(SICEscrowV04.Status.Accepted));
        assertEq(boxed.claimable(worker), 99_500_000);

        vm.prank(worker);
        vm.expectRevert(bytes("blocked recipient"));
        boxed.claim(worker, 99_500_000);

        address alternate = makeAddr("alternate");
        uint64 expiry = uint64(block.timestamp + 1 days);
        bytes memory signature = _sign(boxed, worker, alternate, 99_500_000, expiry);
        boxed.claimFor(worker, alternate, 99_500_000, expiry, signature);
        assertEq(token.balanceOf(alternate), 99_500_000);
        assertEq(boxed.claimable(worker), 0);
        assertEq(token.balanceOf(treasury), 0);
        vm.prank(treasury);
        boxed.claim(treasury, 500_000);
        assertEq(token.balanceOf(treasury), 500_000);
    }

    function test_claimSignatureCannotBeReplayedOrRedirected() public {
        uint256 id = _hireAndSubmit(worker);
        vm.prank(poster);
        escrow.acceptTask(id);
        address alternate = makeAddr("alternate");
        uint64 expiry = uint64(block.timestamp + 1 hours);
        bytes memory signature = _sign(escrow, worker, alternate, 995_000, expiry);

        vm.warp(expiry + 1);
        vm.expectRevert(SICEscrowV04.ClaimExpired.selector);
        escrow.claimFor(worker, alternate, 995_000, expiry, signature);

        vm.warp(expiry);
        escrow.claimFor(worker, alternate, 995_000, expiry, signature);
        vm.expectRevert(SICEscrowV04.BadClaimSignature.selector);
        escrow.claimFor(worker, alternate, 995_000, expiry, signature);
        assertEq(usdc.balanceOf(alternate), 995_000);
    }

    function test_perTaskArbiterOverridesTheDefault() public {
        address custom = makeAddr("custom");
        vm.prank(poster);
        uint256 id = escrow.postAndAssign(TASK, _deadline(), keccak256("spec"), worker, custom);
        vm.prank(worker);
        escrow.submitResult(id, keccak256("result"));
        vm.prank(poster);
        escrow.disputeTask(id, keccak256("reason"));

        assertEq(escrow.effectiveArbiter(id), custom);
        vm.prank(arbiter);
        vm.expectRevert(SICEscrowV04.NotArbiter.selector);
        escrow.resolveDispute(id, 0);
        vm.prank(custom);
        escrow.resolveDispute(id, 0);
        assertEq(uint8(escrow.getTask(id).status), uint8(SICEscrowV04.Status.Refunded));
        assertEq(escrow.claimable(poster), TASK);
        assertEq(escrow.claimable(worker), 0);
        assertEq(escrow.claimable(treasury), 0);
    }

    function test_bountyPaysTheSelectedSubmissionNotTheFirstProposal() public {
        vm.prank(poster);
        uint256 id = escrow.postBounty(TASK, _deadline(), keccak256("spec"), address(0));
        vm.prank(worker);
        vm.expectRevert(SICEscrowV04.BountyMode.selector);
        escrow.claimTask(id);

        vm.prank(worker);
        escrow.submitProposal(id, keccak256("first"));
        vm.prank(other);
        escrow.submitProposal(id, keccak256("second"));
        vm.prank(poster);
        vm.expectRevert(SICEscrowV04.ProposalsPending.selector);
        escrow.cancelTask(id);

        vm.prank(poster);
        escrow.selectSubmission(id, other);
        assertEq(escrow.getTask(id).worker, other);
        assertEq(escrow.getTask(id).resultHash, keccak256("second"));

        vm.warp(block.timestamp + REVIEW_WINDOW);
        escrow.finalizeTask(id);
        assertEq(escrow.claimable(other), 995_000);
        assertEq(escrow.claimable(worker), 0);

        SICEscrowV04.Challenge memory challenge = escrow.paymentChallenge(id);
        assertEq(challenge.worker, other);
        assertEq(challenge.bounty, true);
        assertEq(challenge.amount, 0);
        assertEq(uint8(challenge.status), uint8(SICEscrowV04.Status.Accepted));
    }

    function test_unrefereedBountyRefundsAfterTheDeadlineWithNoFee() public {
        vm.prank(poster);
        uint256 id = escrow.postBounty(TASK, _deadline(), keccak256("spec"), address(0));
        vm.prank(worker);
        escrow.submitProposal(id, keccak256("work"));
        vm.warp(_deadline() + 1);
        escrow.refundTask(id);
        assertEq(escrow.claimable(poster), TASK);
        assertEq(escrow.claimable(treasury), 0);
        assertEq(escrow.claimable(worker), 0);
    }

    function test_capsPauseAndDirectRefundStillHold() public {
        assertEq(escrow.MAX_FEE_BPS(), 99);
        assertEq(escrow.maxTaskAmount(), 100e6);
        assertEq(escrow.maxTotalEscrowed(), 1_000e6);
        vm.expectRevert(abi.encodeWithSelector(SICEscrowV04.FeeExceedsCap.selector, uint16(100), uint16(99)));
        escrow.setFeeBps(100);

        vm.prank(poster);
        vm.expectRevert(abi.encodeWithSelector(SICEscrowV04.AmountExceedsTaskCap.selector, 100e6 + 1, 100e6));
        escrow.postTask(100e6 + 1, _deadline(), keccak256("too-big"), address(0));

        escrow.setNewTasksPaused(true);
        vm.prank(poster);
        vm.expectRevert(SICEscrowV04.NewTasksPaused.selector);
        escrow.postTask(TASK, _deadline(), keccak256("paused"), address(0));
        escrow.setNewTasksPaused(false);

        vm.prank(poster);
        uint256 id = escrow.postTask(TASK, _deadline(), keccak256("open"), address(0));
        vm.warp(_deadline() + 1);
        escrow.refundTask(id);
        assertEq(escrow.claimable(poster), TASK);
        assertEq(escrow.claimable(treasury), 0);
    }

    function testFuzz_feeOnlyOnWorkerGrossAndLiabilityMatchesBalance(uint96 amountRaw, uint16 share, uint8 feeRaw)
        public
    {
        uint256 amount = bound(amountRaw, 1, 100e6);
        uint16 shareBps = uint16(bound(share, 0, 10_000));
        uint16 nextFee = uint8(bound(feeRaw, 0, 99));
        escrow.setFeeBps(nextFee);

        vm.prank(poster);
        uint256 id = escrow.postAndAssign(amount, _deadline(), keccak256("fuzz"), worker, address(0));
        vm.prank(worker);
        escrow.submitResult(id, keccak256("result"));
        vm.prank(poster);
        escrow.disputeTask(id, keccak256("reason"));
        vm.prank(arbiter);
        escrow.resolveDispute(id, shareBps);

        uint256 workerGross = amount * shareBps / 10_000;
        uint256 fee = workerGross * nextFee / 10_000;
        uint256 workerNet = workerGross - fee;
        uint256 posterRefund = amount - workerGross;
        assertEq(escrow.claimable(worker), workerNet);
        assertEq(escrow.claimable(poster), posterRefund);
        assertEq(escrow.claimable(treasury), fee);
        assertEq(escrow.totalEscrowed() + escrow.claimableTotal(), usdc.balanceOf(address(escrow)));
    }

    // --- Regression tests for the two bugs reported on bounty #26 ---

    /// @dev Cap bypass (PR #35 F1, #38 F3, #43 H-01): settled-but-unclaimed credits must count toward the total cap.
    function test_regression_totalCapCountsUnclaimedCredits() public {
        _fillCapWithUnclaimedCredits();
        assertEq(escrow.totalEscrowed(), 0);
        assertEq(escrow.claimableTotal(), 1_000e6);
        assertEq(usdc.balanceOf(address(escrow)), 1_000e6);

        // Every posting path must refuse one more unit while the unclaimed credits fill the cap.
        usdc.mint(poster, 1e6);
        vm.startPrank(poster);
        vm.expectRevert(abi.encodeWithSelector(SICEscrowV04.AmountExceedsTvlCap.selector, 1_000e6 + 1, 1_000e6));
        escrow.postTask(1, _deadline(), keccak256("over"), address(0));
        vm.expectRevert(abi.encodeWithSelector(SICEscrowV04.AmountExceedsTvlCap.selector, 1_000e6 + 1, 1_000e6));
        escrow.postAndAssign(1, _deadline(), keccak256("over"), worker, address(0));
        vm.expectRevert(abi.encodeWithSelector(SICEscrowV04.AmountExceedsTvlCap.selector, 1_000e6 + 1, 1_000e6));
        escrow.postBounty(1, _deadline(), keccak256("over"), address(0));
        vm.stopPrank();
        assertEq(usdc.balanceOf(address(escrow)), 1_000e6);

        // The owner cannot set the cap below the full liability either.
        vm.expectRevert(abi.encodeWithSelector(SICEscrowV04.TvlCapBelowLiability.selector, 999e6, 1_000e6));
        escrow.setMaxTotalEscrowed(999e6);

        // Once 100 USDC of credits are pulled, exactly 100 USDC of new tasks fits and no more.
        vm.prank(worker);
        escrow.claim(worker, 99_500_000);
        vm.prank(treasury);
        escrow.claim(treasury, 500_000);
        assertEq(escrow.claimableTotal(), 900e6);
        vm.startPrank(poster);
        escrow.postTask(100e6, _deadline(), keccak256("fits"), address(0));
        vm.expectRevert(abi.encodeWithSelector(SICEscrowV04.AmountExceedsTvlCap.selector, 1_000e6 + 1, 1_000e6));
        escrow.postTask(1, _deadline(), keccak256("over"), address(0));
        vm.stopPrank();
        assertEq(escrow.totalEscrowed() + escrow.claimableTotal(), 1_000e6);
        assertEq(usdc.balanceOf(address(escrow)), 1_000e6);
    }

    /// @dev Signature replay (PR #40 finding 1): a plain claim must invalidate earlier claimFor signatures.
    function test_regression_plainClaimInvalidatesEarlierClaimForSignature() public {
        uint256 id = _hireAndSubmit(worker);
        vm.prank(poster);
        escrow.acceptTask(id);
        assertEq(escrow.claimable(worker), 995_000);

        address alternate = makeAddr("alternate");
        uint64 expiry = uint64(block.timestamp + 1 hours);
        bytes memory oldSignature = _sign(escrow, worker, alternate, 995_000, expiry);

        // The worker pulls directly, which must consume the signed nonce.
        vm.prank(worker);
        escrow.claim(worker, 995_000);
        assertEq(escrow.claimNonce(worker), 1);
        assertEq(escrow.claimable(worker), 0);

        // A later credit of the same amount must not be spendable with the old signature.
        uint256 id2 = _hireAndSubmit(worker);
        vm.prank(poster);
        escrow.acceptTask(id2);
        assertEq(escrow.claimable(worker), 995_000);
        vm.expectRevert(SICEscrowV04.BadClaimSignature.selector);
        escrow.claimFor(worker, alternate, 995_000, expiry, oldSignature);
        assertEq(usdc.balanceOf(alternate), 0);
        assertEq(escrow.claimable(worker), 995_000);

        // A fresh signature over the current nonce still works through claimFor.
        bytes memory freshSignature = _sign(escrow, worker, alternate, 995_000, expiry);
        escrow.claimFor(worker, alternate, 995_000, expiry, freshSignature);
        assertEq(usdc.balanceOf(alternate), 995_000);
        assertEq(escrow.claimable(worker), 0);
        assertEq(escrow.claimNonce(worker), 2);
    }

    function test_regression_failedPlainClaimDoesNotBumpNonce() public {
        vm.prank(worker);
        vm.expectRevert(SICEscrowV04.ClaimAmount.selector);
        escrow.claim(worker, 1);
        assertEq(escrow.claimNonce(worker), 0);
    }

    function _fillCapWithUnclaimedCredits() internal {
        usdc.mint(poster, 1_000e6);
        for (uint256 i = 0; i < 10; i++) {
            vm.prank(poster);
            uint256 id = escrow.postAndAssign(100e6, _deadline(), keccak256("spec"), worker, address(0));
            vm.prank(worker);
            escrow.submitResult(id, keccak256("result"));
            vm.prank(poster);
            escrow.acceptTask(id);
        }
    }

    function _hireAndSubmit(address worker_) internal returns (uint256 id) {
        vm.prank(poster);
        id = escrow.postAndAssign(TASK, _deadline(), keccak256("spec"), worker_, address(0));
        vm.prank(worker_);
        escrow.submitResult(id, keccak256("result"));
    }

    function _deadline() internal view returns (uint64) {
        return uint64(block.timestamp + 7 days);
    }

    function _sign(SICEscrowV04 boxed, address creditor, address to, uint256 amount, uint64 expiry)
        internal
        view
        returns (bytes memory)
    {
        bytes32 digest = boxed.claimDigest(creditor, to, amount, expiry);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(WORKER_KEY, digest);
        return abi.encodePacked(r, s, v);
    }
}
