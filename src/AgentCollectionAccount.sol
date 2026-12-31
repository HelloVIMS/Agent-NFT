// SPDX-License-Identifier: AGPL-3.0-or-later
pragma solidity ^0.8.20;

import {AgentAccount} from "./AgentAccount.sol";

/// @dev Unlike the identity registry, the canonical ERC-6551 registry
/// places a 32-byte salt after the 45-byte ERC-1167 proxy.
contract AgentCollectionAccount is AgentAccount {
    constructor() AgentAccount(0x0000000071727De22E5E9d8BAf0edAc6f37da032) {}

    function token() public view override returns (uint256 chainId, address tokenContract, uint256 tokenId) {
        return _readToken(45 + 32);
    }
}
