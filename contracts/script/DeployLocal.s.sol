// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console} from "forge-std/Script.sol";
import {PaySureInvoice} from "../src/PaySureInvoice.sol";
import {MockUSD8} from "../src/mocks/MockUSD8.sol";

/// @notice Local-only deploy: a MockUSD8 (stands in for tUSD8) plus PaySureInvoice.
///         Run against `anvil --hardfork shanghai`.
contract DeployLocal is Script {
    function run() external returns (MockUSD8 token, PaySureInvoice paysure) {
        vm.startBroadcast();
        token = new MockUSD8();
        paysure = new PaySureInvoice(token);
        vm.stopBroadcast();
        console.log("MockUSD8:", address(token));
        console.log("PaySureInvoice:", address(paysure));
    }
}
