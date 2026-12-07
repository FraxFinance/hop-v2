// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

/// @title HopActions
/// @notice Action tags carried in `HopMessage.data`. The Fraxtal hub executes a tagged action on the
///         tokens it receives (today: frxUSD <-> sfrxUSD through the Fraxtal mint-redeemer) and then
///         forwards the result to `recipient` on `dstEid` as a plain OFT send, with `data` cleared.
/// @dev A tagged payload is either the bare 4-byte tag or the tag followed by a 32-byte minimum output
///      (36 bytes). Neither length is a multiple of 32, so a composer payload built with `abi.encode`
///      is never read as a tag. One built with `abi.encodeWithSelector` or `abi.encodePacked` can be 4
///      or 36 bytes long, and is read as a tag when its first 4 bytes equal `MINT_REDEEM`; a composer
///      must not start a payload of either length with that value.
library HopActions {
    /// @dev bytes4(keccak256("frax.hop.action.mintRedeem.v1"))
    bytes4 internal constant MINT_REDEEM = 0xd71e9971;

    /// @dev lzCompose gas a spoke books for the Fraxtal hub when the message carries `MINT_REDEEM`.
    ///      Measured on a Fraxtal fork: the mint-redeemer alone costs ~155k and the legacy hub's full
    ///      compose (validation, conversion, lockbox send) ~750k against the 1,000,000 default budget.
    uint128 internal constant HUB_GAS_MINT_REDEEM = 1_500_000;

    /// @dev Gas the hub must still hold before it attempts a conversion on the compose path. A conversion that
    ///      fails with less could have been starved on purpose by whoever executed the compose, so the hub
    ///      reverts (retryable) instead of delivering unconverted. The conversion costs ~265k on a Fraxtal fork
    ///      (cold storage), so this leaves ~2.3x headroom; raise it if the mint-redeemer ever costs more.
    uint256 internal constant HUB_ACTION_MIN_GAS = 600_000;

    /// @dev A tagged send whose amount is zero after dust removal: the hub has nothing to convert.
    error ZeroActionAmount();

    function isMintRedeem(bytes memory _data) internal pure returns (bool) {
        return (_data.length == 4 || _data.length == 36) && bytes4(_data) == MINT_REDEEM;
    }

    /// @notice The minimum output the sender accepts, in the output token's local decimals. 0 for the bare tag.
    /// @dev Only meaningful when `isMintRedeem(_data)`.
    function minAmountOut(bytes memory _data) internal pure returns (uint256 minOut) {
        if (_data.length != 36) return 0;
        assembly {
            // skip the length word and the 4-byte tag
            minOut := mload(add(_data, 36))
        }
    }

    /// @notice Builds the tagged payload with a minimum output. The hub delivers the input token unconverted
    ///         when the conversion would pay out less than `_minAmountOut`.
    function encodeMintRedeem(uint256 _minAmountOut) internal pure returns (bytes memory) {
        return abi.encodePacked(MINT_REDEEM, _minAmountOut);
    }

    /// @dev Source-side check: a tagged send must carry something to convert.
    function checkAmount(bytes memory _data, uint256 _amountAfterDust) internal pure {
        if (_amountAfterDust == 0 && isMintRedeem(_data)) revert ZeroActionAmount();
    }

    /// @dev What leaves the hub after a tagged action is a plain OFT send: no compose gas and no data.
    ///      The source prices the hub leg with these instead of the tag, which `quoteHop` would treat as a
    ///      compose payload and book at least 400k gas for.
    function hubLeg(uint128 _dstGas, bytes memory _data) internal pure returns (uint128, bytes memory) {
        if (isMintRedeem(_data)) return (0, "");
        return (_dstGas, _data);
    }
}
