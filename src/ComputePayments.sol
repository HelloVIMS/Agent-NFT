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
 * @title  ComputePayments
 * @notice Pays the machines that serve model layers in the VIMS compute
 *         swarm. Separate from agent services: payees are any addresses
 *         (a server's payout wallet), one answer pays several of them, and
 *         amounts are fractions of a cent per token, so nothing settles
 *         per token on-chain.
 *
 *         - A payer deposits the token once; the balance is shared by every
 *           server it uses.
 *         - As work is done the payer signs vouchers off-chain, one running
 *           total per server: "I owe `payee` `cumulative` in total for the
 *           work of server `channel`" (its identity key, so servers that
 *           share a payout wallet keep separate totals). Each new voucher
 *           replaces the last; a server stops serving a payer whose
 *           voucher falls behind, so neither side is ever out more than a
 *           few tokens of work.
 *         - A payee redeems its latest voucher whenever it likes, in one
 *           transaction for any number of sessions. The protocol fee
 *           (at most 5%) goes to the treasury, the rest to the payee.
 *         - A payer withdraws after announcing it and waiting WITHDRAW_DELAY,
 *           so servers can redeem vouchers already signed. Servers see a
 *           pending withdrawal on-chain and refuse new work meanwhile.
 *
 *         The contract holds only payers' deposits. Nobody but a voucher's
 *         signer can move a payer's balance to a payee, and nobody but the
 *         payer can withdraw it. The owner sets the treasury and the fee
 *         (capped); it can't touch balances.
 */
