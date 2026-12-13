// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import { SetExecutorOptionsBase } from "./SetExecutorOptionsBase.s.sol";
import { IHopV2 } from "src/contracts/interfaces/IHopV2.sol";

// forge script src/script/hop/RemoteAdmin/SetLineaExecutorOptions.s.sol --rpc-url https://rpc.frax.com --ffi
/// @notice Sets the lzReceive gas every RemoteHop quotes the Fraxtal => Linea leg with.
/// @dev executorOptions(eid) is read only by quoteHop(); a delivery never uses it. What the hub pays to reach
///      Linea is mostly fixed fees, while a local quote at quoteHop()'s 300k default moves with Linea's gas
///      price, so the fee multiplier turned every Linea gas spike into an overcharge. At 30k the local quote
///      moves with the hub's cost. The Linea executor multipliers in SetFeeMultipliers assume this value.
contract SetLineaExecutorOptions is SetExecutorOptionsBase {
    uint32 public constant LINEA_EID = 30_183;
    uint128 public constant LINEA_QUOTE_GAS = 30_000;

    function _remoteCall() internal pure override returns (bytes memory) {
        bytes memory options = abi.encodePacked(uint8(1), uint16(17), uint8(1), uint128(LINEA_QUOTE_GAS));
        return abi.encodeCall(IHopV2.setExecutorOptions, (LINEA_EID, options));
    }

    function _txLabel() internal pure override returns (string memory) {
        return "Set Linea executor options";
    }

    function _outputDir() internal pure override returns (string memory) {
        return "src/script/hop/RemoteAdmin/txs/SetLineaExecutorOptions";
    }

    function _sourceEid() internal pure override returns (uint32) {
        return LINEA_EID;
    }

    /// @dev Linea's own RemoteHop quotes the return leg of a same-chain round trip with these options too.
    function _includeSourceChain() internal pure override returns (bool) {
        return true;
    }
}
