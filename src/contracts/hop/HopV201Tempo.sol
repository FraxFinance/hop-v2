// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import { AccessControlEnumerableUpgradeable } from "@openzeppelin/contracts-upgradeable/access/extensions/AccessControlEnumerableUpgradeable.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import { OFTComposeMsgCodec } from "@layerzerolabs/oft-evm/contracts/libs/OFTComposeMsgCodec.sol";
import { IMessagingComposer } from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/IMessagingComposer.sol";

import { ILayerZeroDVN } from "src/contracts/interfaces/ILayerZeroDVN.sol";
import { ILayerZeroTreasury } from "src/contracts/interfaces/ILayerZeroTreasury.sol";
import { IExecutor } from "src/contracts/interfaces/IExecutor.sol";

import { SendParam, MessagingFee, IOFT } from "@fraxfinance/layerzero-v2-upgradeable/oapp/contracts/oft/interfaces/IOFT.sol";
import { IOFT2 } from "src/contracts/interfaces/IOFT2.sol";
import { IHopV201, HopMessage, FeeMultipliers } from "src/contracts/interfaces/IHopV201.sol";
import { IHopComposer } from "src/contracts/interfaces/IHopComposer.sol";
import { HopActions } from "src/contracts/libraries/HopActions.sol";

// ====================================================================
// |     ______                   _______                             |
// |    / _____________ __  __   / ____(_____  ____ _____  ________   |
// |   / /_  / ___/ __ `| |/_/  / /_  / / __ \/ __ `/ __ \/ ___/ _ \  |
// |  / __/ / /  / /_/ _>  <   / __/ / / / / / /_/ / / / / /__/  __/  |
// | /_/   /_/   \__,_/_/|_|  /_/   /_/_/ /_/\__,_/_/ /_/\___/\___/   |
// |                                                                  |
// ====================================================================
// =========================== HopV201Tempo ===========================
// ====================================================================

