// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";

import {ModelRegistry} from "../../../src/ModelRegistry.sol";

/// @notice What the three ModelHub invariant handlers share: a bounded actor set, seed splitting,
///         per-operation call/success counters and a violation log.
/// @dev The suite runs with `fail_on_revert = false`, so a handler never lets a call under test
///      revert the handler itself: every call goes through try/catch, the handler predicts from
///      its own ghost state whether the call must succeed, and a prediction that turns out wrong
///      (a hostile call that succeeded, a legitimate call that reverted) is recorded as a
///      violation that every invariant asserts to be absent. The counters show which operations
///      were attempted and which succeeded, so an invariant cannot pass vacuously unnoticed.
abstract contract HubHandlerBase is Test {
    uint256 internal constant ACTORS = 6;

    ModelRegistry public immutable registry;

    uint256 public violations;
    string public lastViolation;
    uint256 public totalCalls;
    uint256 public totalOk;

    string[] private _ops;
    mapping(bytes32 => bool) private _seenOp;
    mapping(bytes32 => uint256) private _calls;
    mapping(bytes32 => uint256) private _oks;

    constructor(ModelRegistry registry_) {
        registry = registry_;
    }

    // ----------------------------------------------------------------- actors

    function actorKey(uint256 i) public pure returns (uint256) {
        return uint256(keccak256(abi.encode("modelhub.invariant.actor", i % ACTORS)));
    }

    function actor(uint256 i) public pure returns (address) {
        return vm.addr(actorKey(i));
    }

    // --------------------------------------------------------------- counters

    function opCount() external view returns (uint256) {
        return _ops.length;
    }

    function opAt(uint256 i) external view returns (string memory name, uint256 calls, uint256 oks) {
        name = _ops[i];
        bytes32 k = keccak256(bytes(name));
        return (name, _calls[k], _oks[k]);
    }

    function callsOf(string memory op) public view returns (uint256) {
        return _calls[keccak256(bytes(op))];
    }

    function okOf(string memory op) public view returns (uint256) {
        return _oks[keccak256(bytes(op))];
    }

    /// @dev List `op` in the counter table even while it has not been attempted.
    function _declare(string memory op) internal returns (bytes32 k) {
        k = keccak256(bytes(op));
        if (!_seenOp[k]) {
            _seenOp[k] = true;
            _ops.push(op);
        }
    }

    /// @dev Record one attempt of `op`, whether the model expected it to succeed and whether it did.
    function _note(string memory op, bool expected, bool ok) internal {
        bytes32 k = _declare(op);
        ++_calls[k];
        ++totalCalls;
        if (ok) {
            ++_oks[k];
            ++totalOk;
        }
        if (expected != ok) {
            _violate(
                string.concat(op, expected ? ": expected success but reverted" : ": expected revert but succeeded")
            );
        }
    }

    function _violate(string memory what) internal {
        ++violations;
        lastViolation = what;
    }

    // ---------------------------------------------------------------- helpers

    function _sub(uint256 seed, uint256 n) internal pure returns (uint256) {
        return uint256(keccak256(abi.encode(seed, n)));
    }

    function _sign(uint256 key, bytes32 digest) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, digest);
        return abi.encodePacked(r, s, v);
    }

    function _domain(string memory name, address verifyingContract) internal view returns (bytes32) {
        return keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256(bytes(name)),
                keccak256("1"),
                block.chainid,
                verifyingContract
            )
        );
    }

    /// @dev A commit of the real registry, or zero while there is none.
    function _pickCommit(uint256 seed) internal view returns (bytes32) {
        uint256 n = registry.repoCount();
        for (uint256 k = 0; k < n; ++k) {
            bytes32 repoId = registry.repoIdAt((seed % n + k) % n);
            uint256 count = registry.commitCount(repoId);
            if (count != 0) return registry.commitHashAt(repoId, (seed >> 8) % count);
        }
        return bytes32(0);
    }
}
