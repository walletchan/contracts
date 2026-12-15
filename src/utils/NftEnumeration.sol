// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @dev Storage-free so the nonce-zero constructor can use the original
/// contract's entire storage layout. Only TxSimulator owns receiver hooks.
abstract contract NftEnumeration {
    struct NftReceived {
        address token; // NFT contract that minted/transferred the token
        uint256 tokenId; // ERC-721 tokenId or ERC-1155 id
        uint256 amount; // Always 1 for ERC-721; variable for ERC-1155
        uint8 standard; // 1 = ERC-721, 2 = ERC-1155
        bytes tokenUriRaw; // Raw return bytes from tokenURI(id) / uri(id) — decoded in TS.
        // Captured AFTER the inner call so state-dependent SVG
        // metadata (Uniswap V3/V4 positions etc.) reflects the
        // post-tx state, not the pre-tx state.
    }

    /// @dev Cap on per-collection enumeration so a runaway ERC-20 with a
    ///      colossal balance delta can't make us iterate forever in the
    ///      Enumerable fallback below.
    uint256 private constant MAX_ENUMERATE_PER_COLLECTION = 50;
    /// @dev Gas cap for best-effort static probes against unknown candidate
    ///      contracts. A hostile fallback must not be able to burn the entire
    ///      simulation just because we tried balanceOf()/nextTokenId()/ownerOf().
    uint256 internal constant PROBE_GAS_LIMIT = 100_000;
    /// @dev Onchain NFT metadata can be much heavier than balance/owner probes
    ///      (notably fully onchain SVG renderers), but it is still optional
    ///      display data and must stay bounded.
    uint256 private constant METADATA_GAS_LIMIT = 5_000_000;
    /// @dev Keep enough gas after metadata attempts to ABI-encode and return
    ///      the simulation result even if a metadata call consumes its budget.
    uint256 private constant METADATA_RETURN_GAS_RESERVE = 500_000;

    /// @dev Bundles the pre-call snapshots so simulate*/simulateBatch can
    ///      keep them in a single stack slot instead of two parallel arrays.
    struct PreSnapshot {
        address created;
        uint256[] balances;
        uint256[] nextTokenIds;
    }

    // tokenURI(uint256) selector (ERC-721 Metadata)
    bytes4 private constant TOKEN_URI_SELECTOR = 0xc87b56dd;
    // uri(uint256) selector (ERC-1155 Metadata)
    bytes4 private constant URI_SELECTOR = 0x0e89341c;
    // tokenOfOwnerByIndex(address,uint256) selector (ERC-721 Enumerable)
    bytes4 private constant TOKEN_OF_OWNER_BY_INDEX_SELECTOR = 0x2f745c59;
    // nextTokenId() selector (Uniswap V4 IPositionManager + many counter-based ERC-721s)
    bytes4 private constant NEXT_TOKEN_ID_SELECTOR = bytes4(keccak256("nextTokenId()"));
    // ownerOf(uint256) selector (ERC-721)
    bytes4 private constant OWNER_OF_SELECTOR = 0x6352211e;
    // Sentinel meaning "this candidate doesn't expose nextTokenId()".
    uint256 private constant NO_NEXT_TOKEN_ID = type(uint256).max;

    struct Scan {
        address owner;
        address reader;
        NftReceived[] entries;
        uint256 count;
    }

    function _balance(address token, address owner) internal view returns (uint256) {
        (bool ok, bytes memory ret) = token.staticcall{gas: PROBE_GAS_LIMIT}(abi.encodeWithSelector(0x70a08231, owner));
        return ok && ret.length >= 32 ? abi.decode(ret, (uint256)) : 0;
    }

    function _snapshotBefore(address[] memory candidates, address owner)
        internal
        view
        returns (PreSnapshot memory snap)
    {
        snap.balances = new uint256[](candidates.length);
        snap.nextTokenIds = new uint256[](candidates.length);
        for (uint256 i; i < candidates.length; ++i) {
            address token = candidates[i];
            snap.balances[i] = _balance(token, owner);
            (bool ok, bytes memory ret) =
                token.staticcall{gas: PROBE_GAS_LIMIT}(abi.encodeWithSelector(NEXT_TOKEN_ID_SELECTOR));
            snap.nextTokenIds[i] = ok && ret.length >= 32 ? abi.decode(ret, (uint256)) : NO_NEXT_TOKEN_ID;
        }
    }

    function _enumerate(
        address[] memory candidates,
        PreSnapshot memory snap,
        int256[] memory deltas,
        address owner,
        address reader,
        NftReceived[] memory hooks
    ) internal returns (NftReceived[] memory entries) {
        // WalletChan renders at most 64 detailed receipts. Keep all prior hooks.
        entries = new NftReceived[](hooks.length + 64);
        for (uint256 i; i < hooks.length; ++i) {
            entries[i] = hooks[i];
        }
        Scan memory scan = Scan(owner, reader, entries, hooks.length);
        for (uint256 i; i < candidates.length && scan.count < entries.length; ++i) {
            if (deltas[i] <= 0) continue;
            address token = candidates[i];
            _scanEnumerable(scan, token, snap.balances[i], uint256(deltas[i]));
            uint256 start = snap.nextTokenIds[i];
            if (start != NO_NEXT_TOKEN_ID || token == snap.created) _scanCounter(scan, token, start);
        }
        uint256 length = scan.count;
        assembly ("memory-safe") { mstore(entries, length) }
        _captureTokenUris(scan, candidates.length);
    }

    function _scanEnumerable(Scan memory scan, address token, uint256 beforeCount, uint256 count) private {
        if (count > MAX_ENUMERATE_PER_COLLECTION) return;
        for (uint256 j; j < count && scan.count < scan.entries.length; ++j) {
            bytes memory ret = _probe(
                token,
                scan.reader,
                abi.encodeWithSelector(TOKEN_OF_OWNER_BY_INDEX_SELECTOR, scan.owner, beforeCount + j),
                PROBE_GAS_LIMIT
            );
            if (ret.length < 32) break;
            _record(scan, token, abi.decode(ret, (uint256)));
        }
    }

    function _scanCounter(Scan memory scan, address token, uint256 start) private {
        bytes memory next = _probe(token, scan.reader, abi.encodeWithSelector(NEXT_TOKEN_ID_SELECTOR), PROBE_GAS_LIMIT);
        if (next.length < 32) return;
        uint256 end = abi.decode(next, (uint256));
        // A new collection has no pre-state counter. Inspect the most recent
        // bounded range, checking ownership even for non-zero starting IDs.
        if (start == NO_NEXT_TOKEN_ID) {
            start = end > MAX_ENUMERATE_PER_COLLECTION ? end - MAX_ENUMERATE_PER_COLLECTION : 0;
        }
        if (end <= start || end == NO_NEXT_TOKEN_ID) return;
        if (end - start > MAX_ENUMERATE_PER_COLLECTION) end = start + MAX_ENUMERATE_PER_COLLECTION;
        for (uint256 id = start; id < end && scan.count < scan.entries.length; ++id) {
            bytes memory ret =
                _probe(token, scan.reader, abi.encodeWithSelector(OWNER_OF_SELECTOR, id), PROBE_GAS_LIMIT);
            if (ret.length >= 32 && abi.decode(ret, (uint256)) == uint160(scan.owner)) _record(scan, token, id);
        }
    }

    function _record(Scan memory scan, address token, uint256 id) private pure {
        for (uint256 i; i < scan.count; ++i) {
            if (scan.entries[i].token == token && scan.entries[i].tokenId == id) return;
        }
        scan.entries[scan.count++] = NftReceived(token, id, 1, 1, "");
    }

    function _captureTokenUris(Scan memory scan, uint256 candidateCount) private {
        // A creation eth_call returns the encoded result as runtime code.
        // Reserve space under EIP-170 for the tuple, deltas and ABI receipt heads.
        uint256 remaining = type(uint256).max;
        if (scan.owner != address(this)) {
            uint256 fixedSize = 1536 + candidateCount * 32 + scan.count * 224;
            remaining = fixedSize < 24576 ? 24576 - fixedSize : 0;
        }
        for (uint256 i; i < scan.count; ++i) {
            NftReceived memory entry = scan.entries[i];
            bytes4 selector = entry.standard == 1 ? TOKEN_URI_SELECTOR : URI_SELECTOR;
            uint256 available = gasleft();
            if (available <= METADATA_RETURN_GAS_RESERVE) break;
            uint256 budget = available - METADATA_RETURN_GAS_RESERVE;
            bytes memory raw = _probe(
                entry.token,
                scan.reader,
                abi.encodeWithSelector(selector, entry.tokenId),
                budget < METADATA_GAS_LIMIT ? budget : METADATA_GAS_LIMIT
            );
            uint256 padded = (raw.length + 31) & ~uint256(31);
            if (padded <= remaining) {
                entry.tokenUriRaw = raw;
                remaining -= padded;
            }
        }
    }

    function _probe(address token, address, bytes memory query, uint256 budget)
        internal
        virtual
        returns (bytes memory)
    {
        (bool ok, bytes memory data) = token.staticcall{gas: budget}(query);
        return ok ? data : bytes("");
    }
}
