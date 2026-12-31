// SPDX-License-Identifier: AGPL-3.0-or-later
pragma solidity ^0.8.20;

import {AgentCollectionAccount} from "../src/AgentCollectionAccount.sol";
import {AgentCollectionAtomicLib} from "../src/AgentCollectionAtomicLib.sol";

library CollectionAccountDeployment {
    address internal constant DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
    bytes32 internal constant SALT = keccak256("VIMS.AgentCollectionAccount.v1");

    function ensureDeployed() internal {
        address target = AgentCollectionAtomicLib.TBA_IMPLEMENTATION;
        if (target.code.length != 0) return;
        bytes memory init = type(AgentCollectionAccount).creationCode;
        bytes32 hash = keccak256(abi.encodePacked(bytes1(0xff), DEPLOYER, SALT, keccak256(init)));
        require(address(uint160(uint256(hash))) == target, "unexpected collection account build");
        (bool ok,) = DEPLOYER.call(abi.encodePacked(SALT, init));
        require(ok && target.code.length != 0, "collection account deployment failed");
    }
}
