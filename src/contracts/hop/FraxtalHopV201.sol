// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import { IOAppComposer } from "@layerzerolabs/oapp-evm/contracts/oapp/interfaces/IOAppComposer.sol";
import { OFTComposeMsgCodec } from "@layerzerolabs/oft-evm/contracts/libs/OFTComposeMsgCodec.sol";
import { OptionsBuilder } from "@fraxfinance/layerzero-v2-upgradeable/oapp/contracts/oapp/libs/OptionsBuilder.sol";
import { SendParam, IOFT } from "@fraxfinance/layerzero-v2-upgradeable/oapp/contracts/oft/interfaces/IOFT.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import { HopV201, HopMessage } from "src/contracts/hop/HopV201.sol";
import { HopActions } from "src/contracts/libraries/HopActions.sol";
import { IHopActionModule } from "src/contracts/interfaces/IHopActionModule.sol";
import { IFraxtalHopV201 } from "src/contracts/interfaces/IFraxtalHopV201.sol";

// ====================================================================
// |     ______                   _______                             |
// |    / _____________ __  __   / ____(_____  ____ _____  ________   |
// |   / /_  / ___/ __ `| |/_/  / /_  / / __ \/ __ `/ __ \/ ___/ _ \  |
// |  / __/ / /  / /_/ _>  <   / __/ / / / / / /_/ / / / / /__/  __/  |
// | /_/   /_/   \__,_/_/|_|  /_/   /_/_/ /_/\__,_/_/ /_/\___/\___/   |
// |                                                                  |
// ====================================================================
// ========================= FraxtalHopV201 ===========================
// ====================================================================

