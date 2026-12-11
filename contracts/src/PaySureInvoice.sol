// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

/// @notice EIP-3009 (USDC-style) signed transfers. tUSD8 on Aevum implements this.
interface IERC3009 {
    function receiveWithAuthorization(
        address from,
        address to,
        uint256 value,
        uint256 validAfter,
        uint256 validBefore,
        bytes32 nonce,
        uint8 v,
        bytes32 r,
        bytes32 s
    ) external;
}

/// @title PaySureInvoice
/// @notice On-chain invoices for tUSD8 on Aevum Testnet. An invoice fixes its payee and its
///         EXACT amount at creation time; payment always moves exactly that amount, in full,
///         exactly once. This closes the hole in a plain checkout contract, where anyone can
///         "pay" any order with any amount (even 1 unit) and mark it paid.
/// @dev Two ways to pay an invoice:
///      1. `pay`: the payer approves this contract, then calls `pay` (two transactions, payer pays gas).
///      2. `payWithAuthorization`: the payer signs an EIP-3009 message off-chain and anyone
///         (a relayer, the merchant, a script) submits it. The payer needs no native gas.
///         The amount is read from the invoice itself, never from the caller, and the signed
///         nonce must be `authorizationNonce(invoiceId)`, binding the signature to one invoice.
///      Confirmation of Payee: merchants register a display name in the built-in payee book,
///      so a payer can check "this name belongs to this address" on-chain before paying.
///      Safety controls: invoices expire at their due date, the merchant can cancel an unpaid
///      invoice, and a payer can set a lifetime spending cap that both payment paths enforce
///      (a guard for agent wallets and session keys against runaway spending).
contract PaySureInvoice {
    using SafeERC20 for IERC20;

    enum Status {
        Open,
        Paid,
        Cancelled
    }

    struct Invoice {
        address merchant; // payee; receives the payment
        address payer; // designated payer; address(0) = anyone may pay
        uint256 amount; // exact amount, in the token's smallest unit
        uint64 dueDate; // payment deadline; 0 = no deadline
        uint64 createdAt;
        Status status;
        address paidBy; // who actually paid (zero until paid)
        uint64 paidAt; // when it was paid (0 until paid)
    }

    IERC20 public immutable token;

    mapping(bytes32 invoiceId => Invoice) private _invoices;

    // Confirmation-of-Payee book: display name <-> address, both directions.
    mapping(bytes32 nameKey => address) private _addressOfName;
    mapping(address account => bytes32) private _nameKeyOf;
    mapping(address account => string) private _nameOf;

    // Payer-side safety rail: lifetime spend cap per payer (0 = no cap) and what they spent.
    mapping(address payer => uint256) public spendingCapOf;
    mapping(address payer => uint256) public spentOf;

    event PayeeRegistered(address indexed account, string name);
    event InvoiceCreated(
        bytes32 indexed invoiceId,
        address indexed merchant,
        address indexed payer,
        uint256 amount,
        uint64 dueDate,
        string memo
    );
    event Paid(bytes32 indexed invoiceId, address indexed payer, address indexed merchant, uint256 amount);
    event InvoiceCancelled(bytes32 indexed invoiceId, address indexed merchant);
    event SpendingCapSet(address indexed payer, uint256 cap);

    error ZeroAddress();
    error ZeroAmount();
    error EmptyName();
    error NameTaken(string name);
    error InvoiceExists(bytes32 invoiceId);
    error InvoiceNotFound(bytes32 invoiceId);
    error NotOpen(bytes32 invoiceId);
    error InvoiceExpired(bytes32 invoiceId);
    error NotDesignatedPayer(bytes32 invoiceId, address payer);
    error NotMerchant(bytes32 invoiceId);
    error CapExceeded(address payer, uint256 cap, uint256 wouldSpend);
    error DueDateInPast();

    constructor(IERC20 token_) {
        if (address(token_) == address(0)) revert ZeroAddress();
        token = token_;
    }

    // ------------------------------------------------------------------
    // Confirmation of Payee: the payee book
    // ------------------------------------------------------------------

    /// @notice Register (or change) the display name for your address. One name per address;
    ///         a name belongs to whoever registered it first. Changing your name frees the old one.
    function registerPayeeName(string calldata name) external {
        bytes32 key = _nameKey(name);
        if (key == bytes32(0)) revert EmptyName();
        address owner = _addressOfName[key];
        if (owner != address(0) && owner != msg.sender) revert NameTaken(name);
        bytes32 oldKey = _nameKeyOf[msg.sender];
        if (oldKey != bytes32(0) && oldKey != key) delete _addressOfName[oldKey];
        _addressOfName[key] = msg.sender;
        _nameKeyOf[msg.sender] = key;
        _nameOf[msg.sender] = name;
        emit PayeeRegistered(msg.sender, name);
    }

    /// @notice The address a display name belongs to (zero address if the name is unregistered).
    function addressOfName(string calldata name) external view returns (address) {
        return _addressOfName[_nameKey(name)];
    }

    /// @notice The display name registered for an address ("" if none).
    function payeeNameOf(address account) external view returns (string memory) {
        return _nameOf[account];
    }

    // ------------------------------------------------------------------
    // Invoices
    // ------------------------------------------------------------------

    /// @notice Create an invoice. You are the payee. The id is derived from a caller-chosen
    ///         `salt`, so ids are unguessable until the merchant shares the invoice link.
    /// @param salt Random value chosen by the merchant; reuse with the same merchant reverts.
    /// @param payer Who may pay; address(0) lets anyone pay.
    /// @param amount Exact amount to be paid, in the token's smallest unit (tUSD8: 6 decimals).
    /// @param dueDate Payment deadline (unix seconds); 0 means no deadline.
    /// @param memo Human-readable reference (what the invoice is for). Emitted in the event only.
    function createInvoice(bytes32 salt, address payer, uint256 amount, uint64 dueDate, string calldata memo)
        external
        returns (bytes32 invoiceId)
    {
        if (amount == 0) revert ZeroAmount();
        if (dueDate != 0 && dueDate <= block.timestamp) revert DueDateInPast();
        invoiceId = invoiceIdFor(msg.sender, salt);
        if (_invoices[invoiceId].createdAt != 0) revert InvoiceExists(invoiceId);
        _invoices[invoiceId] = Invoice({
            merchant: msg.sender,
            payer: payer,
            amount: amount,
            dueDate: dueDate,
            createdAt: uint64(block.timestamp),
            status: Status.Open,
            paidBy: address(0),
            paidAt: 0
        });
        emit InvoiceCreated(invoiceId, msg.sender, payer, amount, dueDate, memo);
    }

    /// @notice The invoice id a merchant + salt pair produces. Lets the merchant (and anyone
    ///         they share the salt with) find the invoice without scanning events.
    function invoiceIdFor(address merchant, bytes32 salt) public view returns (bytes32) {
        return keccak256(abi.encode(address(this), merchant, salt));
    }

    /// @notice Pay an open invoice from your approved balance. Moves exactly the invoice amount.
    function pay(bytes32 invoiceId) external {
        Invoice storage inv = _openInvoice(invoiceId, msg.sender);
        _recordPayment(invoiceId, inv, msg.sender);
        token.safeTransferFrom(msg.sender, inv.merchant, inv.amount);
    }

    /// @notice Pay an open invoice with an EIP-3009 `ReceiveWithAuthorization` signed by `from`.
    /// @dev The signed amount must equal the invoice amount (read from storage here, so a
    ///      signature over any other amount fails the token's signature check), and the signed
    ///      nonce must be `authorizationNonce(invoiceId)`. `to` in the signed message must be
    ///      this contract; the funds are forwarded to the merchant in the same call.
    function payWithAuthorization(
        bytes32 invoiceId,
        address from,
        uint256 validAfter,
        uint256 validBefore,
        uint8 v,
        bytes32 r,
        bytes32 s
    ) external {
        Invoice storage inv = _openInvoice(invoiceId, from);
        uint256 amount = inv.amount;
        address merchant = inv.merchant;
        _recordPayment(invoiceId, inv, from);
        _collectViaAuthorization(invoiceId, from, amount, validAfter, validBefore, v, r, s);
        token.safeTransfer(merchant, amount);
    }

    /// @dev Pulls `amount` from `from` into this contract using the payer's EIP-3009 signature.
    function _collectViaAuthorization(
        bytes32 invoiceId,
        address from,
        uint256 amount,
        uint256 validAfter,
        uint256 validBefore,
        uint8 v,
        bytes32 r,
        bytes32 s
    ) private {
        bytes32 nonce = authorizationNonce(invoiceId);
        IERC3009(address(token)).receiveWithAuthorization(from, address(this), amount, validAfter, validBefore, nonce, v, r, s);
    }

    /// @notice Cancel an unpaid invoice. Only the merchant who created it, only while open.
    function cancelInvoice(bytes32 invoiceId) external {
        Invoice storage inv = _invoices[invoiceId];
        if (inv.createdAt == 0) revert InvoiceNotFound(invoiceId);
        if (inv.merchant != msg.sender) revert NotMerchant(invoiceId);
        if (inv.status != Status.Open) revert NotOpen(invoiceId);
        inv.status = Status.Cancelled;
        emit InvoiceCancelled(invoiceId, msg.sender);
    }

    /// @notice The EIP-3009 nonce a payer must sign to pay `invoiceId` through this contract.
    function authorizationNonce(bytes32 invoiceId) public view returns (bytes32) {
        return keccak256(abi.encode(address(this), invoiceId));
    }

    function invoiceOf(bytes32 invoiceId) external view returns (Invoice memory) {
        return _invoices[invoiceId];
    }

    /// @notice True while the invoice can still be paid (open and not past its due date).
    function isPayable(bytes32 invoiceId) external view returns (bool) {
        Invoice storage inv = _invoices[invoiceId];
        return inv.createdAt != 0 && inv.status == Status.Open && !_expired(inv);
    }

    // ------------------------------------------------------------------
    // Payer safety rail: lifetime spending cap
    // ------------------------------------------------------------------

    /// @notice Set your lifetime spending cap across all invoices paid through this contract
    ///         (0 removes the cap). Enforced in both payment paths before any funds move.
    function setSpendingCap(uint256 cap) external {
        spendingCapOf[msg.sender] = cap;
        emit SpendingCapSet(msg.sender, cap);
    }

    // ------------------------------------------------------------------
    // Internals
    // ------------------------------------------------------------------

    function _nameKey(string calldata name) private pure returns (bytes32) {
        if (bytes(name).length == 0) return bytes32(0);
        return keccak256(bytes(name));
    }

    function _expired(Invoice storage inv) private view returns (bool) {
        return inv.dueDate != 0 && block.timestamp > inv.dueDate;
    }

    /// @dev Loads an invoice and checks it can be paid by `payer` right now.
    function _openInvoice(bytes32 invoiceId, address payer) private view returns (Invoice storage inv) {
        inv = _invoices[invoiceId];
        if (inv.createdAt == 0) revert InvoiceNotFound(invoiceId);
        if (inv.status != Status.Open) revert NotOpen(invoiceId);
        if (_expired(inv)) revert InvoiceExpired(invoiceId);
        if (inv.payer != address(0) && inv.payer != payer) revert NotDesignatedPayer(invoiceId, payer);
    }

    /// @dev Marks the invoice paid and charges the payment against the payer's cap.
    ///      Runs before any token movement, in both payment paths.
    function _recordPayment(bytes32 invoiceId, Invoice storage inv, address payer) private {
        uint256 cap = spendingCapOf[payer];
        if (cap != 0 && spentOf[payer] + inv.amount > cap) {
            revert CapExceeded(payer, cap, spentOf[payer] + inv.amount);
        }
        spentOf[payer] += inv.amount;
        inv.status = Status.Paid;
        inv.paidBy = payer;
        inv.paidAt = uint64(block.timestamp);
        emit Paid(invoiceId, payer, inv.merchant, inv.amount);
    }
}