/// @title HopV201Tempo
/// @notice Tempo-flavored sibling of `HopV201`. Behaviorally identical to `HopV201`
///         (DEFAULT_ADMIN_ROLE-gated `recoverERC20`, no unbounded `recover()`), with two
///         deliberate divergences for Tempo:
///
///         1. `recoverETH` is intentionally not implemented. Tempo settles all fees in TIP20 /
///            ERC20 via EndpointV2Alt, so the contract has no native ETH surface to recover.
///
///         2. `sendOFT(...)`, `quote(...)`, and `_sendToDestination(...)` are `virtual`
///            and `_getHopV2Storage()` is `internal`, so `RemoteHopV201Tempo` can override
///            the OFT-Alt fee plumbing without changing `HopV201`'s behaviour on the
///            other chains.
///
///         Storage layout reuses the existing ERC-7201 slot
///         (`keccak256(abi.encode(uint256(keccak256("frax.storage.HopV2")) - 1)) & ~bytes32(uint256(0xff))`),
///         so a proxy that previously delegated to a HopV2-derived implementation can be
///         upgraded to a HopV201Tempo-derived implementation in place.
/// @author Frax Finance: https://github.com/FraxFinance
contract HopV201Tempo is AccessControlEnumerableUpgradeable, IHopV201 {
    uint32 internal constant FRAXTAL_EID = 30_255;
    /// @dev keccak256("PAUSER_ROLE")
    bytes32 public constant PAUSER_ROLE = 0x65d7a28e3265b37a6474929f336521b332c1681b933f6cb9f3376673440d862a;
    /// @dev 10_000 = 100% (1x), 1 = 0.01%
    uint256 internal constant BPS = 10_000;

    struct HopV2Storage {
        /// @dev EID of this chain
        uint32 localEid;
        /// @dev LZ endpoint on this chain
        address endpoint;
        /// @dev Admin-controlled boolean to pause hops
        bool paused;
        /// @dev Mapping to validate only trusted OFTs
        mapping(address oft => bool isApproved) approvedOft;
        /// @dev Mapping to track messages to prevent replays / duplicate messages
        mapping(bytes32 message => bool isProcessed) messageProcessed;
        /// @dev Mapping to track the Hop on a remote chain
        mapping(uint32 eid => bytes32 hop) remoteHop;
        /// @dev number of DVNs used to verify a message
        uint32 numDVNs;
        /// @dev Hop fee charged to users to use the Hop service
        uint256 hopFee; // 10_000 based so 1 = 0.01%
        /// @dev Configuration of executor options by chain EID
        mapping(uint32 eid => bytes options) executorOptions;
        /// @dev Address of LZ executor
        address EXECUTOR;
        /// @dev Address of LZ DVN
        address DVN;
        /// @dev Address of LZ treasury
        address TREASURY;
        /// @dev Multipliers applied to the quoteHop fee components per remote EID (10_000 = 1x, 0 = unset = 1x)
        mapping(uint32 eid => FeeMultipliers multipliers) feeMultipliers;
    }

    // keccak256(abi.encode(uint256(keccak256("frax.storage.HopV2")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 internal constant HopV2StorageLocation = 0x6f2b5e4a4e4e1ee6e84aeabd150e6bcb39c4b05494d47809c3cd3d998f859100;

    function _getHopV2Storage() internal pure returns (HopV2Storage storage $) {
        assembly {
            $.slot := HopV2StorageLocation
        }
    }

    event SendOFT(address oft, address indexed sender, uint32 indexed dstEid, bytes32 indexed to, uint256 amount);
    event MessageHash(address oft, uint32 indexed srcEid, uint64 indexed nonce, bytes32 indexed composeFrom);
    event RecoveredERC20(address token, uint256 amount);
    event RecoveredETH(uint256 amount);

    error InvalidOFT();
    error ZeroRecipient();
    error ZeroRefundAddress();
    error HopPaused();
    error NotEndpoint();
    error NotAuthorized();
    error InsufficientFee();
    error RefundFailed();
    error RecoverFailed();
    error LengthMismatch();
    error ComposeNotPending();
    error NotImplemented();

    modifier onlyAuthorized() {
        if (!(hasRole(DEFAULT_ADMIN_ROLE, msg.sender) || hasRole(PAUSER_ROLE, msg.sender))) {
            revert NotAuthorized();
        }
        _;
    }

    constructor() {
        _disableInitializers();
    }

    function version() external pure returns (string memory) {
        return "2.1.0";
    }

    function __init_HopV201(
        uint32 _localEid,
        address _endpoint,
        uint32 _numDVNs,
        address _EXECUTOR,
        address _DVN,
        address _TREASURY,
        address[] memory _approvedOfts
    ) internal onlyInitializing {
        _grantRole(DEFAULT_ADMIN_ROLE, msg.sender);

        HopV2Storage storage $ = _getHopV2Storage();
        $.localEid = _localEid;
        $.endpoint = _endpoint;
        for (uint256 i = 0; i < _approvedOfts.length; i++) {
            $.approvedOft[_approvedOfts[i]] = true;
        }
        $.numDVNs = _numDVNs;
        $.EXECUTOR = _EXECUTOR;
        $.DVN = _DVN;
        $.TREASURY = _TREASURY;
    }

    // Public methods

    /// @notice Send an OFT to a destination without encoded data
    /// @param _oft Address of OFT
    /// @param _dstEid Destination EID
    /// @param _recipient bytes32 representation of recipient
    /// @param _amountLD Amount of OFT to send
    function sendOFT(address _oft, uint32 _dstEid, bytes32 _recipient, uint256 _amountLD) external payable {
        sendOFT(_oft, _dstEid, _recipient, _amountLD, 0, "");
    }

    /// @notice Send an OFT to a destination with encoded data; excess native fee is refunded to the caller
    /// @dev Check the FraxtalHopV2.remoteHop(_dstEid) to ensure the destination chain is supported.  If the destination
    ///      is not supported, tokens/messages would be stuck on Fraxtal and require a team intervention to recover.
    /// @param _oft Address of OFT
    /// @param _dstEid Destination EID
    /// @param _recipient bytes32 representation of recipient
    /// @param _amountLD Amount of OFT to send
    /// @param _dstGas Gas forwarded to the composer on the destination
    /// @param _data Encoded data to pass
    function sendOFT(
        address _oft,
        uint32 _dstEid,
        bytes32 _recipient,
        uint256 _amountLD,
        uint128 _dstGas,
        bytes memory _data
    ) public payable virtual {
        sendOFT(_oft, _dstEid, _recipient, _amountLD, _dstGas, _data, msg.sender);
    }

    /// @notice Send an OFT to a destination with encoded data and an explicit refund address
    /// @dev Lets a contract acting for a user (a composer's proxy, a router) name the user as both `_recipient`
    ///      and `_refundTo`, so neither the tokens nor the unspent fee land on the proxy.
    /// @param _refundTo Receives whatever fee the send does not consume (TIP20 on Tempo)
    function sendOFT(
        address _oft,
        uint32 _dstEid,
        bytes32 _recipient,
        uint256 _amountLD,
        uint128 _dstGas,
        bytes memory _data,
        address _refundTo
    ) public payable virtual {
        // Reject a recipient that truncates to the zero address: the send would be
        // accepted here and then burn or strand the tokens on the destination, where
        // only an admin could recover them. Checked on the narrowed address so a
        // bytes32 with non-zero upper bits is caught too, and before any token is
        // pulled so the caller keeps their funds.
        if (address(uint160(uint256(_recipient))) == address(0)) revert ZeroRecipient();
        if (_refundTo == address(0)) revert ZeroRefundAddress();
        HopV2Storage storage $ = _getHopV2Storage();
        if ($.paused) revert HopPaused();
        if (!$.approvedOft[_oft]) revert InvalidOFT();

        // generate hop message (built in a helper so the seven-argument frame stays within the legacy stack limit)
        HopMessage memory hopMessage = _buildHopMessage(_dstEid, _recipient, _dstGas, _data);

        // Transfer the OFT token to the hop. Clean off dust for the sender that would otherwise be lost through LZ.
        _amountLD = removeDust(_oft, _amountLD);
        HopActions.checkAmount(_data, _amountLD);
        if (_amountLD > 0) SafeERC20.safeTransferFrom(IERC20(IOFT(_oft).token()), msg.sender, address(this), _amountLD);

        uint256 sendFee;
        if (_dstEid == $.localEid && !HopActions.isMintRedeem(_data)) {
            // Sending from src => src - no LZ send needed (sendFee remains 0); a tagged action travels via Fraxtal
            _sendLocal({ _oft: _oft, _amount: _amountLD, _hopMessage: hopMessage });
        } else {
            sendFee = _sendToDestination({
                _oft: _oft,
                _amountLD: _amountLD,
                _isTrustedHopMessage: true,
                _hopMessage: hopMessage
            });
        }

        // Validate the msg.value
        _handleMsgValue(sendFee, _refundTo);

        emit SendOFT(_oft, msg.sender, _dstEid, _recipient, _amountLD);
    }

    // Helper functions

    /// @notice Get the gas cost estimate of going from this chain to a destination chain
    /// @param _oft Address of OFT to send
    /// @param _dstEid Destination EID
    /// @param _recipient Address of recipient upon destination
    /// @param _amount Amount to transfer (dust will be removed)
    /// @param _dstGas Amount of gas to forward to the destination
    /// @param _data Encoded data to pass to the destination
    function quote(
        address _oft,
        uint32 _dstEid,
        bytes32 _recipient,
        uint256 _amount,
        uint128 _dstGas,
        bytes memory _data
    ) public view virtual returns (uint256) {
        // Same recipient check as sendOFT, so the quote and the send agree on this input.
        if (address(uint160(uint256(_recipient))) == address(0)) revert ZeroRecipient();
        uint32 localEid_ = localEid();
        if (_dstEid == localEid_ && !HopActions.isMintRedeem(_data)) return 0;
        HopActions.checkAmount(_data, removeDust(_oft, _amount));

        // generate hop message
        HopMessage memory hopMessage = HopMessage({
            srcEid: localEid_,
            dstEid: _dstEid,
            dstGas: _dstGas,
            sender: bytes32(uint256(uint160(msg.sender))),
            recipient: _recipient,
            data: _data
        });

        SendParam memory sendParam = _generateSendParam({
            _amountLD: removeDust(_oft, _amount),
            _hopMessage: hopMessage
        });
        MessagingFee memory fee = IOFT(_oft).quoteSend(sendParam, false);
        return fee.nativeFee + _quoteHubLeg(_dstEid, _dstGas, _data);
    }

    /// @notice Get a gas cost estimate of executing a hop on Fraxtal to a destination chain
    /// @param _dstEid Destination EID
    /// @param _dstGas Amount of gas to forward to the destination
    /// @param _data Encoded data to pass to the destination
    function quoteHop(
        uint32 _dstEid,
        uint128 _dstGas,
        bytes memory _data
    ) public view override returns (uint256 finalFee) {
        HopV2Storage storage $ = _getHopV2Storage();
        FeeMultipliers memory multipliers = $.feeMultipliers[_dstEid];

        uint256 dvnFee = ILayerZeroDVN($.DVN).getFee(_dstEid, 5, address(this), "");
        if (multipliers.dvn != 0) dvnFee = (dvnFee * multipliers.dvn) / BPS;
        bytes memory options = $.executorOptions[_dstEid];
        if (options.length == 0) options = hex"01001101000000000000000000000000000493E0";
        if (_data.length != 0) {
            if (_dstGas < 400_000) _dstGas = 400_000;
            options = abi.encodePacked(options, hex"010013030000", _dstGas);
        }
        // msg length = OFTCore._buildMsgAndOptions() =>
        //                OFTMsgCodec.encode() =>
        //                  abi.encodePacked(_sendTo, _amountShared, addressToBytes32(msg.sender), _composeMsg)
        // _sendTo = 32, _amountShared = 8 (uint64), addressToBytes32(msg.sender) = 32,
        // _composeMsg = 288 (abi.encode(HopMessage(0,0,0,bytes32(0),bytes32(0),new bytes(1)))) + _data.length
        // total = 32 + 8 + 32 + 288 + _data.length = 360 + _data.length
        uint256 executorFee = IExecutor($.EXECUTOR).getFee(_dstEid, address(this), 360 + _data.length, options);
        if (multipliers.executor != 0) executorFee = (executorFee * multipliers.executor) / BPS;
        uint256 totalFee = dvnFee * $.numDVNs + executorFee;
        uint256 treasuryFee = ILayerZeroTreasury($.TREASURY).getFee(address(this), _dstEid, totalFee, false);
        if (multipliers.treasury != 0) treasuryFee = (treasuryFee * multipliers.treasury) / BPS;
        finalFee = totalFee + treasuryFee;
        finalFee = (finalFee * (BPS + $.hopFee)) / BPS;
    }

    /// @notice Remove the dust amount of OFT so that the message passed is the message received
    function removeDust(address oft, uint256 _amountLD) public view returns (uint256) {
        uint256 decimalConversionRate = IOFT2(oft).decimalConversionRate();
        return (_amountLD / decimalConversionRate) * decimalConversionRate;
    }

    // internal methods

    /// @dev Fee for the hub's leg to `_dstEid`, charged on the source. Zero when the hub is the source or the
    ///      destination. A tagged action leaves the hub as a plain send, so it is priced without compose gas.
    function _quoteHubLeg(uint32 _dstEid, uint128 _dstGas, bytes memory _data) internal view returns (uint256) {
        if (_dstEid == FRAXTAL_EID || localEid() == FRAXTAL_EID) return 0;
        (_dstGas, _data) = HopActions.hubLeg(_dstGas, _data);
        return quoteHop(_dstEid, _dstGas, _data);
    }

    /// @dev Send the OFT and execute hopCompose on this chain (locally)
    function _sendLocal(address _oft, uint256 _amount, HopMessage memory _hopMessage) internal {
        address recipient = address(uint160(uint256(_hopMessage.recipient)));
        if (_amount > 0) SafeERC20.safeTransfer(IERC20(IOFT(_oft).token()), recipient, _amount);

        if (_hopMessage.data.length != 0) {
            IHopComposer(recipient).hopCompose({
                _srcEid: _hopMessage.srcEid,
                _sender: _hopMessage.sender,
                _oft: _oft,
                _amount: _amount,
                _data: _hopMessage.data
            });
        }
    }

    /// @dev Send the OFT to execute hopCompose on a destination chain
    function _sendToDestination(
        address _oft,
        uint256 _amountLD,
        bool _isTrustedHopMessage,
        HopMessage memory _hopMessage
    ) internal virtual returns (uint256) {
        // generate sendParam
        SendParam memory sendParam = _generateSendParam({
            _amountLD: removeDust(_oft, _amountLD),
            _hopMessage: _hopMessage
        });

        MessagingFee memory fee;
        if (_isTrustedHopMessage) {
            // Executes in:
            // - sendOFT()
            // - Fraxtal lzCompose() when remote hop is sender
            fee = IOFT(_oft).quoteSend(sendParam, false);
        } else {
            // Executes when:
            // - Fraxtal lzCompose() from unregistered sender
            fee.nativeFee = msg.value;
        }

        // Send the OFT to the recipient
        if (_amountLD > 0) SafeERC20.forceApprove(IERC20(IOFT(_oft).token()), _oft, _amountLD);
        IOFT(_oft).send{ value: fee.nativeFee }(sendParam, fee, address(this));

        // Return the total amount charged in the send. On fraxtal, this is only the native fee as there is no hop needed.
        return fee.nativeFee + _quoteHubLeg(_hopMessage.dstEid, _hopMessage.dstGas, _hopMessage.data);
    }

    /// @dev Check the incoming message integrity
    function _validateComposeMessage(
        address _oft,
        bytes calldata _message
    ) internal returns (bool isTrustedHopMessage, bool isDuplicateMessage) {
        HopV2Storage storage $ = _getHopV2Storage();

        if (msg.sender != $.endpoint) revert NotEndpoint();
        if ($.paused) revert HopPaused();
        if (!$.approvedOft[_oft]) revert InvalidOFT();

        // Decode message
        uint32 srcEid = OFTComposeMsgCodec.srcEid(_message);
        bytes32 composeFrom = OFTComposeMsgCodec.composeFrom(_message);
        uint64 nonce = OFTComposeMsgCodec.nonce(_message);

        // Encode the unique message data to prevent replays
        bytes32 messageHash = keccak256(abi.encode(_oft, srcEid, nonce, composeFrom));

        // True if the composer is a registered RemoteHop, otherwise false
        isTrustedHopMessage = $.remoteHop[srcEid] == composeFrom;

        if ($.messageProcessed[messageHash]) {
            // The message is a duplicate, we end execution early
            return (isTrustedHopMessage, true);
        } else {
            // We process the message and continue execution
            $.messageProcessed[messageHash] = true;
            emit MessageHash(_oft, srcEid, nonce, composeFrom);
            return (isTrustedHopMessage, false);
        }
    }

    /// @dev Builds the message for a send originating here. Separate from `sendOFT` so the struct literal's
    ///      temporaries do not sit on top of the seven-argument frame in non-via-IR builds.
    function _buildHopMessage(
        uint32 _dstEid,
        bytes32 _recipient,
        uint128 _dstGas,
        bytes memory _data
    ) internal view returns (HopMessage memory) {
        return
            HopMessage({
                srcEid: localEid(),
                dstEid: _dstEid,
                dstGas: _dstGas,
                sender: bytes32(uint256(uint160(msg.sender))),
                recipient: _recipient,
                data: _data
            });
    }

    /// @dev Check the msg value of the tx and return the excess to `_refundTo`
    function _handleMsgValue(uint256 _sendFee, address _refundTo) internal {
        if (msg.value < _sendFee) {
            revert InsufficientFee();
        } else if (msg.value > _sendFee) {
            // refund redundant fee
            (bool success, ) = payable(_refundTo).call{ value: msg.value - _sendFee }("");
            if (!success) revert RefundFailed();
        }
    }

    // Admin functions
    function pauseOn() external onlyAuthorized {
        _getHopV2Storage().paused = true;
    }

    function pauseOff() external onlyRole(DEFAULT_ADMIN_ROLE) {
        _getHopV2Storage().paused = false;
    }

    function setApprovedOft(address _oft, bool _isApproved) external onlyRole(DEFAULT_ADMIN_ROLE) {
        _getHopV2Storage().approvedOft[_oft] = _isApproved;
    }

    function setRemoteHop(uint32 _eid, address _remoteHop) external onlyRole(DEFAULT_ADMIN_ROLE) {
        _setRemoteHop(_eid, bytes32(uint256(uint160(_remoteHop))));
    }

    function setRemoteHop(uint32 _eid, bytes32 _remoteHop) external onlyRole(DEFAULT_ADMIN_ROLE) {
        _setRemoteHop(_eid, _remoteHop);
    }

    function _setRemoteHop(uint32 _eid, bytes32 _remoteHop) internal {
        _getHopV2Storage().remoteHop[_eid] = _remoteHop;
    }

    function setNumDVNs(uint32 _numDVNs) public onlyRole(DEFAULT_ADMIN_ROLE) {
        _getHopV2Storage().numDVNs = _numDVNs;
    }

    function setHopFee(uint256 _hopFee) public onlyRole(DEFAULT_ADMIN_ROLE) {
        _getHopV2Storage().hopFee = _hopFee;
    }

    /// @notice Set the multipliers applied to the DVN, executor and treasury fees in quoteHop for a remote EID
    /// @dev 10_000 based so 10_000 = 1x; 0 = unset = 1x
    function setFeeMultipliers(
        uint32 _eid,
        uint64 _dvn,
        uint64 _executor,
        uint64 _treasury
    ) public onlyRole(DEFAULT_ADMIN_ROLE) {
        HopV2Storage storage $ = _getHopV2Storage();
        $.feeMultipliers[_eid] = FeeMultipliers({ dvn: _dvn, executor: _executor, treasury: _treasury });
    }

    /// @notice Set the quoteHop fee multipliers for multiple remote EIDs at once
    /// @dev 10_000 based so 10_000 = 1x; 0 = unset = 1x
    function setFeeMultipliersBatch(
        uint32[] calldata _eids,
        FeeMultipliers[] calldata _multipliers
    ) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (_eids.length != _multipliers.length) revert LengthMismatch();
        HopV2Storage storage $ = _getHopV2Storage();
        for (uint256 i = 0; i < _eids.length; i++) {
            $.feeMultipliers[_eids[i]] = _multipliers[i];
        }
    }

    function setExecutorOptions(uint32 eid, bytes memory _options) public onlyRole(DEFAULT_ADMIN_ROLE) {
        _getHopV2Storage().executorOptions[eid] = _options;
    }

    /// @param _tokenAddress The token to recover
    /// @param _tokenAmount The amount to recover
    function recoverERC20(address _tokenAddress, uint256 _tokenAmount) external onlyRole(DEFAULT_ADMIN_ROLE) {
        // Recovered tokens are always sent to the caller
        SafeERC20.safeTransfer(IERC20(_tokenAddress), msg.sender, _tokenAmount);
        emit RecoveredERC20(_tokenAddress, _tokenAmount);
    }

    /// @dev not implemented
    function recoverETH(uint256) external pure override {
        revert NotImplemented();
    }

    /// @notice Retire a compose that is still queued at the endpoint for this hop: its later execution
    ///         returns early without moving funds. Use it before recovering the principal of a compose
    ///         that can never succeed, so the recovered funds cannot also be paid out.
    /// @dev `_message` must be the exact bytes the endpoint holds as pending for (`_oft`, this hop, `_guid`,
    ///      `_index`), and the replay key is derived from it. A compose that was never queued or has already
    ///      been delivered reverts `ComposeNotPending`, so a mark cannot pre-empt a future message.
    /// @param _oft OFT that queued the compose (the endpoint's `from`)
    /// @param _guid LayerZero GUID of the message
    /// @param _index Compose index of the message
    /// @param _message Composed message as queued (`OFTComposeMsgCodec` format)
    function setMessageProcessed(
        address _oft,
        bytes32 _guid,
        uint16 _index,
        bytes calldata _message
    ) external onlyRole(DEFAULT_ADMIN_ROLE) {
        HopV2Storage storage $ = _getHopV2Storage();
        if (IMessagingComposer($.endpoint).composeQueue(_oft, address(this), _guid, _index) != keccak256(_message)) {
            revert ComposeNotPending();
        }

        uint32 srcEid = OFTComposeMsgCodec.srcEid(_message);
        uint64 nonce = OFTComposeMsgCodec.nonce(_message);
        bytes32 composeFrom = OFTComposeMsgCodec.composeFrom(_message);
        $.messageProcessed[keccak256(abi.encode(_oft, srcEid, nonce, composeFrom))] = true;
        emit MessageHash(_oft, srcEid, nonce, composeFrom);
    }

    // Storage views
    function localEid() public view returns (uint32) {
        return _getHopV2Storage().localEid;
    }

    function endpoint() external view returns (address) {
        return _getHopV2Storage().endpoint;
    }

    function paused() public view returns (bool) {
        return _getHopV2Storage().paused;
    }

    function approvedOft(address oft) external view returns (bool isApproved) {
        return _getHopV2Storage().approvedOft[oft];
    }

    function messageProcessed(bytes32 message) external view returns (bool isProcessed) {
        return _getHopV2Storage().messageProcessed[message];
    }

    function remoteHop(uint32 eid) public view returns (bytes32 hop) {
        return _getHopV2Storage().remoteHop[eid];
    }

    function numDVNs() external view returns (uint32) {
        return _getHopV2Storage().numDVNs;
    }

    function hopFee() external view returns (uint256) {
        return _getHopV2Storage().hopFee;
    }

    function feeMultipliers(uint32 eid) external view returns (FeeMultipliers memory) {
        HopV2Storage storage $ = _getHopV2Storage();
        return $.feeMultipliers[eid];
    }

    function executorOptions(uint32 eid) external view returns (bytes memory) {
        return _getHopV2Storage().executorOptions[eid];
    }

    function EXECUTOR() external view returns (address) {
        return _getHopV2Storage().EXECUTOR;
    }

    function DVN() external view returns (address) {
        return _getHopV2Storage().DVN;
    }

    function TREASURY() external view returns (address) {
        return _getHopV2Storage().TREASURY;
    }

    // virtual functions to override
    function _generateSendParam(
        uint256 _amountLD,
        HopMessage memory _hopMessage
    ) internal view virtual returns (SendParam memory) {}
}
