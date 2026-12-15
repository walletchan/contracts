// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {CreationPreview} from "../src/utils/CreationPreview.sol";

contract OriginMint {
    mapping(address => uint256) public balanceOf;
    uint8 public constant decimals = 6;
    string public constant symbol = "CTOR";

    constructor(address expected) payable {
        require(address(this) == expected && msg.sender == tx.origin && msg.value == 1 ether);
        balanceOf[tx.origin] = 123_450_000;
    }
}

contract CreationPreviewTest is Test {
    function testFirstCreationPreservesOriginAndEndowment() public {
        address sender = makeAddr("sender");
        address scratch = makeAddr("scratch");
        address[] memory candidates = new address[](1);
        candidates[0] = vm.computeCreateAddress(sender, 0);
        vm.etch(scratch, abi.encodePacked(type(OriginMint).creationCode, abi.encode(candidates[0])));
        vm.deal(sender, 2 ether);
        vm.prank(sender, sender);
        address deployed = address(new CreationPreview{value: 1 ether}(scratch, candidates));
        CreationPreview.Result memory preview = abi.decode(deployed.code, (CreationPreview.Result));
        assertTrue(preview.success);
        assertEq(preview.created, candidates[0]);
        assertEq(preview.nativeDelta, -1 ether);
        assertEq(preview.deltas[0], 123_450_000);
        assertEq(abi.decode(preview.symbol, (string)), "CTOR");
        assertEq(abi.decode(preview.decimals, (uint8)), 6);
    }
}
