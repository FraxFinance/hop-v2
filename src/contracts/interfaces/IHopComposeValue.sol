// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

/// @notice Sends that carry native value to the destination composer. The value is delivered by the LayerZero
///         executor as the lzCompose msg.value and forwarded by the destination hop to IHopComposerPayable.hopCompose.
/// @dev Supported only where the destination hop itself runs the compose: Fraxtal from a remote chain, a remote
///      chain from Fraxtal, and a local send. A remote to remote send goes through the Fraxtal hub and reverts.
interface IHopComposeValue {
    function sendOFTWithComposeValue(
        address _oft,
        uint32 _dstEid,
        bytes32 _recipient,
        uint256 _amountLD,
        uint128 _dstGas,
        bytes memory _data,
        uint128 _composeValue
    ) external payable;

    function quoteWithComposeValue(
        address _oft,
        uint32 _dstEid,
        bytes32 _recipient,
        uint256 _amountLD,
        uint128 _dstGas,
        bytes memory _data,
        uint128 _composeValue
    ) external view returns (uint256 fee);
}
