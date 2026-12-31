// SPDX-License-Identifier: AGPL-3.0-or-later
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {AgentX402Receiver} from "../src/AgentX402Receiver.sol";
import {AgentServiceStream} from "../src/AgentServiceStream.sol";
import {AgentCollectionFactory} from "../src/AgentCollectionFactory.sol";
import {AgentCollectionImpl} from "../src/AgentCollectionImpl.sol";
import {IERC6551RegistryMinLib, AgentCollectionAtomicLib} from "../src/AgentCollectionAtomicLib.sol";
import {CollectionAccountDeployment} from "../script/CollectionAccountDeployment.sol";
import {AgentCollectionAccount} from "../src/AgentCollectionAccount.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

interface ICollectionAccountOwner { function owner() external view returns (address); }

interface IUSDCStream { function balanceOf(address) external view returns (uint256); }
interface IIdentityStream { function getAgent(uint256) external view returns (string memory, address, uint256, bool, address, address); }

/**
 * The stream rollout against live Base Sepolia, with real USDC:
 *   BASE_SEPOLIA_RPC=https://sepolia.base.org forge test --match-contract ServiceStreamFork -vv
 * - the receiver upgrade keeps immediate payments exactly as quoted;
 * - a streamed service of a collection agent vests, pays out through the
 *   split, and a guardian's signed cancel refunds the buyer the rest.
 */
