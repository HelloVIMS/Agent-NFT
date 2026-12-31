// SPDX-License-Identifier: AGPL-3.0-or-later
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {IERC6551RegistryMinLib} from "../src/AgentCollectionAtomicLib.sol";

abstract contract CollectionAccountFixture is Test {
    address constant REGISTRY_6551 = 0x000000006551c19487814612e58FE06813775758;
    address constant COLLECTION_ACCOUNT = 0x7630d42F6ae8a28252AE54De096bb92ae7817070;

    function _collectionAccount(address nft, uint256 id, bytes32 salt) internal returns (address account) {
        vm.etch(COLLECTION_ACCOUNT, hex"00");
        bytes memory runtime = abi.encodePacked(
            hex"363d3d373d3d3d363d73", COLLECTION_ACCOUNT, hex"5af43d82803e903d91602b57fd5bf3",
            abi.encode(salt, block.chainid, nft, id)
        );
        account = vm.computeCreate2Address(
            salt, keccak256(abi.encodePacked(hex"3d60ad80600a3d3981f3", runtime)), REGISTRY_6551
        );
        vm.etch(account, runtime);
        vm.mockCall(
            REGISTRY_6551,
            abi.encodeCall(IERC6551RegistryMinLib.account, (COLLECTION_ACCOUNT, salt, block.chainid, nft, id)),
            abi.encode(account)
        );
    }
}
