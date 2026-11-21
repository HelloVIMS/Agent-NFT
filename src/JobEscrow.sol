// SPDX-License-Identifier: AGPL-3.0-or-later
pragma solidity ^0.8.20;

import "@openzeppelin/contracts/access/Ownable2Step.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import "@openzeppelin/contracts/utils/cryptography/SignatureChecker.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {VimsProvenance} from "./VimsProvenance.sol";

/**
 * @title  JobEscrow
 * @notice Holds the pay for a job one party (an agent's owner, usually)
 *         gives another through VIMS Match, so that neither has to trust
 *         the other: the payer cannot take the money back once work is
 *         under way, and the worker cannot take it without the payer's
 *         acceptance, the payer's silence, or an arbiter's ruling.
 *
 *         - The payer funds a job, naming the worker, the arbiter both
 *           agreed to, a delivery deadline and a review window. Nothing
 *           about the job can change afterwards.
 *         - The payer may release any part at any time (milestones).
 *         - The worker marks the job delivered, with the hash of what was
 *           delivered. From then the payer has the review window to
 *           release the rest or dispute; silence releases it to the worker.
 *         - If the deadline passes with nothing delivered, the payer takes
 *           the rest back. The worker may give the job up at any time
 *           before delivering, which returns the rest at once.
 *         - A dispute is settled by the arbiter's signed ruling: how much
 *           of what is left goes to the worker; the rest returns to the
 *           payer. The arbiter's fee, fixed at funding, comes off the top,
 *           and only when there is a dispute. An arbiter that does not rule
 *           within ARBITER_TIMEOUT is passed over: what is left is split
 *           evenly and no fee is paid.
 *
 *         The contract holds only the jobs' pay. The owner sets the
 *         treasury and the protocol fee (capped, taken from what workers
 *         are paid); it cannot touch a job. The arbiter can only divide a
 *         disputed job between its two parties.
 */
