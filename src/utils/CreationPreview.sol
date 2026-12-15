// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @notice Creation-only eth_call wrapper for the first transaction of an EOA.
/// The node creates this frame at the actual nonce-zero address. The original
/// init code is installed at a scratch address by RPC state override, so its
/// CODESIZE/CODECOPY (including constructor arguments) remain intact.
contract CreationPreview {
    struct Result {
        address created;
        bool success;
        int256 nativeDelta;
        int256[] deltas;
        bytes tokenName;
        bytes symbol;
        bytes decimals;
    }

    constructor(address initCode, address[] memory candidates) payable {
        require(initCode.code.length != 0 && candidates[0] == address(this), "invalid preview context");
        Result memory result;
        result.created = address(this);
        result.deltas = new int256[](candidates.length);
        uint256 beforeValue = msg.sender.balance + msg.value;
        bytes memory query = abi.encodeWithSignature("balanceOf(address)", msg.sender);
        for (uint256 i = 1; i < candidates.length; ++i) {
            result.deltas[i] = -int256(_balance(candidates[i], query));
        }

        // Empty calldata matches a creation frame. DELEGATECALL keeps the
        // deployer, origin, endowment, address, storage and child CREATE nonce.
        (bool ok, bytes memory runtime) = initCode.delegatecall("");
        result.success = ok;
        if (ok) {
            result.nativeDelta = int256(msg.sender.balance) - int256(beforeValue);
            for (uint256 i = 1; i < candidates.length; ++i) {
                result.deltas[i] += int256(_balance(candidates[i], query));
            }
            if (runtime.length != 0) {
                // The frame under construction has no code yet. Materialize
                // only the returned runtime on a temporary child, then execute
                // its getters against this frame's storage with zero call value.
                address reader = address(new PreviewRuntime(runtime));
                bytes memory balance = _read(reader, query);
                if (balance.length == 32) {
                    result.deltas[0] = int256(abi.decode(balance, (uint256)));
                    result.tokenName = _read(reader, hex"06fdde03");
                    result.symbol = _read(reader, hex"95d89b41");
                    result.decimals = _read(reader, hex"313ce567");
                }
            }
        }
        bytes memory encoded = abi.encode(result);
        assembly ("memory-safe") { return(add(encoded, 32), mload(encoded)) }
    }

    function _balance(address token, bytes memory query) private view returns (uint256) {
        (bool ok, bytes memory data) = token.staticcall{gas: 100_000}(query);
        return ok && data.length == 32 ? abi.decode(data, (uint256)) : 0;
    }

    function _read(address reader, bytes memory query) private returns (bytes memory data) {
        assembly ("memory-safe") {
            data := mload(0x40)
            let ok := callcode(100000, reader, 0, add(query, 32), mload(query), 0, 0)
            let size := returndatasize()
            if or(iszero(ok), gt(size, 256)) { size := 0 }
            mstore(data, size)
            returndatacopy(add(data, 32), 0, size)
            mstore(0x40, add(add(data, 32), and(add(size, 31), not(31))))
        }
    }
}

contract PreviewRuntime {
    constructor(bytes memory runtime) {
        assembly ("memory-safe") { return(add(runtime, 32), mload(runtime)) }
    }
}
