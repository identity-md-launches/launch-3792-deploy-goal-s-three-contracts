// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC1271} from "@openzeppelin/contracts/interfaces/IERC1271.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";

/// @notice Minimal ERC-1271 smart wallet: a signature is valid when it is an ECDSA signature of
///         the wallet's current signer. The signer can be rotated, which is how a smart wallet
///         would move to another (for instance post-quantum) verification scheme without
///         changing the address a repository role or panel seat is bound to.
contract MockERC1271Wallet is IERC1271 {
    address public signer;

    event SignerRotated(address indexed previousSigner, address indexed newSigner);

    constructor(address signer_) {
        signer = signer_;
    }

    function rotateSigner(address newSigner) external {
        require(msg.sender == signer, "MockERC1271Wallet: not signer");
        emit SignerRotated(signer, newSigner);
        signer = newSigner;
    }

    function isValidSignature(bytes32 hash, bytes calldata signature) public view virtual returns (bytes4) {
        (address recovered, ECDSA.RecoverError err,) = ECDSA.tryRecoverCalldata(hash, signature);
        if (err == ECDSA.RecoverError.NoError && recovered == signer && signer != address(0)) {
            return IERC1271.isValidSignature.selector;
        }
        return 0xffffffff;
    }

    /// @notice Forward an arbitrary call, so the wallet can own agents, stake or challenge.
    function execute(address target, bytes calldata data) external returns (bytes memory) {
        require(msg.sender == signer, "MockERC1271Wallet: not signer");
        (bool ok, bytes memory ret) = target.call(data);
        if (!ok) {
            assembly {
                revert(add(ret, 0x20), mload(ret))
            }
        }
        return ret;
    }
}
