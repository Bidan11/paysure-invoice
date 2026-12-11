// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {PaySureInvoice} from "../src/PaySureInvoice.sol";
import {MockUSD8} from "../src/mocks/MockUSD8.sol";
import {Signing} from "./Signing.sol";

contract PaySureInvoiceTest is Test {
    MockUSD8 internal token;
    PaySureInvoice internal paysure;

    address internal merchant;
    uint256 internal payerPk;
    address internal payer;
    address internal stranger;
    address internal relayer;

    uint256 internal constant AMOUNT = 25_500000; // 25.5 tUSD8

    function setUp() public {
        token = new MockUSD8();
        paysure = new PaySureInvoice(token);
        merchant = makeAddr("merchant");
        (payer, payerPk) = makeAddrAndKey("payer");
        stranger = makeAddr("stranger");
        relayer = makeAddr("relayer");
        token.mint(payer, 1_000_000000);
        token.mint(stranger, 1_000_000000);
    }

    uint256 internal _saltNonce;

    function _create(address payer_, uint256 amount, uint64 dueDate) internal returns (bytes32 id) {
        _saltNonce++;
        vm.prank(merchant);
        id = paysure.createInvoice(
            keccak256(abi.encodePacked("salt", _saltNonce, payer_, amount, dueDate)),
            payer_,
            amount,
            dueDate,
            "test invoice"
        );
    }

    // ---------------------------------------------------------------
    // Payee book (Confirmation of Payee)
    // ---------------------------------------------------------------

    function testRegisterPayeeName() public {
        vm.prank(merchant);
        paysure.registerPayeeName("Alice Freelance");
        assertEq(paysure.addressOfName("Alice Freelance"), merchant);
        assertEq(paysure.payeeNameOf(merchant), "Alice Freelance");
    }

    function testNameTakenByAnotherReverts() public {
        vm.prank(merchant);
        paysure.registerPayeeName("Alice Freelance");
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(PaySureInvoice.NameTaken.selector, "Alice Freelance"));
        paysure.registerPayeeName("Alice Freelance");
    }

    function testRenameFreesOldName() public {
        vm.prank(merchant);
        paysure.registerPayeeName("Alice Freelance");
        vm.prank(merchant);
        paysure.registerPayeeName("Alice Studio");
        assertEq(paysure.addressOfName("Alice Freelance"), address(0));
        assertEq(paysure.addressOfName("Alice Studio"), merchant);
        // Someone else can now take the freed name.
        vm.prank(stranger);
        paysure.registerPayeeName("Alice Freelance");
        assertEq(paysure.addressOfName("Alice Freelance"), stranger);
    }

    function testEmptyNameReverts() public {
        vm.expectRevert(PaySureInvoice.EmptyName.selector);
        paysure.registerPayeeName("");
    }

    // ---------------------------------------------------------------
    // Invoice creation
    // ---------------------------------------------------------------

    function testCreateInvoiceStoresExactTerms() public {
        uint64 due = uint64(block.timestamp + 1 days);
        bytes32 id = _create(payer, AMOUNT, due);
        PaySureInvoice.Invoice memory inv = paysure.invoiceOf(id);
        assertEq(inv.merchant, merchant);
        assertEq(inv.payer, payer);
        assertEq(inv.amount, AMOUNT);
        assertEq(inv.dueDate, due);
        assertEq(uint8(inv.status), uint8(PaySureInvoice.Status.Open));
        assertTrue(paysure.isPayable(id));
    }

    function testSameSaltTwiceReverts() public {
        bytes32 salt = keccak256("one-shot");
        vm.prank(merchant);
        paysure.createInvoice(salt, address(0), AMOUNT, 0, "first");
        bytes32 expectedId = paysure.invoiceIdFor(merchant, salt);
        vm.prank(merchant);
        vm.expectRevert(abi.encodeWithSelector(PaySureInvoice.InvoiceExists.selector, expectedId));
        paysure.createInvoice(salt, address(0), AMOUNT, 0, "second");
    }

    function testSameSaltDifferentMerchantsGiveDifferentIds() public {
        bytes32 salt = keccak256("shared-salt");
        vm.prank(merchant);
        bytes32 a = paysure.createInvoice(salt, address(0), AMOUNT, 0, "a");
        vm.prank(stranger);
        bytes32 b = paysure.createInvoice(salt, address(0), AMOUNT, 0, "b");
        assertTrue(a != b);
    }

    function testZeroAmountReverts() public {
        vm.prank(merchant);
        vm.expectRevert(PaySureInvoice.ZeroAmount.selector);
        paysure.createInvoice(keccak256("z"), address(0), 0, 0, "free?");
    }

    function testPastDueDateReverts() public {
        vm.warp(1_000_000);
        vm.prank(merchant);
        vm.expectRevert(PaySureInvoice.DueDateInPast.selector);
        paysure.createInvoice(keccak256("late"), address(0), AMOUNT, uint64(block.timestamp - 1), "late");
    }

    // ---------------------------------------------------------------
    // Standard payment (approve + pay)
    // ---------------------------------------------------------------

    function testPayMovesExactAmount() public {
        bytes32 id = _create(address(0), AMOUNT, 0);
        uint256 merchantBefore = token.balanceOf(merchant);
        vm.startPrank(payer);
        token.approve(address(paysure), AMOUNT);
        paysure.pay(id);
        vm.stopPrank();
        assertEq(token.balanceOf(merchant), merchantBefore + AMOUNT);
        PaySureInvoice.Invoice memory inv = paysure.invoiceOf(id);
        assertEq(uint8(inv.status), uint8(PaySureInvoice.Status.Paid));
        assertEq(inv.paidBy, payer);
        assertFalse(paysure.isPayable(id));
        assertEq(paysure.spentOf(payer), AMOUNT);
    }

    function testPayOneUnitShortIsNotPossible() public {
        // The kit's Checkout hole: pay(orderId, 1) marks an order paid for 0.000001.
        // Here the amount comes from the invoice, so approving/paying less cannot work:
        // transferFrom pulls the full invoice amount and reverts if allowance is short.
        bytes32 id = _create(address(0), AMOUNT, 0);
        vm.startPrank(payer);
        token.approve(address(paysure), 1);
        vm.expectRevert();
        paysure.pay(id);
        vm.stopPrank();
        assertTrue(paysure.isPayable(id));
    }

    function testDoublePayReverts() public {
        bytes32 id = _create(address(0), AMOUNT, 0);
        vm.startPrank(payer);
        token.approve(address(paysure), AMOUNT * 2);
        paysure.pay(id);
        vm.expectRevert(abi.encodeWithSelector(PaySureInvoice.NotOpen.selector, id));
        paysure.pay(id);
        vm.stopPrank();
    }

    function testDesignatedPayerEnforced() public {
        bytes32 id = _create(payer, AMOUNT, 0);
        vm.startPrank(stranger);
        token.approve(address(paysure), AMOUNT);
        vm.expectRevert(abi.encodeWithSelector(PaySureInvoice.NotDesignatedPayer.selector, id, stranger));
        paysure.pay(id);
        vm.stopPrank();
    }

    function testExpiredInvoiceRejectsPayment() public {
        uint64 due = uint64(block.timestamp + 1 hours);
        bytes32 id = _create(address(0), AMOUNT, due);
        vm.warp(due + 1);
        assertFalse(paysure.isPayable(id));
        vm.startPrank(payer);
        token.approve(address(paysure), AMOUNT);
        vm.expectRevert(abi.encodeWithSelector(PaySureInvoice.InvoiceExpired.selector, id));
        paysure.pay(id);
        vm.stopPrank();
    }

    function testPayUnknownInvoiceReverts() public {
        bytes32 id = keccak256("nope");
        vm.expectRevert(abi.encodeWithSelector(PaySureInvoice.InvoiceNotFound.selector, id));
        paysure.pay(id);
    }

    // ---------------------------------------------------------------
    // Cancel / revoke
    // ---------------------------------------------------------------

    function testMerchantCanCancelAndThenPayReverts() public {
        bytes32 id = _create(address(0), AMOUNT, 0);
        vm.prank(merchant);
        paysure.cancelInvoice(id);
        assertFalse(paysure.isPayable(id));
        vm.startPrank(payer);
        token.approve(address(paysure), AMOUNT);
        vm.expectRevert(abi.encodeWithSelector(PaySureInvoice.NotOpen.selector, id));
        paysure.pay(id);
        vm.stopPrank();
    }

    function testOnlyMerchantCanCancel() public {
        bytes32 id = _create(address(0), AMOUNT, 0);
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(PaySureInvoice.NotMerchant.selector, id));
        paysure.cancelInvoice(id);
    }

    function testCannotCancelPaidInvoice() public {
        bytes32 id = _create(address(0), AMOUNT, 0);
        vm.startPrank(payer);
        token.approve(address(paysure), AMOUNT);
        paysure.pay(id);
        vm.stopPrank();
        vm.prank(merchant);
        vm.expectRevert(abi.encodeWithSelector(PaySureInvoice.NotOpen.selector, id));
        paysure.cancelInvoice(id);
    }

    // ---------------------------------------------------------------
    // Gasless payment (EIP-3009 via relayer)
    // ---------------------------------------------------------------

    function _signFor(bytes32 id, uint256 value) internal view returns (uint8 v, bytes32 r, bytes32 s) {
        Signing.Auth memory a = Signing.Auth({
            from: payer,
            to: address(paysure),
            value: value,
            validAfter: 0,
            validBefore: block.timestamp + 1 hours,
            nonce: paysure.authorizationNonce(id)
        });
        return Signing.signReceive(vm, payerPk, token.DOMAIN_SEPARATOR(), a);
    }

    function testGaslessPayByRelayer() public {
        bytes32 id = _create(address(0), AMOUNT, 0);
        (uint8 v, bytes32 r, bytes32 s) = _signFor(id, AMOUNT);
        uint256 merchantBefore = token.balanceOf(merchant);
        vm.prank(relayer);
        paysure.payWithAuthorization(id, payer, 0, block.timestamp + 1 hours, v, r, s);
        assertEq(token.balanceOf(merchant), merchantBefore + AMOUNT);
        assertEq(paysure.invoiceOf(id).paidBy, payer);
        assertEq(paysure.spentOf(payer), AMOUNT);
    }

    function testGaslessSignatureOverWrongAmountFails() public {
        bytes32 id = _create(address(0), AMOUNT, 0);
        // Payer signed for 1 unit instead of the invoice amount. The contract passes the
        // stored amount to the token, so the signature does not verify and nothing moves.
        (uint8 v, bytes32 r, bytes32 s) = _signFor(id, 1);
        vm.prank(relayer);
        vm.expectRevert(MockUSD8.InvalidSignature.selector);
        paysure.payWithAuthorization(id, payer, 0, block.timestamp + 1 hours, v, r, s);
        assertTrue(paysure.isPayable(id));
    }

    function testGaslessReplayReverts() public {
        bytes32 id = _create(address(0), AMOUNT, 0);
        (uint8 v, bytes32 r, bytes32 s) = _signFor(id, AMOUNT);
        vm.prank(relayer);
        paysure.payWithAuthorization(id, payer, 0, block.timestamp + 1 hours, v, r, s);
        vm.prank(relayer);
        vm.expectRevert(abi.encodeWithSelector(PaySureInvoice.NotOpen.selector, id));
        paysure.payWithAuthorization(id, payer, 0, block.timestamp + 1 hours, v, r, s);
    }

    function testGaslessDesignatedPayerEnforced() public {
        bytes32 id = _create(stranger, AMOUNT, 0);
        (uint8 v, bytes32 r, bytes32 s) = _signFor(id, AMOUNT);
        vm.prank(relayer);
        vm.expectRevert(abi.encodeWithSelector(PaySureInvoice.NotDesignatedPayer.selector, id, payer));
        paysure.payWithAuthorization(id, payer, 0, block.timestamp + 1 hours, v, r, s);
    }

    // ---------------------------------------------------------------
    // Spending cap (agent / session-key safety rail)
    // ---------------------------------------------------------------

    function testCapBlocksOverSpend() public {
        bytes32 id = _create(address(0), AMOUNT, 0);
        vm.prank(payer);
        paysure.setSpendingCap(AMOUNT - 1);
        vm.startPrank(payer);
        token.approve(address(paysure), AMOUNT);
        vm.expectRevert(
            abi.encodeWithSelector(PaySureInvoice.CapExceeded.selector, payer, AMOUNT - 1, AMOUNT)
        );
        paysure.pay(id);
        vm.stopPrank();
    }

    function testCapIsCumulativeAcrossInvoices() public {
        bytes32 a = _create(address(0), AMOUNT, 0);
        bytes32 b = _create(address(0), AMOUNT, 0);
        vm.startPrank(payer);
        paysure.setSpendingCap(AMOUNT + 1); // enough for one invoice, not two
        token.approve(address(paysure), AMOUNT * 2);
        paysure.pay(a);
        vm.expectRevert();
        paysure.pay(b);
        vm.stopPrank();
        assertEq(paysure.spentOf(payer), AMOUNT);
    }

    function testCapAppliesToGaslessToo() public {
        bytes32 id = _create(address(0), AMOUNT, 0);
        vm.prank(payer);
        paysure.setSpendingCap(AMOUNT - 1);
        (uint8 v, bytes32 r, bytes32 s) = _signFor(id, AMOUNT);
        vm.prank(relayer);
        vm.expectRevert(
            abi.encodeWithSelector(PaySureInvoice.CapExceeded.selector, payer, AMOUNT - 1, AMOUNT)
        );
        paysure.payWithAuthorization(id, payer, 0, block.timestamp + 1 hours, v, r, s);
    }
}
