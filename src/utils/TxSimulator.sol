// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {NftEnumeration} from "./NftEnumeration.sol";

/**
 * @title TxSimulator
 * @notice Never deployed on-chain. Runtime bytecode is used via eth_call state
 *         overrides to simulate a transaction and report balance changes.
 *
 *         The bytecode is injected at the user's address so that:
 *         - address(this) == user, giving real token balances via balanceOf
 *         - msg.sender seen by the target contract is the user's address
 *         - ERC-721/ERC-1155 receiver callbacks (onERC721Received,
 *           onERC1155Received, onERC1155BatchReceived) are routed here so we
 *           can capture which NFT token IDs (and ERC-1155 amounts) the user
 *           receives during the simulated call.
 */
contract TxSimulator is NftEnumeration {
    // -----------------------------------------------------------------------
    // NFT receiver capture
    // -----------------------------------------------------------------------

    /// @dev Slot 0. The caller must replace the injected account's storage for
    ///      every eth_call invocation, so this dynamic array begins at length
    ///      zero for EOAs, Safe proxies, and other contract senders alike.
    NftReceived[] private receivedNfts;

    /**
     * @notice Simulate a transaction and return balance deltas + received NFTs.
     * @param to         Target contract address
     * @param value      ETH value to send
     * @param data       Calldata for the target
     * @param candidates Addresses to check balanceOf (from eth_createAccessList)
     * @return success      Whether the inner call succeeded
     * @return ethDelta     Net ETH change (negative = sent, positive = received)
     * @return tokens       Addresses with non-zero balance changes
     * @return deltas       Corresponding signed balance deltas
     * @return nftsReceived NFTs the user received via safe transfer callbacks
     */
    function simulate(
        address to,
        uint256 value,
        bytes calldata data,
        address[] calldata candidates
    )
        external
        returns (
            bool success,
            int256 ethDelta,
            address[] memory tokens,
            int256[] memory deltas,
            NftReceived[] memory nftsReceived
        )
    {
        uint256 ethBefore = address(this).balance;

        // Snapshot token balances + nextTokenId() before the inner call.
        // nextTokenId() catches counter-based ERC-721s (Uniswap V4
        // PositionManager etc.) that don't fire the receiver hook AND
        // don't implement ERC-721 Enumerable.
        PreSnapshot memory snap = _snapshotBefore(candidates, address(this));

        // Execute the real call. ERC-721/1155 safe transfers will trigger
        // onERC721Received / onERC1155Received on this address, populating
        // `receivedNfts` via _pushReceived().
        (success, ) = to.call{value: value}(data);

        // Compute ETH delta
        ethDelta = int256(address(this).balance) - int256(ethBefore);

        (tokens, deltas, nftsReceived) = _finishAssets(candidates, snap);
    }

    struct Deployment {
        address created;
        bytes name;
        bytes symbol;
        bytes decimals;
    }

    /// @notice Run init code as the injected sender. Include the predicted
    /// CREATE address in candidates to catch balances minted by its constructor.
    function simulateDeployment(uint256 value, bytes memory initCode, address[] calldata candidates)
        external
        returns (
            bool success,
            int256 ethDelta,
            address[] memory tokens,
            int256[] memory deltas,
            NftReceived[] memory nftsReceived,
            Deployment memory deployment
        )
    {
        uint256 ethBefore = address(this).balance;
        PreSnapshot memory snap = _snapshotBefore(candidates, address(this));
        address created;
        assembly ("memory-safe") {
            created := create(value, add(initCode, 32), mload(initCode))
        }
        success = created != address(0);
        snap.created = created;
        ethDelta = int256(address(this).balance) - int256(ethBefore);
        (tokens, deltas, nftsReceived) = _finishAssets(candidates, snap);
        deployment.created = created;
        if (success) {
            // The runtime only exists inside this eth_call. Decode untrusted
            // metadata independently off-chain so malformed strings cannot revert.
            deployment.name = _probeMetadata(created, 0x06fdde03);
            deployment.symbol = _probeMetadata(created, 0x95d89b41);
            deployment.decimals = _probeMetadata(created, 0x313ce567);
        }
    }

    function _probeMetadata(address token, bytes4 selector) internal view returns (bytes memory) {
        (bool ok, bytes memory data) = token.staticcall{gas: PROBE_GAS_LIMIT}(abi.encodeWithSelector(selector));
        return ok && data.length <= 256 ? data : bytes("");
    }

    function _finishAssets(address[] calldata candidates, PreSnapshot memory snap)
        internal
        returns (address[] memory tokens, int256[] memory deltas, NftReceived[] memory nftsReceived)
    {
        int256[] memory rawDeltas;
        (tokens, deltas, rawDeltas) = _computeDeltas(candidates, snap.balances);
        nftsReceived = _enumerate(candidates, snap, rawDeltas, address(this), address(0), receivedNfts);
    }

    // -----------------------------------------------------------------------
    // Batch simulation — executes multiple calls sequentially so that
    // state changes (e.g. approvals) persist across calls.
    // -----------------------------------------------------------------------

    struct BatchCall {
        address to;
        uint256 value;
        bytes data;
    }

    struct AllowancePair {
        address token;
        address spender;
    }

    /**
     * @notice Simulate a batch of calls and return cumulative balance deltas.
     * @param calls      Array of calls to execute sequentially
     * @param candidates Addresses to check balanceOf (merged from all access lists)
     * @return allSuccess   Whether every inner call succeeded
     * @return ethDelta     Cumulative net ETH change
     * @return tokens       Addresses with non-zero balance changes
     * @return deltas       Corresponding signed balance deltas
     * @return nftsReceived NFTs received across all calls
     */
    function simulateBatch(
        BatchCall[] calldata calls,
        address[] calldata candidates
    )
        external
        returns (
            bool allSuccess,
            int256 ethDelta,
            address[] memory tokens,
            int256[] memory deltas,
            NftReceived[] memory nftsReceived
        )
    {
        uint256 ethBefore = address(this).balance;

        // Snapshot token balances + nextTokenId() before ALL calls.
        PreSnapshot memory snap = _snapshotBefore(candidates, address(this));

        // Execute all calls sequentially (state persists between calls).
        // Receiver callbacks fire for any safe NFT transfers/mints during
        // any call in the sequence and accumulate into receivedNfts.
        allSuccess = _executeCalls(calls);

        // Compute cumulative deltas (same pattern as simulate())
        ethDelta = int256(address(this).balance) - int256(ethBefore);

        (tokens, deltas, nftsReceived) = _finishAssets(candidates, snap);
    }

    /**
     * @notice Minimal sequential executor used only as a debug_traceCall
     *         envelope. It avoids metadata probes that would inflate the call
     *         tree and make source-call indexing ambiguous.
     */
    function executeBatchForTrace(BatchCall[] calldata calls)
        external
        returns (bool allSuccess)
    {
        allSuccess = _executeCalls(calls);
    }

    /**
     * @notice Execute the reviewed calls and return bounded ERC-20 allowance
     *         state on both sides of the request.
     */
    function simulateBatchAllowances(
        BatchCall[] calldata calls,
        AllowancePair[] calldata pairs
    )
        external
        returns (
            bool allSuccess,
            bool[] memory beforeSuccess,
            uint256[] memory beforeAmount,
            bool[] memory afterSuccess,
            uint256[] memory afterAmount
        )
    {
        uint256 length = pairs.length;
        beforeSuccess = new bool[](length);
        beforeAmount = new uint256[](length);
        afterSuccess = new bool[](length);
        afterAmount = new uint256[](length);

        for (uint256 i; i < length; ++i) {
            (beforeSuccess[i], beforeAmount[i]) =
                _tryAllowance(pairs[i].token, pairs[i].spender);
        }
        allSuccess = _executeCalls(calls);
        for (uint256 i; i < length; ++i) {
            (afterSuccess[i], afterAmount[i]) =
                _tryAllowance(pairs[i].token, pairs[i].spender);
        }
    }

    // -----------------------------------------------------------------------
    // Batch gas measurement — executes calls sequentially (state persists),
    // measures gas per call via gasleft(), and adds intrinsic + calldata
    // cost so the returned values can be used directly as tx gas limits
    // (matching the semantics of eth_estimateGas / eth_simulateV1.gasUsed).
    //
    // Used by batchGasEstimation.ts as the universal fallback when a chain
    // doesn't support eth_simulateV1: dependent calls like swap-after-approve
    // estimate correctly because the prior call's state changes are visible.
    // -----------------------------------------------------------------------
    function simulateBatchGas(BatchCall[] calldata calls)
        external
        returns (bool allSuccess, uint256[] memory gasUsedPerCall)
    {
        gasUsedPerCall = new uint256[](calls.length);
        allSuccess = true;
        for (uint256 i; i < calls.length; ++i) {
            uint256 gasBefore = gasleft();
            (bool ok, ) = calls[i].to.call{value: calls[i].value}(calls[i].data);
            uint256 execGas = gasBefore - gasleft();
            // 21000 intrinsic + calldata gas (4 per zero byte, 16 per non-zero)
            // so callers can use the returned value directly as a tx gas limit
            // after applying their own buffer.
            gasUsedPerCall[i] = execGas + 21000 + _calldataGas(calls[i].data);
            if (!ok) allSuccess = false;
        }
    }

    /// @dev Counts calldata gas: 4 per zero byte, 16 per non-zero byte (post-Istanbul).
    function _calldataGas(bytes memory data) internal pure returns (uint256 gas) {
        uint256 len = data.length;
        for (uint256 i; i < len; ++i) {
            if (data[i] == bytes1(0)) {
                gas += 4;
            } else {
                gas += 16;
            }
        }
    }

    function _tryAllowance(address token, address spender)
        internal
        view
        returns (bool success, uint256 amount)
    {
        (bool ok, bytes memory ret) = token.staticcall{gas: PROBE_GAS_LIMIT}(
            abi.encodeWithSelector(0xdd62ed3e, address(this), spender)
        );
        if (!ok || ret.length < 32) return (false, 0);
        return (true, abi.decode(ret, (uint256)));
    }

    // -----------------------------------------------------------------------
    // ERC-721 / ERC-1155 receiver hooks — capture NFTs the user receives
    // during a simulated safe transfer or _safeMint. msg.sender during the
    // callback is the NFT contract itself.
    // -----------------------------------------------------------------------

    /// @notice ERC-721 safe-transfer receiver hook.
    function onERC721Received(
        address /* operator */,
        address /* from */,
        uint256 tokenId,
        bytes calldata /* data */
    ) external returns (bytes4) {
        _pushReceived(msg.sender, tokenId, 1, 1);
        return 0x150b7a02;
    }

    /// @notice ERC-1155 safe-transfer receiver hook (single).
    function onERC1155Received(
        address /* operator */,
        address /* from */,
        uint256 id,
        uint256 value,
        bytes calldata /* data */
    ) external returns (bytes4) {
        _pushReceived(msg.sender, id, value, 2);
        return 0xf23a6e61;
    }

    /// @notice ERC-1155 safe-transfer receiver hook (batch).
    function onERC1155BatchReceived(
        address /* operator */,
        address /* from */,
        uint256[] calldata ids,
        uint256[] calldata values,
        bytes calldata /* data */
    ) external returns (bytes4) {
        uint256 len = ids.length;
        for (uint256 i; i < len; ++i) {
            _pushReceived(msg.sender, ids[i], values[i], 2);
        }
        return 0xbc197c81;
    }

    /// @dev Capture hooks in storage. Enumeration fills metadata on the memory copy.
    function _pushReceived(
        address token,
        uint256 tokenId,
        uint256 amount,
        uint8 standard
    ) internal {
        NftReceived storage entry = receivedNfts.push();
        entry.token = token;
        entry.tokenId = tokenId;
        entry.amount = amount;
        entry.standard = standard;
        // entry.tokenUriRaw left empty; populated post-call.
    }

    /// @dev Compute the post-call balance deltas for every candidate, returning
    ///      the compact tokens/deltas arrays exposed by simulate*, plus the
    ///      raw deltas which the NFT post-process
    ///      step still needs.
    function _computeDeltas(
        address[] calldata candidates,
        uint256[] memory before_
    )
        internal
        view
        returns (
            address[] memory tokens,
            int256[] memory deltas,
            int256[] memory rawDeltas
        )
    {
        uint256 len = candidates.length;
        rawDeltas = new int256[](len);
        uint256 count;
        for (uint256 i; i < len; ++i) {
            rawDeltas[i] = int256(_balance(candidates[i], address(this))) - int256(before_[i]);
            if (rawDeltas[i] != 0) ++count;
        }

        tokens = new address[](count);
        deltas = new int256[](count);
        uint256 j;
        for (uint256 i; i < len; ++i) {
            if (rawDeltas[i] != 0) {
                tokens[j] = candidates[i];
                deltas[j] = rawDeltas[i];
                ++j;
            }
        }
    }

    /// @dev Execute every call in `calls` sequentially. Returns false if any
    ///      sub-call reverted. Receiver callbacks for ERC-721/1155 transfers
    ///      fire on this address mid-loop and accumulate into receivedNfts.
    function _executeCalls(BatchCall[] calldata calls) internal returns (bool allSuccess) {
        allSuccess = true;
        uint256 n = calls.length;
        for (uint256 i; i < n; ++i) {
            (bool ok, ) = calls[i].to.call{value: calls[i].value}(calls[i].data);
            if (!ok) allSuccess = false;
        }
    }

    // -----------------------------------------------------------------------
    // ERC-165 — advertise receiver interface support so contracts that
    // pre-check supportsInterface() before calling safeTransferFrom proceed.
    // -----------------------------------------------------------------------

    function supportsInterface(bytes4 interfaceId) external pure returns (bool) {
        return
            interfaceId == 0x01ffc9a7 || // ERC-165
            interfaceId == 0x150b7a02 || // ERC-721 receiver
            interfaceId == 0x4e2312e0;   // ERC-1155 receiver
    }

    // -----------------------------------------------------------------------
    // ERC-1271 support — makes Permit2 use ECDSA verification for our address
    // -----------------------------------------------------------------------

    /// @dev ERC-1271: Permit2 calls this when address(this) has code.
    ///      We perform the same ecrecover that Permit2 would do for an EOA,
    ///      so signatures created by the real EOA owner still verify correctly.
    function isValidSignature(
        bytes32 hash,
        bytes calldata signature
    ) external pure returns (bytes4) {
        if (signature.length == 65) {
            bytes32 r;
            bytes32 s;
            uint8 v;
            assembly {
                r := calldataload(signature.offset)
                s := calldataload(add(signature.offset, 0x20))
                v := byte(0, calldataload(add(signature.offset, 0x40)))
            }
            if (ecrecover(hash, v, r, s) != address(0)) {
                return 0x1626ba7e; // ERC-1271 magic value
            }
        }
        return 0xffffffff;
    }

    /// @dev Accept ETH (e.g. from swaps returning native currency).
    receive() external payable {}
}
