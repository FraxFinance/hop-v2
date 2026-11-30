// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

/// @notice Same selector as IHopComposer.hopCompose, declared payable. The hop calls through this interface only
///         when a message carries compose value, so composers that are not payable keep working unchanged.
interface IHopComposerPayable {
    function hopCompose(
        uint32 _srcEid,
        bytes32 _sender,
        address _oft,
        uint256 _amount,
        bytes memory _data
    ) external payable;
}
