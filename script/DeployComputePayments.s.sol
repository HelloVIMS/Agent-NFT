// SPDX-License-Identifier: AGPL-3.0-or-later
pragma solidity ^0.8.20;

import "forge-std/Script.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "../src/ComputePayments.sol";

/**
 * Deploys ComputePayments: payments for the compute swarm's model layers,
 * separate from agent services. Fee 20% to the treasury.
 *
 *   DEPLOYER_PRIVATE_KEY, USDC, TREASURY
 */
contract DeployComputePayments is Script {
    function run() external returns (ComputePayments pay) {
        uint256 pk = vm.envUint("DEPLOYER_PRIVATE_KEY");
        IERC20 usdc = IERC20(vm.envAddress("USDC"));
        address treasury = vm.envAddress("TREASURY");
        vm.startBroadcast(pk);
        pay = new ComputePayments(usdc, treasury, 2000, vm.addr(pk));
        vm.stopBroadcast();
        require(address(pay.token()) == address(usdc) && pay.treasury() == treasury && pay.feeBps() == 2000, "config");
        console.log("ComputePayments:", address(pay));
    }
}