contract ServiceStreamFork is Test {
    enum MintPath { Owner, ManualAccount, FullStack }

    AgentX402Receiver constant RECV = AgentX402Receiver(0xd180DC89270Df505F5d4B7B36e83318f330014A7);
    AgentCollectionFactory constant FACTORY = AgentCollectionFactory(0x0c8b852aA1392076F93E92ed2a19E4ba1cEF0A8a);
    address constant IDENTITY = 0xfE1ef66Ba95891d3cDf6FB83FE1444Bc3bB9FEeF;
    address constant USDC = 0x036CbD53842c5426634e7929541eC2318f3dCF7e;
    uint256 constant BUYER_PK = uint256(keccak256("stream-fork-buyer"));

    function test_collectionAccountFollowsOwnerOnSepolia() public {
        string memory rpc = vm.envOr("BASE_SEPOLIA_RPC", string(""));
        vm.skip(bytes(rpc).length == 0);
        vm.createSelectFork(rpc);
        assertEq(block.chainid, 84532);
        CollectionAccountDeployment.ensureDeployed();
        address creator = makeAddr("creator");
        address buyer = makeAddr("buyer");
        vm.startPrank(creator);
        (, address col) = FACTORY.createCollection("Test", "TEST", 5, 500, 500, "");
        uint256 id = AgentCollectionImpl(col).mintAgentWithSVG("Test", "<svg/>", "");
        address account = IERC6551RegistryMinLib(AgentCollectionAtomicLib.ERC6551_REGISTRY).createAccount(
            AgentCollectionAtomicLib.TBA_IMPLEMENTATION, keccak256("account"), block.chainid, col, id
        );
        assertEq(AgentCollectionAtomicLib.resolveAccount(col, id, account), account);
        assertEq(ICollectionAccountOwner(account).owner(), creator);
        AgentCollectionImpl(col).transferFrom(creator, buyer, id);
        vm.stopPrank();
        assertEq(ICollectionAccountOwner(account).owner(), buyer);
    }

    // Exercise the published proxy unchanged except in explicit upgrade rehearsals.
    function test_deployedCollectionSettlementAndWithdrawal() public {
        _settleAfterSale(MintPath.ManualAccount);
    }

    function test_deployedOwnerSettlementAfterSale() public {
        _settleAfterSale(MintPath.Owner);
    }

    function test_receiverUpgradeAtomicMintAndPostSaleSettlement() public {
        _settleAfterSale(MintPath.FullStack);
    }

    function _upgradeReceiver() private {
        AgentX402Receiver next = new AgentX402Receiver();
        vm.prank(RECV.owner());
        RECV.upgradeToAndCall(address(next), "");
    }

    function test_receiverUpgradeFirstServiceOnCurrentFactory() public {
        string memory rpc = vm.envOr("BASE_SEPOLIA_RPC", string(""));
        vm.skip(bytes(rpc).length == 0);
        vm.createSelectFork(rpc);
        assertEq(block.chainid, 84532);
        _upgradeReceiver();
        address creator = makeAddr("first-service-creator");
        vm.startPrank(creator);
        bytes32 sid = keccak256("first-service");
        (, address atomic) = FACTORY.createCollection("Atomic", "ATM", 5, 500, 500, "");
        (uint256 first,) = AgentCollectionImpl(atomic).mintAgentWithFullStack(
            "Atomic", "ipfs://agent", keccak256("first"), sid, USDC, 1_000_000
        );
        assertTrue(RECV.getServiceForNFT(atomic, first, sid).active);
        assertEq(address(RECV.nftAdapters(atomic)), atomic);

        (, address col) = FACTORY.createCollection("First", "ONE", 5, 500, 500, "");
        uint256 id = AgentCollectionImpl(col).mintAgentWithSVG("First", "<svg/>", "");
        // Stay within the Go client's 220k transaction limit including calldata.
        RECV.registerServiceForNFT{gas: 190_000}(col, id, sid, USDC, 1_000_000);
        assertEq(RECV.getServiceForNFT(col, id, sid).price, 1_000_000);
        assertEq(RECV.trustedRegistrarFor(col), col);
        vm.stopPrank();
    }

    function _settleAfterSale(MintPath path) private {
        string memory rpc = vm.envOr("BASE_SEPOLIA_RPC", string(""));
        vm.skip(bytes(rpc).length == 0);
        vm.createSelectFork(rpc);
        assertEq(block.chainid, 84532);
        assertGt(AgentCollectionAtomicLib.TBA_IMPLEMENTATION.code.length, 0);
        address creator = makeAddr("collection-creator");
        address holder = makeAddr("new-holder");
        address payer = vm.addr(BUYER_PK);
        bytes32 sid = keccak256("post-sale");
        IERC20 token = IERC20(USDC);
        uint256 price = 1_000_013;
        if (path == MintPath.FullStack) _upgradeReceiver();
        // Existing factory is immutable. Rehearse the next collection
        // implementation separately against the deployed receiver.
        AgentCollectionFactory factory = path == MintPath.FullStack
            ? new AgentCollectionFactory(address(new AgentCollectionImpl()), RECV.treasury())
            : FACTORY;
        vm.startPrank(creator);
        (, address col) = factory.createCollection("Payment", "PAY", 5, 500, 500, "");
        AgentCollectionImpl collection = AgentCollectionImpl(col);
        uint256 id;
        address recipient = holder;
        if (path == MintPath.FullStack) {
            vm.expectRevert(AgentX402Receiver.TokenNotAllowed.selector);
            collection.mintAgentWithFullStack("Service", "ipfs://agent", keccak256("sale"), sid, col, price);
            assertEq(collection.totalSupply(), 0);
            assertEq(collection.mintedPerWallet(creator), 0);
            assertEq(address(RECV.nftAdapters(col)), address(0));
            (id, recipient) = collection.mintAgentWithFullStack(
                "Service", "ipfs://agent", keccak256("sale"), sid, USDC, price
            );
            assertEq(id, 1);
            assertEq(address(RECV.nftAdapters(col)), col);
            assertEq(RECV.trustedRegistrarFor(col), col);
            assertEq(collection.tbaOf(id), recipient);
        } else {
            id = collection.mintAgentWithSVG("Service", "<svg/>", "");
            if (path == MintPath.ManualAccount) {
                recipient = IERC6551RegistryMinLib(AgentCollectionAtomicLib.ERC6551_REGISTRY).createAccount(
                    AgentCollectionAtomicLib.TBA_IMPLEMENTATION, keccak256("sale"), block.chainid, col, id
                );
                collection.setTBAAddress(id, recipient);
            }
            RECV.selfRegisterCollection(col);
            RECV.registerServiceForNFT(col, id, sid, USDC, price);
        }
        collection.transferFrom(creator, holder, id);
        vm.stopPrank();

        (uint256 gross, uint256 fee, uint256 royalty, uint256 net) = RECV.quoteSplitForNFT(col, id, sid);
        assertEq(gross, price);
        assertEq(fee + royalty + net, price);
        uint256 treasuryBefore = token.balanceOf(RECV.treasury());
        uint256 receiverBefore = token.balanceOf(address(RECV));
        deal(USDC, payer, price);
        uint256 expiry = block.timestamp + 1 hours;
        bytes32 nonce = keccak256("payment-after-transfer");
        (uint8 cv, bytes32 cr, bytes32 cs) = vm.sign(
            BUYER_PK, RECV.hashPaymentCommitmentForNFT(col, id, sid, USDC, price, nonce, expiry)
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(BUYER_PK, _authDigest(payer, price, expiry, nonce));
        RECV.payForServiceForNFT(col, id, sid, payer, 0, expiry, nonce, v, r, s, cv, cr, cs);
        assertEq(token.balanceOf(payer), 0);
        assertEq(token.balanceOf(address(RECV)), receiverBefore);
        assertEq(token.balanceOf(RECV.treasury()) - treasuryBefore, fee);
        assertEq(token.balanceOf(creator), royalty);
        assertEq(token.balanceOf(recipient), net);
        if (path != MintPath.Owner) {
            vm.prank(holder);
            AgentCollectionAccount(payable(recipient)).execute(
                USDC, 0, abi.encodeCall(IERC20.transfer, (holder, net)), 0
            );
            assertEq(token.balanceOf(recipient), 0);
        }
        assertEq(token.balanceOf(holder), net);
    }

    function test_rollout() public {
        _streamLifecycle(true);
    }

    function test_deployedStreamTransferAndRefund() public {
        _streamLifecycle(false);
    }

    function _streamLifecycle(bool rehearseUpgrade) private {
        string memory rpc = vm.envOr("BASE_SEPOLIA_RPC", string(""));
        vm.skip(bytes(rpc).length == 0);
        vm.createSelectFork(rpc);
        assertEq(block.chainid, 84532);
        address owner = RECV.owner();
        address treasury = RECV.treasury();

        AgentServiceStream stream = AgentServiceStream(address(RECV.serviceStream()));
        if (rehearseUpgrade) {
            vm.startPrank(owner);
            RECV.upgradeToAndCall(address(new AgentX402Receiver()), "");
            stream = AgentServiceStream(address(new ERC1967Proxy(address(new AgentServiceStream()),
                abi.encodeCall(AgentServiceStream.initialize, (address(RECV))))));
            RECV.setServiceStream(address(stream));
            vm.stopPrank();
        }
        address buyer = vm.addr(BUYER_PK);

        // 1. Immediate payment on #241's live service, split as quoted.
        bytes32 sid241 = keccak256("vims-e2e-reason");
        AgentX402Receiver.Service memory svc = RECV.getService(241, sid241);
        require(svc.active, "#241 service inactive on chain");
        deal(USDC, buyer, svc.price);
        (, uint256 sysQ,, uint256 agentQ) = RECV.quoteSplit(241, sid241);
        (, address tba241,,,,) = IIdentityStream(IDENTITY).getAgent(241);
        uint256 tbaBefore = IUSDCStream(USDC).balanceOf(tba241);
        uint256 treasuryBefore = IUSDCStream(USDC).balanceOf(treasury);
        uint256 vb = block.timestamp + 1 hours;
        (uint8 cv, bytes32 cr, bytes32 cs) = vm.sign(BUYER_PK, RECV.hashPaymentCommitment(241, sid241, USDC, svc.price, keccak256("immediate"), vb));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(BUYER_PK, _authDigest(buyer, svc.price, vb, keccak256("immediate")));
        RECV.payForService(241, sid241, buyer, 0, vb, keccak256("immediate"), v, r, s, cv, cr, cs);
        assertEq(IUSDCStream(USDC).balanceOf(tba241) - tbaBefore, agentQ, "agent cut as quoted");
        assertEq(IUSDCStream(USDC).balanceOf(treasury) - treasuryBefore, sysQ, "system cut as quoted");

        // 2. A 10-day streamed service of a new collection agent.
        address creator = makeAddr("stream-creator");
        vm.startPrank(creator);
        (, address col) = FACTORY.createCollection("Str", "STR", 5, 500, 500, "");
        uint256 id = AgentCollectionImpl(col).mintAgentWithSVG("Str", "<svg/>", "");
        RECV.selfRegisterCollection(col);
        bytes32 sid = keccak256("access-10d");
        RECV.registerServiceForNFT(col, id, sid, USDC, 1_000_000);
        stream.setTerms(col, id, sid, 10 days, 1 days);
        vm.stopPrank();

        deal(USDC, buyer, 1_000_000);
        uint256 heldBefore = IUSDCStream(USDC).balanceOf(address(stream));
        treasuryBefore = IUSDCStream(USDC).balanceOf(treasury);
        bytes32 streamId = keccak256("streamed");
        vb = block.timestamp + 1 hours;
        (cv, cr, cs) = vm.sign(BUYER_PK, RECV.hashPaymentCommitmentForNFT(col, id, sid, USDC, 1_000_000, streamId, vb));
        (v, r, s) = vm.sign(BUYER_PK, _authDigest(buyer, 1_000_000, vb, streamId));
        RECV.payForServiceStreamed(col, id, sid, buyer, 0, vb, streamId, v, r, s, cv, cr, cs);
        assertEq(IUSDCStream(USDC).balanceOf(address(stream)) - heldBefore, 1_000_000, "held");

        // 4 days in: the seller withdraws 40%; a guardian cancels for the buyer.
        vm.warp(block.timestamp + 4 days);
        assertEq(stream.withdraw(streamId), 400_000);
        address nextOwner = makeAddr("stream-successor");
        vm.prank(creator);
        AgentCollectionImpl(col).transferFrom(creator, nextOwner, id);
        vm.warp(block.timestamp + 1 days);
        uint256 deadline = vm.getBlockTimestamp() + 1 hours;
        (v, r, s) = vm.sign(BUYER_PK, stream.cancelDigest(streamId, deadline));
        vm.prank(makeAddr("guardian"));
        stream.cancelBySig(streamId, deadline, abi.encodePacked(r, s, v));
        assertEq(IUSDCStream(USDC).balanceOf(buyer), 500_000, "5 unvested days back");
        assertEq(IUSDCStream(USDC).balanceOf(address(stream)), heldBefore);
        assertEq(stream.withdrawable(streamId), 0);
        assertEq(IUSDCStream(USDC).balanceOf(treasury) - treasuryBefore, 2_500);
        // Creator keeps the 5% royalty on both legs; the last day's
        // 94.5% service share belongs to the new owner.
        assertEq(IUSDCStream(USDC).balanceOf(creator), 403_000);
        assertEq(IUSDCStream(USDC).balanceOf(nextOwner), 94_500);
    }

    function _authDigest(address from, uint256 value, uint256 validBefore, bytes32 nonce) internal view returns (bytes32) {
        (bool ok, bytes memory out) = USDC.staticcall(abi.encodeWithSignature("DOMAIN_SEPARATOR()"));
        require(ok, "domain");
        bytes32 typehash = keccak256("ReceiveWithAuthorization(address from,address to,uint256 value,uint256 validAfter,uint256 validBefore,bytes32 nonce)");
        bytes32 structHash = keccak256(abi.encode(typehash, from, address(RECV), value, uint256(0), validBefore, nonce));
        return keccak256(abi.encodePacked("\x19\x01", abi.decode(out, (bytes32)), structHash));
    }
}
