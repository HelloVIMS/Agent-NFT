// SPDX-License-Identifier: AGPL-3.0-or-later
pragma solidity ^0.8.20;

import "forge-std/Script.sol";
import "../src/AgentX402Receiver.sol";
import {CollectionAccountDeployment} from "./CollectionAccountDeployment.sol";

contract UpgradeX402ImplOnlyScript is Script {
    function run() external {
        uint256 pk = vm.envUint("DEPLOYER_PRIVATE_KEY");
        address proxy = vm.envAddress("AGENT_X402_RECEIVER");
        require(block.chainid == 84532, "Base Sepolia only");
        require(proxy == 0xd180DC89270Df505F5d4B7B36e83318f330014A7, "unexpected receiver");
        AgentX402Receiver receiver = AgentX402Receiver(proxy);
        require(receiver.owner() == vm.addr(pk), "not receiver owner");
        bytes32 slot = bytes32(uint256(keccak256("eip1967.proxy.implementation")) - 1);
        address previous = address(uint160(uint256(vm.load(proxy, slot))));
        require(previous == vm.envAddress("EXPECTED_X402_IMPL"), "unexpected implementation");
        console.log("Previous x402 impl:", previous);
        vm.startBroadcast(pk);
        CollectionAccountDeployment.ensureDeployed();
        AgentX402Receiver newImpl = new AgentX402Receiver();
        receiver.upgradeToAndCall(address(newImpl), "");
        vm.stopBroadcast();
        require(address(uint160(uint256(vm.load(proxy, slot)))) == address(newImpl), "upgrade failed");
        console.log("New x402 impl:", address(newImpl));
    }
}