contract JobEscrow is VimsProvenance, Ownable2Step, ReentrancyGuard, EIP712 {
    using SafeERC20 for IERC20;

    function _vimsContractName() internal pure override returns (string memory) {
        return "JobEscrow";
    }

    uint16 public constant MAX_FEE_BPS = 1000;
    uint64 public constant MIN_REVIEW_WINDOW = 1 hours;
    uint64 public constant MAX_REVIEW_WINDOW = 30 days;
    uint64 public constant ARBITER_TIMEOUT = 30 days;

    bytes32 public constant RULING_TYPEHASH = keccak256("Ruling(bytes32 job,uint256 toWorker)");

    enum State { None, Funded, Delivered, Disputed, Closed }

    struct Job {
        address payer;
        address worker;
        address arbiter;
        uint256 remaining;    // still held
        uint256 arbiterFee;   // off the top of `remaining`, on a ruling only
        uint64 deadline;      // deliver by
        uint64 reviewWindow;  // seconds the payer has after delivery
        uint64 deliveredAt;
        uint64 disputedAt;
        State state;
        bytes32 delivery;     // hash of what was delivered
    }

    IERC20 public immutable token;
    address public treasury;
    uint16 public feeBps;

    mapping(bytes32 => Job) public jobs;

    event Funded(bytes32 indexed job, address indexed payer, address indexed worker, address arbiter, uint256 amount, uint256 arbiterFee, uint64 deadline, uint64 reviewWindow);
    event Released(bytes32 indexed job, uint256 toWorker, uint256 fee, uint256 remaining);
    event Delivered(bytes32 indexed job, bytes32 delivery, uint64 reviewUntil);
    event Refunded(bytes32 indexed job, uint256 toPayer);
    event Disputed(bytes32 indexed job);
    event Ruled(bytes32 indexed job, uint256 toWorker, uint256 toPayer, uint256 arbiterFee);
    event ArbiterTimedOut(bytes32 indexed job, uint256 toWorker, uint256 toPayer);
    event TreasuryUpdated(address treasury);
    event FeeUpdated(uint16 feeBps);

    error ZeroAddress();
    error ZeroAmount();
    error FeeTooHigh();
    error JobExists();
    error BadParties();
    error BadTerms();
    error NotPayer();
    error NotWorker();
    error WrongState();
    error TooMuch();
    error TooEarly();
    error TooLate();
    error BadSignature();

    constructor(IERC20 token_, address treasury_, uint16 feeBps_, address owner_)
        Ownable(owner_)
        EIP712("VIMS JobEscrow", "1")
    {
        if (address(token_) == address(0) || treasury_ == address(0)) revert ZeroAddress();
        if (feeBps_ > MAX_FEE_BPS) revert FeeTooHigh();
        token = token_;
        treasury = treasury_;
        feeBps = feeBps_;
    }

    // ─── the payer ──────────────────────────────────────────────────────

    /// @notice Lock `amount` for `job`. The id is the parties' own (the
    ///         Match id of their introduction); it can be funded once.
    function fund(bytes32 job, address worker, address arbiter, uint256 amount, uint256 arbiterFee, uint64 deadline, uint64 reviewWindow) external nonReentrant {
        if (jobs[job].state != State.None) revert JobExists();
        if (amount == 0) revert ZeroAmount();
        if (worker == address(0) || arbiter == address(0)) revert ZeroAddress();
        if (worker == msg.sender || arbiter == msg.sender || arbiter == worker) revert BadParties();
        if (deadline <= block.timestamp || reviewWindow < MIN_REVIEW_WINDOW || reviewWindow > MAX_REVIEW_WINDOW || arbiterFee > amount / 2) revert BadTerms();
        jobs[job] = Job({
            payer: msg.sender, worker: worker, arbiter: arbiter, remaining: amount, arbiterFee: arbiterFee,
            deadline: deadline, reviewWindow: reviewWindow, deliveredAt: 0, disputedAt: 0, state: State.Funded, delivery: bytes32(0)
        });
        token.safeTransferFrom(msg.sender, address(this), amount);
        emit Funded(job, msg.sender, worker, arbiter, amount, arbiterFee, deadline, reviewWindow);
    }

    /// @notice Pay the worker `amount` of what is held: a milestone, or the
    ///         whole of it on acceptance.
    function release(bytes32 job, uint256 amount) external nonReentrant {
        Job storage j = jobs[job];
        if (msg.sender != j.payer) revert NotPayer();
        if (j.state != State.Funded && j.state != State.Delivered) revert WrongState();
        if (amount == 0) revert ZeroAmount();
        if (amount > j.remaining) revert TooMuch();
        j.remaining -= amount;
        if (j.remaining == 0) j.state = State.Closed;
        // The arbiter's fee can never be more than half of what is left to argue over.
        else if (j.arbiterFee > j.remaining / 2) j.arbiterFee = j.remaining / 2;
        _payWorker(job, j.worker, amount, j.remaining);
    }

    /// @notice Take back what is left of a job whose deadline passed with
    ///         nothing delivered.
    function refund(bytes32 job) external nonReentrant {
        Job storage j = jobs[job];
        if (msg.sender != j.payer) revert NotPayer();
        if (j.state != State.Funded) revert WrongState();
        if (block.timestamp <= j.deadline) revert TooEarly();
        _refund(job, j);
    }

    /// @notice Contest a delivery, within the review window. The arbiter
    ///         named at funding decides.
    function dispute(bytes32 job) external {
        Job storage j = jobs[job];
        if (msg.sender != j.payer) revert NotPayer();
        if (j.state != State.Delivered) revert WrongState();
        if (block.timestamp > j.deliveredAt + j.reviewWindow) revert TooLate();
        j.state = State.Disputed;
        j.disputedAt = uint64(block.timestamp);
        emit Disputed(job);
    }

    // ─── the worker ─────────────────────────────────────────────────────

    /// @notice Say the work is done, with the hash of what was delivered.
    ///         Starts the payer's review window.
    function deliver(bytes32 job, bytes32 delivery) external {
        Job storage j = jobs[job];
        if (msg.sender != j.worker) revert NotWorker();
        if (j.state != State.Funded) revert WrongState();
        if (block.timestamp > j.deadline) revert TooLate();
        j.state = State.Delivered;
        j.deliveredAt = uint64(block.timestamp);
        j.delivery = delivery;
        emit Delivered(job, delivery, j.deliveredAt + j.reviewWindow);
    }

    /// @notice Give the job up before delivering: what is left returns to
    ///         the payer at once.
    function giveUp(bytes32 job) external nonReentrant {
        Job storage j = jobs[job];
        if (msg.sender != j.worker) revert NotWorker();
        if (j.state != State.Funded) revert WrongState();
        _refund(job, j);
    }

    /// @notice After the review window has passed in silence, what is left
    ///         is the worker's. Anyone may send it.
    function claim(bytes32 job) external nonReentrant {
        Job storage j = jobs[job];
        if (j.state != State.Delivered) revert WrongState();
        if (block.timestamp <= j.deliveredAt + j.reviewWindow) revert TooEarly();
        uint256 amount = j.remaining;
        j.remaining = 0;
        j.state = State.Closed;
        _payWorker(job, j.worker, amount, 0);
    }

    // ─── the arbiter ────────────────────────────────────────────────────

    /// @notice Settle a disputed job by the arbiter's signed ruling:
    ///         `toWorker` of what is left after the arbiter's fee goes to
    ///         the worker, the rest back to the payer. Anyone may submit it.
    function rule(bytes32 job, uint256 toWorker, bytes calldata signature) external nonReentrant {
        Job storage j = jobs[job];
        if (j.state != State.Disputed) revert WrongState();
        if (!SignatureChecker.isValidSignatureNow(j.arbiter, rulingDigest(job, toWorker), signature)) revert BadSignature();
        uint256 fee = j.arbiterFee;
        uint256 pot = j.remaining - fee;
        if (toWorker > pot) revert TooMuch();
        uint256 toPayer = pot - toWorker;
        j.remaining = 0;
        j.state = State.Closed;
        if (fee > 0) token.safeTransfer(j.arbiter, fee);
        if (toPayer > 0) token.safeTransfer(j.payer, toPayer);
        emit Ruled(job, toWorker, toPayer, fee);
        if (toWorker > 0) _payWorker(job, j.worker, toWorker, 0);
    }

    /// @notice An arbiter that has not ruled within ARBITER_TIMEOUT is
    ///         passed over: what is left is split evenly, and it is not paid.
    function arbiterTimeout(bytes32 job) external nonReentrant {
        Job storage j = jobs[job];
        if (j.state != State.Disputed) revert WrongState();
        if (block.timestamp <= j.disputedAt + ARBITER_TIMEOUT) revert TooEarly();
        uint256 toWorker = j.remaining / 2;
        uint256 toPayer = j.remaining - toWorker;
        j.remaining = 0;
        j.state = State.Closed;
        token.safeTransfer(j.payer, toPayer);
        emit ArbiterTimedOut(job, toWorker, toPayer);
        if (toWorker > 0) _payWorker(job, j.worker, toWorker, 0);
    }

    // ─── the owner ──────────────────────────────────────────────────────

    function setTreasury(address treasury_) external onlyOwner {
        if (treasury_ == address(0)) revert ZeroAddress();
        treasury = treasury_;
        emit TreasuryUpdated(treasury_);
    }

    function setFeeBps(uint16 feeBps_) external onlyOwner {
        if (feeBps_ > MAX_FEE_BPS) revert FeeTooHigh();
        feeBps = feeBps_;
        emit FeeUpdated(feeBps_);
    }

    // ─── views ──────────────────────────────────────────────────────────

    /// @notice What an arbiter signs to rule on `job`.
    function rulingDigest(bytes32 job, uint256 toWorker) public view returns (bytes32) {
        return _hashTypedDataV4(keccak256(abi.encode(RULING_TYPEHASH, job, toWorker)));
    }

    // ─── internals ──────────────────────────────────────────────────────

    function _payWorker(bytes32 job, address worker, uint256 amount, uint256 remaining) private {
        uint256 fee = amount * feeBps / 10_000;
        if (fee > 0) token.safeTransfer(treasury, fee);
        token.safeTransfer(worker, amount - fee);
        emit Released(job, amount - fee, fee, remaining);
    }

    function _refund(bytes32 job, Job storage j) private {
        uint256 amount = j.remaining;
        j.remaining = 0;
        j.state = State.Closed;
        token.safeTransfer(j.payer, amount);
        emit Refunded(job, amount);
    }
}