contract ComputePayments is VimsProvenance, Ownable2Step, ReentrancyGuard, EIP712 {
    using SafeERC20 for IERC20;

    function _vimsContractName() internal pure override returns (string memory) {
        return "ComputePayments";
    }

    uint16 public constant MAX_FEE_BPS = 2000;
    uint64 public constant WITHDRAW_DELAY = 1 days;

    bytes32 public constant VOUCHER_TYPEHASH = keccak256("Voucher(address payer,address payee,bytes32 channel,uint256 cumulative)");

    IERC20 public immutable token;
    address public treasury;
    uint16 public feeBps;

    struct Account {
        uint256 balance;
        uint256 withdrawAmount; // announced, still redeemable until withdrawn
        uint64 withdrawAt;      // 0: none pending
    }

    /// @notice A key a payer lets sign vouchers on its behalf, up to `cap`
    ///         in total and until `expires` — so an app can pay per request
    ///         without the payer's wallet signing each one, and without
    ///         anyone else holding the payer's funds.
    struct Delegation {
        uint256 cap;     // most the delegate's vouchers may ever move
        uint256 spent;   // moved so far
        uint64 expires;  // its vouchers are refused after this
    }

    mapping(address => Account) public accounts;
    /// @notice payer => delegate => what the delegate may spend.
    mapping(address => mapping(address => Delegation)) public delegations;
    /// @notice Total of payer's vouchers already redeemed, per payee and channel.
    mapping(address => mapping(address => mapping(bytes32 => uint256))) public redeemed;

    event Deposited(address indexed payer, uint256 amount, uint256 balance);
    event WithdrawRequested(address indexed payer, uint256 amount, uint64 availableAt);
    event WithdrawCancelled(address indexed payer);
    event Withdrawn(address indexed payer, uint256 amount, uint256 balance);
    event Redeemed(address indexed payer, address indexed payee, bytes32 indexed channel, uint256 cumulative, uint256 paid, uint256 fee);
    event DelegateSet(address indexed payer, address indexed delegate, uint256 cap, uint64 expires);
    event TreasuryUpdated(address treasury);
    event FeeUpdated(uint16 feeBps);

    error ZeroAddress();
    error ZeroAmount();
    error FeeTooHigh();
    error BadSignature();
    error NothingToRedeem();
    error InsufficientBalance();
    error NoWithdrawal();
    error WithdrawalNotReady();
    error DelegationReduced();
    error DelegationExpired();
    error DelegationExceeded();

    constructor(IERC20 token_, address treasury_, uint16 feeBps_, address owner_)
        Ownable(owner_)
        EIP712("VIMS ComputePayments", "1")
    {
        if (address(token_) == address(0) || treasury_ == address(0)) revert ZeroAddress();
        if (feeBps_ > MAX_FEE_BPS) revert FeeTooHigh();
        token = token_;
        treasury = treasury_;
        feeBps = feeBps_;
    }

    // ─── payers ─────────────────────────────────────────────────────────

    function deposit(uint256 amount) external nonReentrant {
        if (amount == 0) revert ZeroAmount();
        token.safeTransferFrom(msg.sender, address(this), amount);
        Account storage a = accounts[msg.sender];
        a.balance += amount;
        emit Deposited(msg.sender, amount, a.balance);
    }

    /// @notice Add to another payer's balance (a top-up from any wallet).
    function depositFor(address payer, uint256 amount) external nonReentrant {
        if (payer == address(0)) revert ZeroAddress();
        if (amount == 0) revert ZeroAmount();
        token.safeTransferFrom(msg.sender, address(this), amount);
        Account storage a = accounts[payer];
        a.balance += amount;
        emit Deposited(payer, amount, a.balance);
    }

    /// @notice Let `delegate` sign vouchers for msg.sender: at most `cap`
    ///         in total, until `expires`. Only ever raises: a cap or expiry
    ///         below the current one reverts (use revokeDelegate), so a
    ///         server holding the delegate's vouchers is never undercut.
    function setDelegate(address delegate, uint256 cap, uint64 expires) external {
        if (delegate == address(0) || delegate == msg.sender) revert ZeroAddress();
        Delegation storage d = delegations[msg.sender][delegate];
        // an expired delegation starts over; a live one only grows
        if (d.expires >= block.timestamp && (cap < d.cap || expires < d.expires)) revert DelegationReduced();
        if (cap < d.spent) revert DelegationReduced();
        d.cap = cap;
        d.expires = expires;
        emit DelegateSet(msg.sender, delegate, cap, expires);
    }

    /// @notice End a delegation. Like a withdrawal it takes WITHDRAW_DELAY,
    ///         so servers can redeem vouchers the delegate already signed.
    function revokeDelegate(address delegate) external {
        Delegation storage d = delegations[msg.sender][delegate];
        uint64 end = uint64(block.timestamp) + WITHDRAW_DELAY;
        if (d.expires > end) d.expires = end;
        emit DelegateSet(msg.sender, delegate, d.cap, d.expires);
    }

    /// @notice Announce a withdrawal of `amount`; it can be taken after
    ///         WITHDRAW_DELAY. A new request replaces (and restarts) the last.
    function requestWithdraw(uint256 amount) external {
        Account storage a = accounts[msg.sender];
        if (amount == 0) revert ZeroAmount();
        if (amount > a.balance) revert InsufficientBalance();
        a.withdrawAmount = amount;
        a.withdrawAt = uint64(block.timestamp) + WITHDRAW_DELAY;
        emit WithdrawRequested(msg.sender, amount, a.withdrawAt);
    }

    function cancelWithdraw() external {
        Account storage a = accounts[msg.sender];
        if (a.withdrawAt == 0) revert NoWithdrawal();
        a.withdrawAmount = 0;
        a.withdrawAt = 0;
        emit WithdrawCancelled(msg.sender);
    }

    /// @notice Take the announced withdrawal, less anything redeemed since.
    function withdraw() external nonReentrant {
        Account storage a = accounts[msg.sender];
        if (a.withdrawAt == 0) revert NoWithdrawal();
        if (block.timestamp < a.withdrawAt) revert WithdrawalNotReady();
        uint256 amount = a.withdrawAmount < a.balance ? a.withdrawAmount : a.balance;
        a.balance -= amount;
        a.withdrawAmount = 0;
        a.withdrawAt = 0;
        if (amount > 0) token.safeTransfer(msg.sender, amount);
        emit Withdrawn(msg.sender, amount, a.balance);
    }

    // ─── payees ─────────────────────────────────────────────────────────

    function voucherDigest(address payer, address payee, bytes32 channel, uint256 cumulative) public view returns (bytes32) {
        return _hashTypedDataV4(keccak256(abi.encode(VOUCHER_TYPEHASH, payer, payee, channel, cumulative)));
    }

    /// @notice Redeem payer's voucher to msg.sender. Pays the part of
    ///         `cumulative` not redeemed before. Reverts if the payer's
    ///         balance can't cover it: the voucher stays valid for later.
    function redeem(address payer, bytes32 channel, uint256 cumulative, bytes calldata signature) external nonReentrant returns (uint256 paid) {
        return _redeem(payer, msg.sender, channel, cumulative, signature);
    }

    struct Claim {
        address payer;
        bytes32 channel;
        uint256 cumulative;
        bytes signature;
    }

    /// @notice Redeem several payers' vouchers in one transaction.
    function redeemMany(Claim[] calldata claims) external nonReentrant returns (uint256 total) {
        for (uint256 i = 0; i < claims.length; i++) {
            total += _redeem(claims[i].payer, msg.sender, claims[i].channel, claims[i].cumulative, claims[i].signature);
        }
    }

    function _redeem(address payer, address payee, bytes32 channel, uint256 cumulative, bytes calldata signature) internal returns (uint256) {
        bytes32 digest = voucherDigest(payer, payee, channel, cumulative);
        // the payer's own signature, or one of its delegates'
        address delegate;
        if (!SignatureChecker.isValidSignatureNow(payer, digest, signature)) {
            (address signer, ECDSA.RecoverError err,) = ECDSA.tryRecover(digest, signature);
            if (err != ECDSA.RecoverError.NoError || signer == address(0) || delegations[payer][signer].expires == 0) revert BadSignature();
            delegate = signer;
        }
        uint256 done = redeemed[payer][payee][channel];
        if (cumulative <= done) revert NothingToRedeem();
        uint256 due = cumulative - done;
        if (delegate != address(0)) {
            Delegation storage d = delegations[payer][delegate];
            if (block.timestamp > d.expires) revert DelegationExpired();
            if (d.spent + due > d.cap) revert DelegationExceeded();
            d.spent += due;
        }
        Account storage a = accounts[payer];
        if (due > a.balance) revert InsufficientBalance();
        a.balance -= due;
        redeemed[payer][payee][channel] = cumulative;
        uint256 fee = (due * feeBps) / 10_000;
        if (fee > 0) token.safeTransfer(treasury, fee);
        token.safeTransfer(payee, due - fee);
        emit Redeemed(payer, payee, channel, cumulative, due - fee, fee);
        return due;
    }

    // ─── owner ──────────────────────────────────────────────────────────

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

    /// @notice What a payer can still be charged: its balance, and when a
    ///         withdrawal is pending, how much and from when.
    function accountOf(address payer) external view returns (uint256 balance, uint256 withdrawAmount, uint64 withdrawAt) {
        Account storage a = accounts[payer];
        return (a.balance, a.withdrawAmount, a.withdrawAt);
    }
}
