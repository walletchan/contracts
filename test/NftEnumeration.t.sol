// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {TxSimulator} from "../src/utils/TxSimulator.sol";
import {CreationPreview} from "../src/utils/CreationPreview.sol";
import {NftEnumeration} from "../src/utils/NftEnumeration.sol";

interface Receiver721 {
    function onERC721Received(address, address, uint256, bytes calldata) external returns (bytes4);
}

contract PlainMint {
    address public owner;
    bool private immutable oversized;

    constructor(bool large) {
        owner = msg.sender;
        oversized = large;
        if (msg.sender.code.length != 0) {
            Receiver721(msg.sender).onERC721Received(msg.sender, address(0), 42, "");
        }
    }

    function balanceOf(address account) external view returns (uint256) {
        return account == owner ? 1 : 0;
    }

    function tokenOfOwnerByIndex(address account, uint256 index) external view returns (uint256) {
        require(account == owner && index == 0);
        return 42;
    }

    function tokenURI(uint256 id) external view returns (string memory) {
        require(id == 42 && owner != address(0));
        return oversized ? string(new bytes(25000)) : "ipfs://42";
    }
}

contract NftEnumerationTest is Test {
    function testHookAndEnumerableYieldOneReceipt() public {
        TxSimulator simulator = new TxSimulator();
        address[] memory candidates = new address[](1);
        candidates[0] = vm.computeCreateAddress(address(simulator), vm.getNonce(address(simulator)));
        (bool success,,,, NftEnumeration.NftReceived[] memory receipts,) = simulator.simulateDeployment(
            0, abi.encodePacked(type(PlainMint).creationCode, abi.encode(false)), candidates
        );
        assertTrue(success);
        _check(receipts, candidates[0], false);
    }

    function testFirstCreationEnumeratesWithoutHooks() public {
        _firstCreation(false);
    }

    function testOversizedUriKeepsReceipt() public {
        _firstCreation(true);
    }

    function _firstCreation(bool large) private {
        address sender = makeAddr("sender");
        address scratch = makeAddr("scratch");
        address[] memory candidates = new address[](1);
        candidates[0] = vm.computeCreateAddress(sender, 0);
        vm.etch(scratch, abi.encodePacked(type(PlainMint).creationCode, abi.encode(large)));
        vm.prank(sender, sender);
        address deployed = address(new CreationPreview(scratch, candidates));
        CreationPreview.Result memory preview = abi.decode(deployed.code, (CreationPreview.Result));
        assertTrue(preview.success);
        _check(preview.nftsReceived, candidates[0], large);
    }

    function _check(NftEnumeration.NftReceived[] memory receipts, address token, bool large) private pure {
        assertEq(receipts.length, 1);
        assertEq(receipts[0].token, token);
        assertEq(receipts[0].tokenId, 42);
        if (large) assertEq(receipts[0].tokenUriRaw.length, 0);
        else assertEq(abi.decode(receipts[0].tokenUriRaw, (string)), "ipfs://42");
    }
}
