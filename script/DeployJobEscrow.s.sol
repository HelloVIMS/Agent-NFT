// SPDX-License-Identifier: AGPL-3.0-or-later
pragma solidity ^0.8.20;

import "forge-std/Script.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "../src/JobEscrow.sol";

/**
 * Deploys JobEscrow: the pay for a job given through VIMS Match, held
 * between the payer, the worker and the arbiter they agreed to. Fee 2.5%
 * of what workers are paid, to the treasury.
 *
 *   DEPLOYER_PRIVATE_KEY, USDC, TREASURY
 */
contract DeployJobEscrow is Script {
    function run() external returns (JobEscrow esc) {
        uint256 pk = vm.envUint("DEPLOYER_PRIVATE_KEY");
        IERC20 usdc = IERC20(vm.envAddress("USDC"));
        address treasury = vm.envAddress("TREASURY");
        vm.startBroadcast(pk);
        esc = new JobEscrow(usdc, treasury, 250, vm.addr(pk));
        vm.stopBroadcast();
        require(address(esc.token()) == address(usdc) && esc.treasury() == treasury && esc.feeBps() == 250, "config");
        console.log("JobEscrow:", address(esc));
    }
}
