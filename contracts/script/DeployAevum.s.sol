// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console} from "forge-std/Script.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {PaySureInvoice} from "../src/PaySureInvoice.sol";

/// @notice Deploy PaySureInvoice to Aevum Testnet (chain 44005) against the real tUSD8.
///         Usage (after the deployer keystore is funded by the faucet):
///           forge script script/DeployAevum.s.sol --rpc-url aevum --broadcast --legacy \
///             --account aevum-deployer
contract DeployAevum is Script {
    address internal constant TUSD8 = 0x456569838f1d43009A91ebA4263147Afd7233483;

    function run() external returns (PaySureInvoice paysure) {
        require(block.chainid == 44005, "Aevum testnet only");
        vm.startBroadcast();
        paysure = new PaySureInvoice(IERC20(TUSD8));
        vm.stopBroadcast();
        console.log("PaySureInvoice:", address(paysure));
        console.log("Token (tUSD8):", TUSD8);
    }
}