/// @author Frax Finance: https://github.com/FraxFinance
contract FraxtalHopV201 is HopV201, IOAppComposer, IFraxtalHopV201 {
    event Hop(address oft, uint32 indexed srcEid, uint32 indexed dstEid, bytes32 indexed recipient, uint256 amount);

    error InvalidDestinationChain();
    error InvalidRemoteHop();

    /// @dev Hub-only state lives in its own namespace so `HopV2Storage`, shared with every spoke, never changes.
    struct FraxtalHopV201Storage {
        /// @dev Executes tagged `HopMessage.data` (see `HopActions`); zero disables every action
        address actionModule;
    }

    // keccak256(abi.encode(uint256(keccak256("frax.storage.FraxtalHopV201")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant FraxtalHopV201StorageLocation =
        0x082f264becc2542cd02d6f434db51b13ff6e3d25f7cc50107c0660951e19af00;

    function _getFraxtalHopV201Storage() private pure returns (FraxtalHopV201Storage storage $) {
        assembly {
            $.slot := FraxtalHopV201StorageLocation
        }
    }

    constructor() {
        _disableInitializers();
    }

    function initialize(
        uint32 _localEid,
        address _endpoint,
        uint32 _numDVNs,
        address _EXECUTOR,
        address _DVN,
        address _TREASURY,
        address[] memory _approvedOfts
    ) external initializer {
        __init_HopV201(_localEid, _endpoint, _numDVNs, _EXECUTOR, _DVN, _TREASURY, _approvedOfts);
    }

    // receive ETH
    receive() external payable {}

    // Admin

    /// @inheritdoc IFraxtalHopV201
    function setActionModule(address _module) external onlyRole(DEFAULT_ADMIN_ROLE) {
        _getFraxtalHopV201Storage().actionModule = _module;
        emit ActionModuleSet(_module);
    }

    /// @inheritdoc IFraxtalHopV201
    function actionModule() public view returns (address) {
        return _getFraxtalHopV201Storage().actionModule;
    }

    // Public methods

    function sendOFT(
        address _oft,
        uint32 _dstEid,
        bytes32 _recipient,
        uint256 _amountLD,
        uint128 _dstGas,
        bytes memory _data,
        address _refundTo
    ) public payable override {
        if (_dstEid != FRAXTAL_EID && remoteHop(_dstEid) == bytes32(0)) revert InvalidDestinationChain();

        super.sendOFT(_oft, _dstEid, _recipient, _amountLD, _dstGas, _data, _refundTo);
    }

    /// @notice Fee for a Fraxtal-originated send. A tagged action is priced on what actually leaves the hub:
    ///         the output OFT, as a plain send, since the hub clears `data` after converting.
    function quote(
        address _oft,
        uint32 _dstEid,
        bytes32 _recipient,
        uint256 _amount,
        uint128 _dstGas,
        bytes memory _data
    ) public view override returns (uint256) {
        if (HopActions.isMintRedeem(_data)) {
            HopActions.checkAmount(_data, removeDust(_oft, _amount));
            address module = actionModule();
            if (module == address(0)) revert ActionUnavailable();
            _oft = IHopActionModule(module).outputOft(HopActions.MINT_REDEEM, _oft);
            _data = "";
            _dstGas = 0;
        }
        return super.quote(_oft, _dstEid, _recipient, _amount, _dstGas, _data);
    }

    /// @notice Handles incoming composed messages from LayerZero.
    /// @dev Decodes the message payload to perform a token swap.
    ///      This method expects the encoded compose message to contain the swap amount and recipient address.
    /// @dev source: https://docs.layerzero.network/v2/developers/evm/protocol-gas-settings/options#lzcompose-option
    /// @param _oft The address of the originating OApp/Token.
    /// @param /*_guid*/ The globally unique identifier of the message
    /// @param _message The encoded message content in the format of the OFTComposeMsgCodec.
    /// @param /*Executor*/ Executor address
    /// @param /*Executor Data*/ Additional data for checking for a specific executor
    function lzCompose(
        address _oft,
        bytes32,
        /*_guid*/
        bytes calldata _message,
        address,
        /*Executor*/
        bytes calldata /*Executor Data*/
    ) external payable override {
        if (paused()) revert HopPaused();

        (bool isTrustedHopMessage, bool isDuplicateMessage) = _validateComposeMessage(_oft, _message);
        if (isDuplicateMessage) return;

        _composeRoute(_oft, _message, isTrustedHopMessage);
    }

    /// @dev Decode, sanitise, apply a tagged action and route. Split from `lzCompose` to keep each frame shallow
    ///      enough for non-via-IR builds.
    function _composeRoute(address _oft, bytes calldata _message, bool _isTrustedHopMessage) internal {
        // Extract the composed message from the delivered message using the MsgCodec
        HopMessage memory hopMessage = abi.decode(OFTComposeMsgCodec.composeMsg(_message), (HopMessage));
        uint256 amountLD = OFTComposeMsgCodec.amountLD(_message);

        // An untrusted hop message means that the composer on the source chain is not the RemoteHop.  When the composer
        // is not the RemoteHop, they can craft any arbitrary HopMessage.  In these cases, overwrite the srcEid and sender
        // to ensure the HopMessage data is legitimate when passed to IHopComposer.hopCompose().
        if (!_isTrustedHopMessage) {
            hopMessage.srcEid = OFTComposeMsgCodec.srcEid(_message);
            hopMessage.sender = OFTComposeMsgCodec.composeFrom(_message);
        }

        // Checked for every message, trusted or not: a spoke without the source-side check, or any other
        // composer, can deliver a recipient that narrows to address(0). Forwarding it would strand or burn the
        // funds on the destination, so refuse while they are still on the hub; the compose stays retryable.
        if (address(uint160(uint256(hopMessage.recipient))) == address(0)) revert ZeroRecipient();

        // Execute a tagged action (frxUSD <-> sfrxUSD) before routing; the result is forwarded as a plain send.
        // The tokens are already on the hub, so a conversion that cannot succeed delivers them unconverted.
        (_oft, amountLD, hopMessage) = _applyAction(_oft, amountLD, hopMessage, true);

        if (hopMessage.dstEid == FRAXTAL_EID) {
            _sendLocal({ _oft: _oft, _amount: amountLD, _hopMessage: hopMessage });
        } else {
            // A converted amount can carry dust below the OFT's shared decimals; it stays on the hub, so report
            // only what is sent.
            amountLD = removeDust(_oft, amountLD);
            _sendToDestination({
                _oft: _oft,
                _amountLD: amountLD,
                _isTrustedHopMessage: _isTrustedHopMessage,
                _hopMessage: hopMessage
            });
            emit Hop(_oft, hopMessage.srcEid, hopMessage.dstEid, hopMessage.recipient, amountLD);
        }
    }

    // internal methods

    /// @dev Fraxtal-originated sends get the same action hook as composed ones. The caller is present, so any
    ///      failure reverts the send instead of delivering unconverted.
    function _beforeRoute(
        address _oft,
        uint256 _amountLD,
        HopMessage memory _hopMessage
    ) internal override returns (address, uint256, HopMessage memory) {
        return _applyAction(_oft, _amountLD, _hopMessage, false);
    }

    /// @notice Runs one tagged conversion. External only so the compose path can run it under try/catch and roll
    ///         back every effect of a failed conversion; only the hub itself may call it.
    function executeAction(
        address _oft,
        uint256 _amountLD,
        uint256 _minAmountOut
    ) external returns (address oftOut, uint256 amountOut) {
        if (msg.sender != address(this)) revert NotSelf();
        return _convert(_oft, _amountLD, _minAmountOut);
    }

    /// @dev If `data` carries a known action tag, convert through the action module and clear the tag so the
    ///      final leg is a plain OFT send that any recipient, EOA included, can receive.
    ///      With `_deliverOnFailure` (the compose path, where the tokens already sit on the hub) a conversion that
    ///      fails for any reason other than an unset or paused module forwards the input OFT unconverted, so a
    ///      tag on an unsupported OFT, an empty amount, a short output or a redeemer error cannot strand funds.
    ///      An unset or paused module reverts instead: both are admin states, and LayerZero keeps the compose
    ///      replayable until the admin restores the module.
    function _applyAction(
        address _oft,
        uint256 _amountLD,
        HopMessage memory _hopMessage,
        bool _deliverOnFailure
    ) internal returns (address, uint256, HopMessage memory) {
        if (!HopActions.isMintRedeem(_hopMessage.data)) return (_oft, _amountLD, _hopMessage);

        uint256 minOut = HopActions.minAmountOut(_hopMessage.data);
        _hopMessage.data = "";
        _hopMessage.dstGas = 0;

        address oftOut;
        uint256 amountOut;
        if (_deliverOnFailure) {
            bool ok;
            (ok, oftOut, amountOut) = _tryConvert(_oft, _amountLD, minOut, _hopMessage);
            if (!ok) return (_oft, _amountLD, _hopMessage);
        } else {
            (oftOut, amountOut) = _convert(_oft, _amountLD, minOut);
        }

        _emitActionApplied(_oft, oftOut, _amountLD, amountOut, _hopMessage);
        return (oftOut, amountOut, _hopMessage);
    }

    /// @dev Converts through `executeAction` so a failure rolls back the approval, the pull and the conversion.
    function _tryConvert(
        address _oft,
        uint256 _amountLD,
        uint256 _minAmountOut,
        HopMessage memory _hopMessage
    ) internal returns (bool ok, address oftOut, uint256 amountOut) {
        address module = actionModule();
        if (module == address(0) || IHopActionModule(module).paused()) revert ActionUnavailable();

        // Anyone can execute a queued compose and pick its gas. A conversion starved of gas must not count as a
        // failed one, or a caller could force unconverted delivery, so below the floor revert (retryable) instead.
        // A gasleft() check after the call cannot tell: every frame of a nested out-of-gas keeps 1/64 of its gas.
        if (gasleft() < HopActions.HUB_ACTION_MIN_GAS) revert ActionOutOfGas();

        try this.executeAction(_oft, _amountLD, _minAmountOut) returns (address o, uint256 a) {
            return (true, o, a);
        } catch (bytes memory reason) {
            _emitActionSkipped(_oft, _amountLD, _minAmountOut, _hopMessage, reason);
            return (false, address(0), 0);
        }
    }

    /// @dev The conversion itself. The module's answer is trusted only after the hub sees the output on its own
    ///      balance and the output OFT is approved. `_minAmountOut` is checked against the converted amount,
    ///      before the dust removal of a cross-chain send.
    function _convert(
        address _oft,
        uint256 _amountLD,
        uint256 _minAmountOut
    ) internal returns (address oftOut, uint256 amountOut) {
        address module = actionModule();
        if (module == address(0)) revert ActionUnavailable();

        oftOut = IHopActionModule(module).outputOft(HopActions.MINT_REDEEM, _oft);
        if (!approvedOft(oftOut)) revert InvalidOFT();
        IERC20 tokenOut = IERC20(IOFT(oftOut).token());
        uint256 balanceBefore = tokenOut.balanceOf(address(this));

        SafeERC20.forceApprove(IERC20(IOFT(_oft).token()), module, _amountLD);
        address convertedOft;
        (convertedOft, amountOut) = IHopActionModule(module).convert(HopActions.MINT_REDEEM, _oft, _amountLD);
        if (convertedOft != oftOut || tokenOut.balanceOf(address(this)) < balanceBefore + amountOut) {
            revert ActionOutputMismatch();
        }
        if (amountOut < _minAmountOut) revert ActionOutputTooLow(amountOut, _minAmountOut);
    }

    /// @dev Split out to keep `_tryConvert` within the stack limit of non-via-IR builds.
    function _emitActionSkipped(
        address _oft,
        uint256 _amountLD,
        uint256 _minAmountOut,
        HopMessage memory _hopMessage,
        bytes memory _reason
    ) internal {
        emit ActionSkipped(
            HopActions.MINT_REDEEM,
            _oft,
            _amountLD,
            _minAmountOut,
            _hopMessage.srcEid,
            _hopMessage.dstEid,
            _hopMessage.recipient,
            _reason
        );
    }

    /// @dev Split out to keep `_applyAction` within the stack limit of non-via-IR builds.
    function _emitActionApplied(
        address _oftIn,
        address _oftOut,
        uint256 _amountIn,
        uint256 _amountOut,
        HopMessage memory _hopMessage
    ) internal {
        emit ActionApplied(
            HopActions.MINT_REDEEM,
            _oftIn,
            _oftOut,
            _amountIn,
            _amountOut,
            _hopMessage.srcEid,
            _hopMessage.dstEid,
            _hopMessage.recipient
        );
    }

    function _generateSendParam(
        uint256 _amountLD,
        HopMessage memory _hopMessage
    ) internal view override returns (SendParam memory sendParam) {
        sendParam.dstEid = _hopMessage.dstEid;
        sendParam.amountLD = _amountLD;
        sendParam.minAmountLD = _amountLD;

        if (_hopMessage.data.length == 0) {
            // There is no compose message to execute, therefore we know the recipeint should directly receive the tokens.
            sendParam.to = _hopMessage.recipient;
        } else {
            bytes32 to = remoteHop(_hopMessage.dstEid);

            // In sending from A => Fraxtal => B, A does not know if B has a remoteHop.
            // Therefore, revert on Fraxtal lzCompose() when there is no remoteHop to allow replays
            // rather than sending to address(0) on destination
            if (to == bytes32(0)) revert InvalidRemoteHop();
            sendParam.to = to;

            bytes memory options = OptionsBuilder.newOptions();
            options = OptionsBuilder.addExecutorLzComposeOption(options, 0, _hopMessage.dstGas, 0);
            sendParam.extraOptions = options;

            sendParam.composeMsg = abi.encode(_hopMessage);
        }
    }
}
