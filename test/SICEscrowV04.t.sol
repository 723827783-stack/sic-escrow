// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {MockUSDC} from "../src/MockUSDC.sol";
import {SICEscrowV04} from "../contracts/SICEscrowV04.sol";
import {DeployV04BaseSepolia} from "../script/DeployV04BaseSepolia.s.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {IERC1271} from "@openzeppelin/contracts/interfaces/IERC1271.sol";

/// @dev Minimal ERC-1271 wallet: a signature is valid when its owner EOA signed the digest.
contract MockSmartWallet is IERC1271 {
    address public immutable owner;

    constructor(address owner_) {
        owner = owner_;
    }

    function isValidSignature(bytes32 hash, bytes calldata signature) external view returns (bytes4) {
        (address signer, ECDSA.RecoverError err,) = ECDSA.tryRecover(hash, signature);
        if (err == ECDSA.RecoverError.NoError && signer == owner) return IERC1271.isValidSignature.selector;
        return 0xffffffff;
    }
}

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
        escrow.selectSubmission(id, other, keccak256("second"));
        assertEq(escrow.getTask(id).worker, other);
        assertEq(escrow.getTask(id).resultHash, keccak256("second"));

        vm.warp(block.timestamp + REVIEW_WINDOW);
        escrow.finalizeTask(id);
        assertEq(escrow.claimable(other), 995_000);
        assertEq(escrow.claimable(worker), 0);

        SICEscrowV04.Challenge memory challenge = escrow.paymentChallenge(id);
        assertEq(challenge.worker, other);
        assertEq(challenge.bounty, true);
        assertEq(challenge.amount, TASK);
        assertEq(uint8(challenge.status), uint8(SICEscrowV04.Status.Accepted));
    }

    function test_unrefereedBountyRefundsAfterTheDeadlineWithNoFee() public {
        vm.prank(poster);
        uint256 id = escrow.postBounty(TASK, _deadline(), keccak256("spec"), address(0));
        vm.prank(worker);
        escrow.submitProposal(id, keccak256("work"));
        uint64 deadline = escrow.getTask(id).deadline;
        vm.warp(uint256(deadline) + escrow.SELECTION_GRACE() + 1);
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

    // --- Regression tests for the remaining bounty #26 findings ---

    /// @dev PR #83 H-1: a dispute with an absent per-task arbiter must not lock funds forever.
    function test_regression_defaultArbiterCanRuleAfterTakeoverDelay() public {
        address absent = makeAddr("absentArbiter");
        uint256 id = _hireSubmitAndDispute(absent);
        uint64 disputedAt = escrow.getTask(id).disputedAt;
        assertEq(disputedAt, uint64(block.timestamp));

        vm.warp(uint256(disputedAt) + escrow.DEFAULT_ARBITER_TAKEOVER() - 1);
        vm.prank(arbiter);
        vm.expectRevert(SICEscrowV04.NotArbiter.selector);
        escrow.resolveDispute(id, 10_000);

        vm.warp(uint256(disputedAt) + escrow.DEFAULT_ARBITER_TAKEOVER());
        vm.prank(other);
        vm.expectRevert(SICEscrowV04.NotArbiter.selector);
        escrow.resolveDispute(id, 10_000);
        vm.prank(arbiter);
        escrow.resolveDispute(id, 10_000);
        assertEq(uint8(escrow.getTask(id).status), uint8(SICEscrowV04.Status.Accepted));
        assertEq(escrow.claimable(worker), 995_000);
        assertEq(escrow.totalEscrowed() + escrow.claimableTotal(), usdc.balanceOf(address(escrow)));
    }

    /// @dev PR #83 H-1: after DISPUTE_TIMEOUT anyone can settle the dispute as a neutral 50/50 split.
    function test_regression_expiredDisputeSettlesFiftyFifty() public {
        uint256 id = _hireSubmitAndDispute(makeAddr("absentArbiter"));
        uint64 disputedAt = escrow.getTask(id).disputedAt;

        vm.warp(uint256(disputedAt) + escrow.DISPUTE_TIMEOUT() - 1);
        vm.expectRevert(SICEscrowV04.DisputeNotExpired.selector);
        escrow.resolveExpiredDispute(id);

        vm.warp(uint256(disputedAt) + escrow.DISPUTE_TIMEOUT());
        vm.prank(other);
        escrow.resolveExpiredDispute(id);
        assertEq(uint8(escrow.getTask(id).status), uint8(SICEscrowV04.Status.Resolved));
        assertEq(escrow.claimable(worker), 497_500);
        assertEq(escrow.claimable(treasury), 2_500);
        assertEq(escrow.claimable(poster), 500_000);
        assertEq(escrow.totalEscrowed(), 0);
        assertEq(escrow.claimableTotal(), usdc.balanceOf(address(escrow)));

        vm.expectRevert(abi.encodeWithSelector(SICEscrowV04.InvalidStatus.selector, SICEscrowV04.Status.Resolved));
        escrow.resolveExpiredDispute(id);
    }

    function test_regression_expiredDisputeCannotSettleNonDisputedTask() public {
        uint256 id = _hireAndSubmit(worker);
        vm.warp(block.timestamp + 60 days);
        vm.expectRevert(abi.encodeWithSelector(SICEscrowV04.InvalidStatus.selector, SICEscrowV04.Status.Submitted));
        escrow.resolveExpiredDispute(id);
    }

    /// @dev PR #43 H-02: a worker swapping the proposal in front of selection must make the selection revert.
    function test_regression_selectionBindsTheReviewedProposal() public {
        uint256 id = _postBounty();
        vm.prank(worker);
        escrow.submitProposal(id, keccak256("good"));
        // The poster reviews "good". The worker front-runs the selection with a swap.
        vm.prank(worker);
        escrow.submitProposal(id, keccak256("garbage"));

        vm.prank(poster);
        vm.expectRevert(
            abi.encodeWithSelector(SICEscrowV04.ProposalMismatch.selector, keccak256("good"), keccak256("garbage"))
        );
        escrow.selectSubmission(id, worker, keccak256("good"));
        assertEq(uint8(escrow.getTask(id).status), uint8(SICEscrowV04.Status.Open));

        vm.prank(poster);
        escrow.selectSubmission(id, worker, keccak256("garbage"));
        assertEq(escrow.getTask(id).resultHash, keccak256("garbage"));
    }

    /// @dev PR #43 M-01: proposals made on time can still be selected during the grace window; late ones cannot be made.
    function test_regression_selectAfterDeadlineWithinGrace() public {
        uint256 id = _postBounty();
        uint64 deadline = escrow.getTask(id).deadline;
        vm.prank(worker);
        escrow.submitProposal(id, keccak256("ontime"));

        vm.warp(uint256(deadline) + 1);
        vm.prank(other);
        vm.expectRevert(SICEscrowV04.DeadlinePassed.selector);
        escrow.submitProposal(id, keccak256("late"));
        vm.prank(worker);
        vm.expectRevert(SICEscrowV04.DeadlinePassed.selector);
        escrow.submitProposal(id, keccak256("swap-late"));

        // Nobody can refund out from under the poster during the grace window.
        vm.expectRevert(SICEscrowV04.DeadlineNotReached.selector);
        escrow.refundTask(id);

        vm.warp(uint256(deadline) + escrow.SELECTION_GRACE());
        vm.prank(poster);
        escrow.selectSubmission(id, worker, keccak256("ontime"));
        assertEq(uint8(escrow.getTask(id).status), uint8(SICEscrowV04.Status.Submitted));
    }

    function test_regression_selectionWindowClosesAndRefundOpens() public {
        uint256 id = _postBounty();
        uint64 deadline = escrow.getTask(id).deadline;
        vm.prank(worker);
        escrow.submitProposal(id, keccak256("ontime"));
        vm.warp(uint256(deadline) + escrow.SELECTION_GRACE() + 1);
        vm.prank(poster);
        vm.expectRevert(SICEscrowV04.SelectionWindowClosed.selector);
        escrow.selectSubmission(id, worker, keccak256("ontime"));
        escrow.refundTask(id);
        assertEq(escrow.claimable(poster), TASK);
    }

    function test_bountyWithoutProposalsRefundsRightAfterDeadline() public {
        uint256 id = _postBounty();
        vm.warp(uint256(escrow.getTask(id).deadline) + 1);
        escrow.refundTask(id);
        assertEq(escrow.claimable(poster), TASK);
    }

    /// @dev PR #43 M-02, PR #40 info: a free proposal must not lock the poster's USDC until the deadline.
    function test_regression_spamProposalDoesNotBlockCancel() public {
        uint256 id = _postBounty();
        vm.prank(other);
        escrow.submitProposal(id, keccak256("spam"));
        vm.prank(poster);
        escrow.cancelTask(id);
        assertEq(uint8(escrow.getTask(id).status), uint8(SICEscrowV04.Status.Cancelled));
        assertEq(escrow.claimable(poster), TASK);
        assertEq(escrow.totalEscrowed(), 0);

        vm.prank(worker);
        vm.expectRevert(abi.encodeWithSelector(SICEscrowV04.InvalidStatus.selector, SICEscrowV04.Status.Cancelled));
        escrow.submitProposal(id, keccak256("after"));
    }

    function test_selectedWorkerCannotBeCancelledOut() public {
        uint256 id = _postBounty();
        vm.prank(worker);
        escrow.submitProposal(id, keccak256("work"));
        vm.prank(poster);
        escrow.selectSubmission(id, worker, keccak256("work"));
        vm.prank(poster);
        vm.expectRevert(abi.encodeWithSelector(SICEscrowV04.NotCancellable.selector, SICEscrowV04.Status.Submitted));
        escrow.cancelTask(id);
    }

    /// @dev PR #43 M-03: claimFor must accept ERC-1271 smart-wallet signatures and still reject bad ones.
    function test_regression_claimForAcceptsErc1271Wallet() public {
        uint256 ownerKey = 0xB0B;
        MockSmartWallet wallet = new MockSmartWallet(vm.addr(ownerKey));
        uint256 id = _hireAndSubmit(address(wallet));
        vm.prank(poster);
        escrow.acceptTask(id);
        assertEq(escrow.claimable(address(wallet)), 995_000);

        address to = makeAddr("walletPayout");
        uint64 expiry = uint64(block.timestamp + 1 hours);
        bytes32 digest = escrow.claimDigest(address(wallet), to, 995_000, expiry);

        (uint8 v, bytes32 r, bytes32 s) = vm.sign(WORKER_KEY, digest);
        vm.expectRevert(SICEscrowV04.BadClaimSignature.selector);
        escrow.claimFor(address(wallet), to, 995_000, expiry, abi.encodePacked(r, s, v));

        (v, r, s) = vm.sign(ownerKey, digest);
        escrow.claimFor(address(wallet), to, 995_000, expiry, abi.encodePacked(r, s, v));
        assertEq(usdc.balanceOf(to), 995_000);
        assertEq(escrow.claimable(address(wallet)), 0);
        assertEq(escrow.claimNonce(address(wallet)), 1);

        vm.expectRevert(SICEscrowV04.BadClaimSignature.selector);
        escrow.claimFor(address(wallet), to, 995_000, expiry, abi.encodePacked(r, s, v));
    }

    function test_claimForRejectsWrongEoaSigner() public {
        uint256 id = _hireAndSubmit(worker);
        vm.prank(poster);
        escrow.acceptTask(id);
        uint64 expiry = uint64(block.timestamp + 1 hours);
        bytes32 digest = escrow.claimDigest(worker, other, 995_000, expiry);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(0xBAD, digest);
        vm.expectRevert(SICEscrowV04.BadClaimSignature.selector);
        escrow.claimFor(worker, other, 995_000, expiry, abi.encodePacked(r, s, v));
    }

    /// @dev PR #40 L2/L3, #43 L-01, #83 L-1: previewRelease and paymentChallenge must report what really happens.
    function test_regression_viewsReportActualSettlement() public {
        uint256 id = _hireSubmitAndDispute(address(0));
        vm.expectRevert(SICEscrowV04.PreviewNeedsShare.selector);
        escrow.previewRelease(id);
        (uint256 pNet, uint256 pFee, uint256 pRefund) = escrow.previewResolve(id, 2_500);
        assertEq(pNet, 248_750);
        assertEq(pFee, 1_250);
        assertEq(pRefund, 750_000);

        vm.prank(arbiter);
        escrow.resolveDispute(id, 2_500);
        (uint256 net, uint256 fee, uint256 refund) = escrow.previewRelease(id);
        assertEq(net, escrow.claimable(worker));
        assertEq(fee, escrow.claimable(treasury));
        assertEq(refund, escrow.claimable(poster));
        assertEq(net, 248_750);
        assertEq(refund, 750_000);

        SICEscrowV04.Challenge memory challenge = escrow.paymentChallenge(id);
        assertEq(challenge.amount, TASK);
        assertEq(uint8(challenge.status), uint8(SICEscrowV04.Status.Resolved));
        assertEq(escrow.getTask(id).workerGross, 250_000);
    }

    function test_previewReleaseAfterRefundAndBeforeSettlement() public {
        uint256 id = _hireAndSubmit(worker);
        (uint256 net, uint256 fee, uint256 refund) = escrow.previewRelease(id);
        assertEq(net, 995_000);
        assertEq(fee, 5_000);
        assertEq(refund, 0);

        vm.prank(poster);
        uint256 id2 = escrow.postTask(TASK, _deadline(), keccak256("spec"), address(0));
        vm.warp(_deadline() + 1);
        escrow.refundTask(id2);
        (net, fee, refund) = escrow.previewRelease(id2);
        assertEq(net, 0);
        assertEq(fee, 0);
        assertEq(refund, TASK);
        assertEq(escrow.paymentChallenge(id2).amount, TASK);
        // A refunded task cannot be refunded or cancelled again even though amount is kept.
        vm.expectRevert(abi.encodeWithSelector(SICEscrowV04.NotRefundable.selector, SICEscrowV04.Status.Refunded));
        escrow.refundTask(id2);
        vm.prank(poster);
        vm.expectRevert(abi.encodeWithSelector(SICEscrowV04.NotCancellable.selector, SICEscrowV04.Status.Refunded));
        escrow.cancelTask(id2);
        assertEq(escrow.totalEscrowed() + escrow.claimableTotal(), usdc.balanceOf(address(escrow)));
    }

    /// @dev The v0.4 deploy script targets Base Sepolia only and deploys SICEscrowV04 with mainnet disabled.
    ///      Runs only inside the local test EVM; nothing is broadcast to a network.
    function test_deployScriptDeploysV04OnBaseSepoliaOnly() public {
        DeployV04BaseSepolia deployer = new DeployV04BaseSepolia();
        vm.setEnv("USDC_ADDRESS", vm.toString(address(usdc)));
        vm.setEnv("FEE_RECIPIENT", vm.toString(treasury));
        vm.setEnv("ARBITER", vm.toString(arbiter));
        vm.setEnv("PRIVATE_KEY", vm.toString(uint256(0xDE9107)));
        vm.setEnv("MAX_TASK_AMOUNT", "50000000");
        vm.setEnv("MAX_TOTAL_ESCROWED", "500000000");

        vm.expectRevert(bytes("DeployV04BaseSepolia: Base Sepolia (84532) only"));
        deployer.run();

        vm.chainId(84532);
        SICEscrowV04 deployed = deployer.run();
        assertEq(deployed.VERSION(), "SICEscrow-0.4.0-draft");
        assertEq(deployed.mainnetEnabled(), false);
        assertEq(address(deployed.usdc()), address(usdc));
        assertEq(deployed.maxTaskAmount(), 50e6);
        assertEq(deployed.maxTotalEscrowed(), 500e6);

        vm.setEnv("USDC_ADDRESS", "0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913");
        vm.expectRevert(bytes("DeployV04BaseSepolia: refusing Base mainnet USDC"));
        deployer.run();
    }

    function _postBounty() internal returns (uint256 id) {
        vm.prank(poster);
        id = escrow.postBounty(TASK, _deadline(), keccak256("spec"), address(0));
    }

    function _hireSubmitAndDispute(address taskArbiter_) internal returns (uint256 id) {
        vm.prank(poster);
        id = escrow.postAndAssign(TASK, _deadline(), keccak256("spec"), worker, taskArbiter_);
        vm.prank(worker);
        escrow.submitResult(id, keccak256("result"));
        vm.prank(poster);
        escrow.disputeTask(id, keccak256("reason"));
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
