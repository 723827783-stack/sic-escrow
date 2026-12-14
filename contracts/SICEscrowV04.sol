// DRAFT - NOT AUDITED - TESTNET ONLY. Not deployed. Do not use with real funds.
// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {MessageHashUtils} from "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";
import {SicSupportedChain} from "../src/SicSupportedChain.sol";

/// @title SICEscrowV04
/// @notice Prototype for a future SIC deployment. Not the live v0.3.0 contract and not an upgrade of it.
/// @dev Settlement credits pull-balances. A reverting USDC transfer can no longer roll a payout back.
///      The worker or fee recipient later calls `claim` and may name a different receiving address.
///      A bounty collects proposals and the poster picks one. The default arbiter can be overridden per task.
contract SICEscrowV04 is SicSupportedChain, Ownable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    string public constant VERSION = "SICEscrow-0.4.0-draft";
    uint16 public constant MAX_FEE_BPS = 99;
    uint256 public constant BPS_DENOMINATOR = 10_000;
    uint64 public constant MIN_REVIEW_WINDOW = 60;
    uint64 public constant MAX_REVIEW_WINDOW = 30 days;
    uint256 public constant ABSOLUTE_MAX_TASK_AMOUNT = 100e6;
    uint256 public constant ABSOLUTE_MAX_TVL = 1_000e6;

    bytes32 public constant CLAIM_TYPEHASH =
        keccak256("Claim(address creditor,address to,uint256 amount,uint256 nonce,uint64 expiry)");

    enum Status {
        None,
        Open,
        Assigned,
        Submitted,
        Disputed,
        Accepted,
        Refunded,
        Resolved,
        Cancelled
    }

    struct Task {
        address poster;
        address worker;
        address taskArbiter;
        uint256 amount;
        uint64 deadline;
        uint64 postedAt;
        uint64 submittedAt;
        uint16 feeBpsSnapshot;
        Status status;
        bool bounty;
        bytes32 specHash;
        bytes32 resultHash;
        bytes32 disputeReasonHash;
    }

    /// @notice Fields an agent or an HTTP 402 handler can quote without parsing logs.
    struct Challenge {
        uint256 chainId;
        address escrow;
        address asset;
        uint256 taskId;
        uint256 amount;
        uint64 deadline;
        address poster;
        address worker;
        address arbiter;
        bytes32 specHash;
        bool bounty;
        Status status;
    }

    error ZeroAddress();
    error TokenHasNoCode(address token);
    error FeeExceedsCap(uint16 requested, uint16 maxBps);
    error FeeRecipientIsEscrow();
    error ReviewWindowOutOfRange(uint64 window);
    error NewTasksPaused();
    error ZeroAmount();
    error AmountTooLarge(uint256 amount);
    error AmountExceedsTaskCap(uint256 amount, uint256 maxTaskAmount);
    error AmountExceedsTvlCap(uint256 nextTotal, uint256 maxTotalEscrowed);
    error TaskCapOutOfRange(uint256 requested, uint256 ceiling);
    error TvlCapOutOfRange(uint256 requested, uint256 ceiling);
    error TaskCapExceedsTvl(uint256 taskCap, uint256 tvlCap);
    error TvlCapBelowLiability(uint256 requested, uint256 totalEscrowed);
    error AmountNotReceived(uint256 received, uint256 expected);
    error DeadlineNotFuture();
    error DeadlinePassed();
    error DeadlineNotReached();
    error EmptyHash();
    error TaskNotFound(uint256 taskId);
    error InvalidStatus(Status current);
    error NotPoster();
    error NotWorker();
    error NotParty();
    error NotArbiter();
    error PosterCannotWork();
    error NotRefundable(Status current);
    error NotCancellable(Status current);
    error ReviewWindowElapsed();
    error ReviewWindowNotElapsed();
    error ShareOutOfRange(uint16 workerShareBps);
    error ShareExceedsAmount(uint256 workerGross, uint256 amount);
    error EthNotAccepted();
    error ArbiterIsEscrow();
    error BountyMode();
    error NotBounty();
    error NoProposal();
    error ProposalsPending();
    error InvalidRecipient();
    error ClaimAmount();
    error ClaimExpired();
    error BadClaimSignature();

    event TaskPosted(
        uint256 indexed taskId,
        address indexed poster,
        uint256 amount,
        uint64 deadline,
        bytes32 specHash,
        uint16 feeBpsSnapshot,
        address taskArbiter,
        bool bounty
    );
    event TaskClaimed(uint256 indexed taskId, address indexed worker);
    event TaskAssigned(uint256 indexed taskId, address indexed worker, address indexed assignedBy);
    event ProposalSubmitted(uint256 indexed taskId, address indexed worker, bytes32 resultHash);
    event SubmissionSelected(uint256 indexed taskId, address indexed worker, bytes32 resultHash);
    event ResultSubmitted(uint256 indexed taskId, address indexed worker, bytes32 resultHash);
    event TaskAccepted(uint256 indexed taskId, address indexed worker, uint256 workerNet, uint256 fee);
    event TaskFinalized(
        uint256 indexed taskId, address indexed worker, address indexed caller, uint256 workerNet, uint256 fee
    );
    event TaskDisputed(uint256 indexed taskId, address indexed caller, bytes32 reasonHash);
    event DisputeResolved(
        uint256 indexed taskId,
        address indexed arbiter,
        uint16 workerShareBps,
        uint256 workerNet,
        uint256 posterRefund,
        uint256 fee
    );
    event TaskRefunded(uint256 indexed taskId, address indexed poster, uint256 amount);
    event TaskCancelled(uint256 indexed taskId, address indexed poster, uint256 amount);
    event PayoutCredited(uint256 indexed taskId, address indexed account, uint256 amount);
    event Claimed(address indexed creditor, address indexed to, uint256 amount);
    event FeeBpsUpdated(uint16 previousFeeBps, uint16 newFeeBps);
    event FeeRecipientUpdated(address indexed previousRecipient, address indexed newRecipient);
    event NewTasksPauseUpdated(bool paused);
    event TaskCapUpdated(uint256 previousCap, uint256 newCap);
    event TvlCapUpdated(uint256 previousCap, uint256 newCap);

    IERC20 public immutable usdc;
    address public immutable arbiter;
    uint64 public immutable reviewWindow;
    bool public immutable mainnetEnabled;
    bytes32 public immutable DOMAIN_SEPARATOR;

    address public feeRecipient;
    uint16 public feeBps;
    bool public newTasksPaused;
    uint256 public maxTaskAmount;
    uint256 public maxTotalEscrowed;
    uint256 public nextTaskId = 1;
    uint256 public totalEscrowed;

    /// @notice USDC credited to an address and not yet pulled.
    mapping(address account => uint256 amount) public claimable;

    /// @notice Sum of `claimable`. Together with `totalEscrowed` this is the contract's liability.
    uint256 public claimableTotal;

    mapping(address account => uint256 nonce) public claimNonce;
    mapping(uint256 taskId => Task task) private _tasks;
    mapping(uint256 taskId => mapping(address worker => bytes32 resultHash)) public proposals;
    mapping(uint256 taskId => uint256 count) public proposalCount;

    modifier whenAcceptingNewTasks() {
        if (newTasksPaused) revert NewTasksPaused();
        _;
    }

    constructor(
        address usdc_,
        address feeRecipient_,
        address arbiter_,
        uint16 initialFeeBps,
        uint64 reviewWindow_,
        bool mainnetEnabled_
    ) Ownable(msg.sender) {
        _requireSupportedChain(mainnetEnabled_);
        mainnetEnabled = mainnetEnabled_;
        if (usdc_ == address(0) || feeRecipient_ == address(0) || arbiter_ == address(0)) revert ZeroAddress();
        if (usdc_.code.length == 0) revert TokenHasNoCode(usdc_);
        if (feeRecipient_ == address(this)) revert FeeRecipientIsEscrow();
        if (arbiter_ == address(this)) revert ArbiterIsEscrow();
        if (initialFeeBps > MAX_FEE_BPS) revert FeeExceedsCap(initialFeeBps, MAX_FEE_BPS);
        if (reviewWindow_ < MIN_REVIEW_WINDOW || reviewWindow_ > MAX_REVIEW_WINDOW) {
            revert ReviewWindowOutOfRange(reviewWindow_);
        }

        usdc = IERC20(usdc_);
        feeRecipient = feeRecipient_;
        arbiter = arbiter_;
        feeBps = initialFeeBps;
        reviewWindow = reviewWindow_;
        maxTaskAmount = ABSOLUTE_MAX_TASK_AMOUNT;
        maxTotalEscrowed = ABSOLUTE_MAX_TVL;
        DOMAIN_SEPARATOR = keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256(bytes("SICEscrow")),
                keccak256(bytes("0.4.0")),
                block.chainid,
                address(this)
            )
        );

        emit FeeBpsUpdated(0, initialFeeBps);
        emit FeeRecipientUpdated(address(0), feeRecipient_);
        emit TaskCapUpdated(0, maxTaskAmount);
        emit TvlCapUpdated(0, maxTotalEscrowed);
    }

    /// @notice Open a first-come task. `taskArbiter_` of the zero address uses the deployment arbiter.
    function postTask(uint256 amount, uint64 deadline, bytes32 specHash, address taskArbiter_)
        external
        whenAcceptingNewTasks
        nonReentrant
        returns (uint256 taskId)
    {
        taskId = _open(amount, deadline, specHash, taskArbiter_, false);
    }

    /// @notice Open a task and assign `worker_` in the same transaction.
    function postAndAssign(
        uint256 amount,
        uint64 deadline,
        bytes32 specHash,
        address worker_,
        address taskArbiter_
    ) external whenAcceptingNewTasks nonReentrant returns (uint256 taskId) {
        taskId = _open(amount, deadline, specHash, taskArbiter_, false);
        _take(taskId, worker_, true);
    }

    /// @notice Open a bounty. Workers submit proposals. The poster picks one. Nobody is paid for being first.
    function postBounty(uint256 amount, uint64 deadline, bytes32 specHash, address taskArbiter_)
        external
        whenAcceptingNewTasks
        nonReentrant
        returns (uint256 taskId)
    {
        taskId = _open(amount, deadline, specHash, taskArbiter_, true);
    }

    function claimTask(uint256 taskId) external nonReentrant {
        if (_requireTask(taskId).bounty) revert BountyMode();
        _take(taskId, msg.sender, false);
    }

    function assignWorker(uint256 taskId, address worker_) external nonReentrant {
        Task storage task = _requireTask(taskId);
        if (task.bounty) revert BountyMode();
        if (msg.sender != task.poster) revert NotPoster();
        _take(taskId, worker_, true);
    }

    /// @notice Record or replace a bounty proposal. Does not assign the worker and does not move USDC.
    function submitProposal(uint256 taskId, bytes32 resultHash) external nonReentrant {
        Task storage task = _requireTask(taskId);
        if (!task.bounty) revert NotBounty();
        if (task.status != Status.Open) revert InvalidStatus(task.status);
        if (msg.sender == task.poster) revert PosterCannotWork();
        if (block.timestamp > task.deadline) revert DeadlinePassed();
        if (resultHash == bytes32(0)) revert EmptyHash();
        if (proposals[taskId][msg.sender] == bytes32(0)) proposalCount[taskId] += 1;
        proposals[taskId][msg.sender] = resultHash;
        emit ProposalSubmitted(taskId, msg.sender, resultHash);
    }

    /// @notice Poster chooses the proposal that will be reviewed. That worker is the only one who can be paid.
    function selectSubmission(uint256 taskId, address worker_) external nonReentrant {
        Task storage task = _requireTask(taskId);
        if (!task.bounty) revert NotBounty();
        if (msg.sender != task.poster) revert NotPoster();
        if (task.status != Status.Open) revert InvalidStatus(task.status);
        if (block.timestamp > task.deadline) revert DeadlinePassed();
        bytes32 resultHash = proposals[taskId][worker_];
        if (resultHash == bytes32(0)) revert NoProposal();

        task.worker = worker_;
        task.resultHash = resultHash;
        task.submittedAt = uint64(block.timestamp);
        task.status = Status.Submitted;
        emit SubmissionSelected(taskId, worker_, resultHash);
    }

    function submitResult(uint256 taskId, bytes32 resultHash) external nonReentrant {
        Task storage task = _requireTask(taskId);
        if (task.bounty) revert BountyMode();
        if (task.status != Status.Assigned) revert InvalidStatus(task.status);
        if (msg.sender != task.worker) revert NotWorker();
        if (block.timestamp > task.deadline) revert DeadlinePassed();
        if (resultHash == bytes32(0)) revert EmptyHash();
        task.resultHash = resultHash;
        task.submittedAt = uint64(block.timestamp);
        task.status = Status.Submitted;
        emit ResultSubmitted(taskId, msg.sender, resultHash);
    }

    function acceptTask(uint256 taskId) external nonReentrant {
        Task storage task = _requireTask(taskId);
        if (msg.sender != task.poster) revert NotPoster();
        if (task.status != Status.Submitted) revert InvalidStatus(task.status);
        _settle(taskId, task, task.amount, Status.Accepted, false);
    }

    function finalizeTask(uint256 taskId) external nonReentrant {
        Task storage task = _requireTask(taskId);
        if (task.status != Status.Submitted) revert InvalidStatus(task.status);
        if (block.timestamp < uint256(task.submittedAt) + uint256(reviewWindow)) revert ReviewWindowNotElapsed();
        _settle(taskId, task, task.amount, Status.Accepted, true);
    }

    function disputeTask(uint256 taskId, bytes32 reasonHash) external nonReentrant {
        Task storage task = _requireTask(taskId);
        if (msg.sender != task.poster && msg.sender != task.worker) revert NotParty();
        if (task.status != Status.Submitted) revert InvalidStatus(task.status);
        if (reasonHash == bytes32(0)) revert EmptyHash();
        if (block.timestamp >= uint256(task.submittedAt) + uint256(reviewWindow)) revert ReviewWindowElapsed();
        task.disputeReasonHash = reasonHash;
        task.status = Status.Disputed;
        emit TaskDisputed(taskId, msg.sender, reasonHash);
    }

    function resolveDispute(uint256 taskId, uint16 workerShareBps) external nonReentrant {
        Task storage task = _requireTask(taskId);
        if (msg.sender != _arbiterOf(task)) revert NotArbiter();
        if (task.status != Status.Disputed) revert InvalidStatus(task.status);
        if (workerShareBps > BPS_DENOMINATOR) revert ShareOutOfRange(workerShareBps);

        uint256 amount = task.amount;
        uint256 workerGross = _applyBps(amount, workerShareBps);
        Status terminal;
        if (workerGross == 0) terminal = Status.Refunded;
        else if (workerGross == amount) terminal = Status.Accepted;
        else terminal = Status.Resolved;

        (uint256 workerNet, uint256 fee, uint256 posterRefund) = _preview(amount, workerGross, task.feeBpsSnapshot);
        emit DisputeResolved(taskId, msg.sender, workerShareBps, workerNet, posterRefund, fee);
        _close(taskId, task, workerGross, terminal);
    }

    function refundTask(uint256 taskId) external nonReentrant {
        Task storage task = _requireTask(taskId);
        if (task.status != Status.Open && task.status != Status.Assigned) revert NotRefundable(task.status);
        if (block.timestamp <= task.deadline) revert DeadlineNotReached();
        uint256 amount = task.amount;
        address poster = task.poster;
        task.amount = 0;
        task.status = Status.Refunded;
        totalEscrowed -= amount;
        emit TaskRefunded(taskId, poster, amount);
        _credit(taskId, poster, amount);
    }

    function cancelTask(uint256 taskId) external nonReentrant {
        Task storage task = _requireTask(taskId);
        if (msg.sender != task.poster) revert NotPoster();
        if (task.status != Status.Open) revert NotCancellable(task.status);
        if (task.bounty && proposalCount[taskId] > 0) revert ProposalsPending();
        uint256 amount = task.amount;
        address poster = task.poster;
        task.amount = 0;
        task.status = Status.Cancelled;
        totalEscrowed -= amount;
        emit TaskCancelled(taskId, poster, amount);
        _credit(taskId, poster, amount);
    }

    /// @notice Pull `amount` of this caller's credited USDC to `to`. `to` may be an address USDC will accept.
    /// @dev Bumps the caller's `claimNonce`, so any `claimFor` signature signed before this call is no longer valid.
    function claim(address to, uint256 amount) external nonReentrant {
        claimNonce[msg.sender] += 1;
        _claim(msg.sender, to, amount);
    }

    /// @notice Pull `creditor`'s USDC to `to` using the creditor's EIP-712 signature. A relayer pays the gas.
    function claimFor(address creditor, address to, uint256 amount, uint64 expiry, bytes calldata signature)
        external
        nonReentrant
    {
        if (block.timestamp > expiry) revert ClaimExpired();
        bytes32 digest = claimDigest(creditor, to, amount, expiry);
        address signer = ECDSA.recover(digest, signature);
        if (signer != creditor) revert BadClaimSignature();
        claimNonce[creditor] += 1;
        _claim(creditor, to, amount);
    }

    function setFeeBps(uint16 newFeeBps) external onlyOwner nonReentrant {
        if (newFeeBps > MAX_FEE_BPS) revert FeeExceedsCap(newFeeBps, MAX_FEE_BPS);
        uint16 previous = feeBps;
        feeBps = newFeeBps;
        emit FeeBpsUpdated(previous, newFeeBps);
    }

    /// @notice Future fees credit this address. Balances already in `claimable` stay with the previous recipient.
    function setFeeRecipient(address next) external onlyOwner nonReentrant {
        if (next == address(0)) revert ZeroAddress();
        if (next == address(this)) revert FeeRecipientIsEscrow();
        address previous = feeRecipient;
        feeRecipient = next;
        emit FeeRecipientUpdated(previous, next);
    }

    function setNewTasksPaused(bool next) external onlyOwner nonReentrant {
        newTasksPaused = next;
        emit NewTasksPauseUpdated(next);
    }

    function setMaxTaskAmount(uint256 next) external onlyOwner nonReentrant {
        if (next == 0 || next > ABSOLUTE_MAX_TASK_AMOUNT) revert TaskCapOutOfRange(next, ABSOLUTE_MAX_TASK_AMOUNT);
        if (next > maxTotalEscrowed) revert TaskCapExceedsTvl(next, maxTotalEscrowed);
        uint256 previous = maxTaskAmount;
        maxTaskAmount = next;
        emit TaskCapUpdated(previous, next);
    }

    function setMaxTotalEscrowed(uint256 next) external onlyOwner nonReentrant {
        if (next == 0 || next > ABSOLUTE_MAX_TVL) revert TvlCapOutOfRange(next, ABSOLUTE_MAX_TVL);
        if (next < totalEscrowed + claimableTotal) revert TvlCapBelowLiability(next, totalEscrowed + claimableTotal);
        if (next < maxTaskAmount) revert TaskCapExceedsTvl(maxTaskAmount, next);
        uint256 previous = maxTotalEscrowed;
        maxTotalEscrowed = next;
        emit TvlCapUpdated(previous, next);
    }

    function quoteFee(uint256 amount) external view returns (uint256 fee, uint256 workerNet) {
        fee = _applyBps(amount, feeBps);
        workerNet = amount - fee;
    }

    function previewRelease(uint256 taskId)
        external
        view
        returns (uint256 workerNet, uint256 fee, uint256 posterRefund)
    {
        Task storage task = _requireTask(taskId);
        return _preview(task.amount, task.amount, task.feeBpsSnapshot);
    }

    function effectiveArbiter(uint256 taskId) external view returns (address) {
        return _arbiterOf(_requireTask(taskId));
    }

    function getTask(uint256 taskId) external view returns (Task memory) {
        return _requireTask(taskId);
    }

    function paymentChallenge(uint256 taskId) external view returns (Challenge memory challenge) {
        Task storage task = _requireTask(taskId);
        challenge = Challenge({
            chainId: block.chainid,
            escrow: address(this),
            asset: address(usdc),
            taskId: taskId,
            amount: task.amount,
            deadline: task.deadline,
            poster: task.poster,
            worker: task.worker,
            arbiter: _arbiterOf(task),
            specHash: task.specHash,
            bounty: task.bounty,
            status: task.status
        });
    }

    /// @notice Digest the creditor signs so a relayer can call `claimFor`.
    function claimDigest(address creditor, address to, uint256 amount, uint64 expiry) public view returns (bytes32) {
        bytes32 structHash =
            keccak256(abi.encode(CLAIM_TYPEHASH, creditor, to, amount, claimNonce[creditor], expiry));
        return MessageHashUtils.toTypedDataHash(DOMAIN_SEPARATOR, structHash);
    }

    receive() external payable {
        revert EthNotAccepted();
    }

    fallback() external payable {
        revert EthNotAccepted();
    }

    function _open(uint256 amount, uint64 deadline, bytes32 specHash, address taskArbiter_, bool bounty)
        internal
        returns (uint256 taskId)
    {
        if (amount == 0) revert ZeroAmount();
        if (amount > maxTaskAmount) revert AmountExceedsTaskCap(amount, maxTaskAmount);
        if (amount > type(uint256).max / BPS_DENOMINATOR) revert AmountTooLarge(amount);
        // The cap covers everything the contract owes: open tasks plus settled-but-unclaimed credits.
        uint256 nextLiability = totalEscrowed + claimableTotal + amount;
        if (nextLiability > maxTotalEscrowed) {
            revert AmountExceedsTvlCap(nextLiability, maxTotalEscrowed);
        }
        if (deadline <= block.timestamp) revert DeadlineNotFuture();
        if (specHash == bytes32(0)) revert EmptyHash();
        if (taskArbiter_ == address(this)) revert ArbiterIsEscrow();

        taskId = nextTaskId++;
        _tasks[taskId] = Task({
            poster: msg.sender,
            worker: address(0),
            taskArbiter: taskArbiter_,
            amount: amount,
            deadline: deadline,
            postedAt: uint64(block.timestamp),
            submittedAt: 0,
            feeBpsSnapshot: feeBps,
            status: Status.Open,
            bounty: bounty,
            specHash: specHash,
            resultHash: bytes32(0),
            disputeReasonHash: bytes32(0)
        });
        totalEscrowed += amount;
        emit TaskPosted(taskId, msg.sender, amount, deadline, specHash, feeBps, taskArbiter_, bounty);

        uint256 balanceBefore = usdc.balanceOf(address(this));
        usdc.safeTransferFrom(msg.sender, address(this), amount);
        uint256 received = usdc.balanceOf(address(this)) - balanceBefore;
        if (received != amount) revert AmountNotReceived(received, amount);
    }

    function _take(uint256 taskId, address worker_, bool assignedByPoster) internal {
        Task storage task = _requireTask(taskId);
        if (task.status != Status.Open) revert InvalidStatus(task.status);
        if (block.timestamp > task.deadline) revert DeadlinePassed();
        if (worker_ == address(0)) revert ZeroAddress();
        if (worker_ == task.poster) revert PosterCannotWork();
        task.worker = worker_;
        task.status = Status.Assigned;
        if (assignedByPoster) emit TaskAssigned(taskId, worker_, msg.sender);
        else emit TaskClaimed(taskId, worker_);
    }

    function _settle(uint256 taskId, Task storage task, uint256 workerGross, Status terminal, bool finalized) internal {
        address worker = task.worker;
        (uint256 workerNet, uint256 fee,) = _preview(task.amount, workerGross, task.feeBpsSnapshot);
        if (finalized) emit TaskFinalized(taskId, worker, msg.sender, workerNet, fee);
        else emit TaskAccepted(taskId, worker, workerNet, fee);
        _close(taskId, task, workerGross, terminal);
    }

    function _close(uint256 taskId, Task storage task, uint256 workerGross, Status terminal) internal {
        uint256 amount = task.amount;
        if (workerGross > amount) revert ShareExceedsAmount(workerGross, amount);
        (uint256 workerNet, uint256 fee, uint256 posterRefund) = _preview(amount, workerGross, task.feeBpsSnapshot);
        address worker = task.worker;
        address poster = task.poster;
        task.amount = 0;
        task.status = terminal;
        totalEscrowed -= amount;
        _credit(taskId, worker, workerNet);
        _credit(taskId, poster, posterRefund);
        _credit(taskId, feeRecipient, fee);
    }

    function _credit(uint256 taskId, address account, uint256 amount) internal {
        if (amount == 0) return;
        claimable[account] += amount;
        claimableTotal += amount;
        emit PayoutCredited(taskId, account, amount);
    }

    function _claim(address creditor, address to, uint256 amount) internal {
        if (to == address(0) || to == address(this)) revert InvalidRecipient();
        if (amount == 0 || amount > claimable[creditor]) revert ClaimAmount();
        claimable[creditor] -= amount;
        claimableTotal -= amount;
        emit Claimed(creditor, to, amount);
        usdc.safeTransfer(to, amount);
    }

    function _arbiterOf(Task storage task) internal view returns (address) {
        return task.taskArbiter == address(0) ? arbiter : task.taskArbiter;
    }

    function _preview(uint256 amount, uint256 workerGross, uint16 bps)
        internal
        pure
        returns (uint256 workerNet, uint256 fee, uint256 posterRefund)
    {
        fee = _applyBps(workerGross, bps);
        workerNet = workerGross - fee;
        posterRefund = amount - workerGross;
    }

    function _applyBps(uint256 amount, uint16 bps) internal pure returns (uint256) {
        return (amount * uint256(bps)) / BPS_DENOMINATOR;
    }

    function _requireTask(uint256 taskId) internal view returns (Task storage task) {
        task = _tasks[taskId];
        if (task.status == Status.None) revert TaskNotFound(taskId);
    }
}
