// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

/// @notice Hub-only surface of `FraxtalHopV201`: the action module that executes tagged `HopMessage.data`.
interface IFraxtalHopV201 {
    event ActionModuleSet(address indexed module);
    event ActionApplied(
        bytes4 indexed action,
        address indexed oftIn,
        address indexed oftOut,
        uint256 amountIn,
        uint256 amountOut,
        uint32 srcEid,
        uint32 dstEid,
        bytes32 recipient
    );
    /// @notice A composed tagged message whose conversion failed; the input OFT was forwarded unconverted.
    event ActionSkipped(
        bytes4 indexed action,
        address indexed oft,
        uint256 amount,
        uint256 minAmountOut,
        uint32 srcEid,
        uint32 dstEid,
        bytes32 recipient,
        bytes reason
    );

    error ActionUnavailable();
    error ActionOutputMismatch();
    error ActionOutputTooLow(uint256 amountOut, uint256 minAmountOut);
    error ActionOutOfGas();
    error NotSelf();

    function setActionModule(address _module) external;

    function actionModule() external view returns (address);

    function executeAction(
        address _oft,
        uint256 _amountLD,
        uint256 _minAmountOut
    ) external returns (address oftOut, uint256 amountOut);
}
