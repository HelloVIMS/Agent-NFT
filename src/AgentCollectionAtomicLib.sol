// SPDX-License-Identifier: AGPL-3.0-or-later
pragma solidity ^0.8.20;

interface IERC6551RegistryMinLib {
    function account(
        address implementation, bytes32 salt, uint256 chainId, address tokenContract, uint256 tokenId
    ) external view returns (address);

    function createAccount(
        address implementation,
        bytes32 salt,
        uint256 chainId,
        address tokenContract,
        uint256 tokenId
    ) external returns (address);
}

interface IX402ServiceRegistrarMinLib {
    function registerServiceForNFT(
        address nftContract,
        uint256 tokenId,
        bytes32 serviceId,
        address token,
        uint256 price
    ) external;
}

/**
 * @title  AgentCollectionAtomicLib
 * @notice External library used via DELEGATECALL from {AgentCollectionImpl}
 *         to keep the ERC-6551 + x402 dispatcher selectors out of the impl
 *         bytecode (EIP-170 ceiling). Logic is identical to inlining; the
 *         only reason it lives here is bytecode budget.
 *
 * @dev    Because this is a Solidity *external* library, calls are
 *         delegatecalled by the linker. `address(this)` and `msg.sender`
 *         observed inside these functions are the impl's, which is critical
 *         for the receiver's `trustedRegistrarFor[collection]` check.
 */
library AgentCollectionAtomicLib {
    /// @dev Canonical ERC-6551 registry (same address on every chain).
    address internal constant ERC6551_REGISTRY   = 0x000000006551c19487814612e58FE06813775758;
    /// @dev AgentCollectionAccount, pinned by the release CREATE2 deployment.
    address internal constant TBA_IMPLEMENTATION = 0x7630d42F6ae8a28252AE54De096bb92ae7817070;
    /// @dev {AgentX402Receiver} proxy (Base Sepolia).
    address internal constant X402_RECEIVER      = 0xd180DC89270Df505F5d4B7B36e83318f330014A7;

    function verifiedAccount(uint256 agentId, address candidate) external view returns (address) {
        return resolveAccount(address(this), agentId, candidate);
    }

    /// @dev Canonical ERC-6551 runtime: 45-byte proxy followed by
    /// abi.encode(salt, chainId, tokenContract, tokenId). Read only the salt
    /// from the candidate; the trusted registry resolves all other inputs.
    function resolveAccount(address nft, uint256 agentId, address candidate) internal view returns (address) {
        if (candidate.code.length != 173 || TBA_IMPLEMENTATION.code.length == 0) return address(0);
        bytes32 salt;
        assembly ("memory-safe") {
            extcodecopy(candidate, 0, 45, 32)
            salt := mload(0)
        }
        address expected = IERC6551RegistryMinLib(ERC6551_REGISTRY).account(
            TBA_IMPLEMENTATION, salt, block.chainid, nft, agentId
        );
        return candidate == expected ? candidate : address(0);
    }

    /// @notice Deploy (or resolve) the ERC-6551 token-bound account for
    ///         `agentId` and, if `servicePrice > 0`, register a priced x402
    ///         service for it on the receiver. Storage writes back to the
    ///         collection (`agents[id].tbaAddress`) are handled by the caller
    ///         so this function stays storage-layout-free.
    /// @return tba The deployed (or pre-existing) token-bound account.
    function deployTBAAndRegisterService(
        uint256 agentId,
        bytes32 tbaSalt,
        bytes32 serviceId,
        address paymentToken,
        uint256 servicePrice
    ) external returns (address tba) {
        require(TBA_IMPLEMENTATION.code.length != 0, "collection account not deployed");
        tba = IERC6551RegistryMinLib(ERC6551_REGISTRY).createAccount(
            TBA_IMPLEMENTATION,
            tbaSalt,
            block.chainid,
            address(this),
            agentId
        );

        if (servicePrice > 0) {
            IX402ServiceRegistrarMinLib(X402_RECEIVER).registerServiceForNFT(
                address(this),
                agentId,
                serviceId,
                paymentToken,
                servicePrice
            );
        }
    }
}
