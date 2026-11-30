// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.19;

import "frax-std/FraxTest.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { OFTComposeMsgCodec } from "@layerzerolabs/oft-evm/contracts/libs/OFTComposeMsgCodec.sol";
import { FraxtalHopV201 } from "src/contracts/hop/FraxtalHopV201.sol";
import { RemoteHopV201 } from "src/contracts/hop/RemoteHopV201.sol";
import { HopV201 } from "src/contracts/hop/HopV201.sol";
import { HopMessage } from "src/contracts/interfaces/IHopV201.sol";
import { IHopComposer } from "src/contracts/interfaces/IHopComposer.sol";

/// @dev Records what the hop delivered, including the compose value.
contract PayableComposer {
    uint256 public lastValue;
    uint256 public lastAmount;
    uint32 public lastSrcEid;
    bytes32 public lastSender;

    function hopCompose(uint32 _srcEid, bytes32 _sender, address, uint256 _amount, bytes memory) external payable {
        lastValue = msg.value;
        lastAmount = _amount;
        lastSrcEid = _srcEid;
        lastSender = _sender;
    }
}

/// @dev A composer written against the current, non-payable IHopComposer.
contract NonPayableComposer is IHopComposer {
    uint256 public calls;

    function hopCompose(uint32, bytes32, address, uint256, bytes memory) external {
        ++calls;
    }
}

interface IProxyAdmin {
    function owner() external view returns (address);
    function upgradeAndCall(address proxy, address implementation, bytes memory data) external payable;
}

abstract contract ComposeValueForkBase is FraxTest {
    uint32 internal constant FRAXTAL_EID = 30_255;
    uint32 internal constant ETHEREUM_EID = 30_101;
    uint32 internal constant BASE_EID = 30_184;
    bytes32 internal constant PACKET_SENT = keccak256("PacketSent(bytes,bytes,address)");

    /// @dev Upgrades a live hop proxy in place through its ProxyAdmin, as the multisig would.
    function _upgrade(address _proxy, address _implementation) internal {
        IProxyAdmin admin = IProxyAdmin(address(uint160(uint256(vm.load(_proxy, ADMIN_SLOT)))));
        vm.prank(admin.owner());
        admin.upgradeAndCall(_proxy, _implementation, "");
        assertEq(HopV201(payable(_proxy)).version(), "2.0.3", "upgraded");
    }

    function _composeMessage(
        uint32 _srcEid,
        uint32 _dstEid,
        bytes32 _composeFrom,
        address _recipient,
        bytes memory _data,
        uint256 _amount,
        uint64 _nonce
    ) internal pure returns (bytes memory) {
        bytes memory hopMessage = abi.encode(
            HopMessage({
                srcEid: _srcEid,
                dstEid: _dstEid,
                dstGas: 400_000,
                sender: bytes32(uint256(uint160(address(0xA11CE)))),
                recipient: bytes32(uint256(uint160(_recipient))),
                data: _data
            })
        );
        return OFTComposeMsgCodec.encode(_nonce, _srcEid, _amount, abi.encodePacked(_composeFrom, hopMessage));
    }

    /// @dev Options of the last PacketSent the endpoint emitted.
    function _sentOptions() internal returns (bytes memory options) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = logs.length; i > 0; --i) {
            if (logs[i - 1].topics[0] == PACKET_SENT) {
                (, options, ) = abi.decode(logs[i - 1].data, (bytes, bytes, address));
                return options;
            }
        }
        revert("no PacketSent");
    }

    function _contains(bytes memory _haystack, bytes memory _needle) internal pure returns (bool) {
        if (_needle.length > _haystack.length) return false;
        for (uint256 i; i <= _haystack.length - _needle.length; ++i) {
            bool found = true;
            for (uint256 j; j < _needle.length; ++j) {
                if (_haystack[i + j] != _needle[j]) {
                    found = false;
                    break;
                }
            }
            if (found) return true;
        }
        return false;
    }
}

/// @dev The live Fraxtal hub, upgraded in place.
contract FraxtalHopComposeValueForkTest is ComposeValueForkBase {
    FraxtalHopV201 internal hub = FraxtalHopV201(payable(0x00000000e18aFc20Afe54d4B2C8688bB60c06B36));
    address internal constant FRXUSD_OFT = 0x96A394058E2b84A89bac9667B19661Ed003cF5D4;
    address internal constant FRXUSD = 0xFc00000000000000000000000000000000000001;

    PayableComposer internal composer;
    NonPayableComposer internal legacy;
    address internal endpoint;
    bytes32 internal ethereumHop;

    function setUp() public {
        vm.createSelectFork(vm.envString("FRAXTAL_MAINNET_URL"));
        _upgrade(address(hub), address(new FraxtalHopV201()));
        composer = new PayableComposer();
        legacy = new NonPayableComposer();
        endpoint = hub.endpoint();
        ethereumHop = hub.remoteHop(ETHEREUM_EID);
        deal(endpoint, 100 ether);
    }

    /// @dev Ethereum -> Fraxtal: the compose value the executor delivers reaches the composer, and the hub's own
    ///      balance is untouched.
    function test_lzCompose_forwardsValueToComposer() public {
        deal(FRXUSD, address(hub), IERC20(FRXUSD).balanceOf(address(hub)) + 100e18);
        uint256 hubNative = address(hub).balance;
        bytes memory message = _composeMessage(
            ETHEREUM_EID,
            FRAXTAL_EID,
            ethereumHop,
            address(composer),
            hex"01",
            100e18,
            1
        );

        vm.prank(endpoint);
        hub.lzCompose{ value: 7 ether }(FRXUSD_OFT, bytes32(0), message, address(0), "");

        assertEq(composer.lastValue(), 7 ether, "value delivered");
        assertEq(composer.lastAmount(), 100e18, "tokens delivered");
        assertEq(composer.lastSrcEid(), ETHEREUM_EID, "trusted srcEid kept");
        assertEq(address(hub).balance, hubNative, "hub float untouched");
    }

    /// @dev Value to a composer that is not payable reverts, so the compose stays retryable at the endpoint.
    function test_lzCompose_valueToNonPayableComposer_staysRetryable() public {
        deal(FRXUSD, address(hub), IERC20(FRXUSD).balanceOf(address(hub)) + 1e18);
        bytes memory message = _composeMessage(
            ETHEREUM_EID,
            FRAXTAL_EID,
            ethereumHop,
            address(legacy),
            hex"01",
            1e18,
            2
        );

        vm.prank(endpoint);
        vm.expectRevert();
        hub.lzCompose{ value: 1 ether }(FRXUSD_OFT, bytes32(0), message, address(0), "");

        bytes32 hash = keccak256(abi.encode(FRXUSD_OFT, ETHEREUM_EID, uint64(2), ethereumHop));
        assertFalse(hub.messageProcessed(hash), "not marked processed");
    }

    /// @dev Without value, existing non-payable composers are called exactly as before the upgrade.
    function test_lzCompose_noValue_nonPayableComposerUnchanged() public {
        deal(FRXUSD, address(hub), IERC20(FRXUSD).balanceOf(address(hub)) + 1e18);
        bytes memory message = _composeMessage(
            ETHEREUM_EID,
            FRAXTAL_EID,
            ethereumHop,
            address(legacy),
            hex"01",
            1e18,
            3
        );

        vm.prank(endpoint);
        hub.lzCompose(FRXUSD_OFT, bytes32(0), message, address(0), "");

        assertEq(legacy.calls(), 1, "legacy composer called");
    }

    /// @dev A local send forwards exactly the compose value and refunds the rest of msg.value.
    function test_sendLocal_forwardsComposeValue() public {
        address user = makeAddr("user");
        deal(FRXUSD, user, 10e18);
        deal(user, 2 ether);
        vm.startPrank(user);
        IERC20(FRXUSD).approve(address(hub), 10e18);
        assertEq(
            hub.quoteWithComposeValue(FRXUSD_OFT, FRAXTAL_EID, _b32(address(composer)), 10e18, 0, hex"01", 1 ether),
            1 ether,
            "local quote is the value"
        );

        vm.expectRevert(HopV201.InsufficientFee.selector);
        hub.sendOFTWithComposeValue{ value: 0.5 ether }(
            FRXUSD_OFT,
            FRAXTAL_EID,
            _b32(address(composer)),
            10e18,
            0,
            hex"01",
            1 ether
        );

        hub.sendOFTWithComposeValue{ value: 1.5 ether }(
            FRXUSD_OFT,
            FRAXTAL_EID,
            _b32(address(composer)),
            10e18,
            0,
            hex"01",
            1 ether
        );
        vm.stopPrank();

        assertEq(composer.lastValue(), 1 ether, "value forwarded");
        assertEq(user.balance, 1 ether, "excess refunded");
    }

    /// @dev Fraxtal -> Base: the value is priced into the quote and written into the compose option.
    function test_toRemote_valueInQuoteAndOptions() public {
        uint128 value = 0.001 ether;
        uint128 dstGas = 500_000;
        bytes32 to = _b32(address(composer));
        uint256 plain = hub.quote(FRXUSD_OFT, BASE_EID, to, 10e18, dstGas, hex"01");
        uint256 withValue = hub.quoteWithComposeValue(FRXUSD_OFT, BASE_EID, to, 10e18, dstGas, hex"01", value);
        assertGt(withValue, plain, "value is charged");

        address user = makeAddr("user");
        deal(FRXUSD, user, 10e18);
        deal(user, withValue);
        vm.startPrank(user);
        IERC20(FRXUSD).approve(address(hub), 10e18);

        vm.expectRevert(HopV201.InsufficientFee.selector);
        hub.sendOFTWithComposeValue{ value: plain }(FRXUSD_OFT, BASE_EID, to, 10e18, dstGas, hex"01", value);

        vm.recordLogs();
        hub.sendOFTWithComposeValue{ value: withValue }(FRXUSD_OFT, BASE_EID, to, 10e18, dstGas, hex"01", value);
        vm.stopPrank();

        // compose option body: index 0, gas, value
        assertTrue(_contains(_sentOptions(), abi.encodePacked(uint16(0), dstGas, value)), "value in compose option");
    }

    function test_valueWithoutData_reverts() public {
        vm.expectRevert(HopV201.ComposeValueUnsupported.selector);
        hub.quoteWithComposeValue(FRXUSD_OFT, BASE_EID, _b32(address(composer)), 1e18, 0, "", 1);
    }

    function _b32(address _a) internal pure returns (bytes32) {
        return bytes32(uint256(uint160(_a)));
    }
}

/// @dev The live Ethereum remote hop, upgraded in place.
contract RemoteHopComposeValueForkTest is ComposeValueForkBase {
    RemoteHopV201 internal hop = RemoteHopV201(payable(0x0000006D38568b00B457580b734e0076C62de659));
    address internal constant FRXUSD_OFT = 0x566a6442A5A6e9895B9dCA97cC7879D632c6e4B0;
    address internal constant FRXUSD = 0xCAcd6fd266aF91b8AeD52aCCc382b4e165586E29;
    bytes32 internal constant TO = bytes32(uint256(uint160(0xC0FFEE)));

    function setUp() public {
        vm.createSelectFork(vm.envString("ETHEREUM_MAINNET_URL"));
        _upgrade(address(hop), address(new RemoteHopV201()));
    }

    /// @dev Ethereum -> Fraxtal: the user pays ETH for FRAX delivered with the compose, up to the executor's cap.
    function test_toFraxtal_valueInQuoteAndOptions() public {
        uint128 value = 7 ether; // 7 FRAX on Fraxtal
        uint256 plain = hop.quote(FRXUSD_OFT, FRAXTAL_EID, TO, 100e18, 1_000_000, hex"01");
        uint256 withValue = hop.quoteWithComposeValue(FRXUSD_OFT, FRAXTAL_EID, TO, 100e18, 1_000_000, hex"01", value);
        assertGt(withValue, plain, "value is charged");
        assertEq(
            hop.quoteWithComposeValue(FRXUSD_OFT, FRAXTAL_EID, TO, 100e18, 1_000_000, hex"01", 0),
            plain,
            "zero value quotes as before"
        );

        address user = makeAddr("user");
        deal(FRXUSD, user, 100e18);
        deal(user, withValue);
        vm.startPrank(user);
        IERC20(FRXUSD).approve(address(hop), 100e18);
        vm.recordLogs();
        hop.sendOFTWithComposeValue{ value: withValue }(FRXUSD_OFT, FRAXTAL_EID, TO, 100e18, 1_000_000, hex"01", value);
        vm.stopPrank();

        // RemoteHop raises the Fraxtal compose gas to 1M; the value rides in the same option
        assertTrue(
            _contains(_sentOptions(), abi.encodePacked(uint16(0), uint128(1_000_000), value)),
            "value in compose option"
        );
    }

    /// @dev The executor refuses a native drop above its per-pathway cap; quote surfaces it before any send.
    function test_toFraxtal_aboveExecutorCap_reverts() public {
        vm.expectRevert();
        hop.quoteWithComposeValue(FRXUSD_OFT, FRAXTAL_EID, TO, 100e18, 1_000_000, hex"01", 1_000 ether);
    }

    /// @dev Remote -> remote is composed on the Fraxtal hub, which pays the second leg, so value cannot reach B.
    function test_remoteToRemote_reverts() public {
        vm.expectRevert(HopV201.ComposeValueUnsupported.selector);
        hop.quoteWithComposeValue(FRXUSD_OFT, BASE_EID, TO, 100e18, 400_000, hex"01", 1);

        address user = makeAddr("user");
        deal(FRXUSD, user, 1e18);
        deal(user, 1 ether);
        vm.startPrank(user);
        IERC20(FRXUSD).approve(address(hop), 1e18);
        vm.expectRevert(HopV201.ComposeValueUnsupported.selector);
        hop.sendOFTWithComposeValue{ value: 1 ether }(FRXUSD_OFT, BASE_EID, TO, 1e18, 400_000, hex"01", 1);
        vm.stopPrank();
    }

    /// @dev Fraxtal -> Ethereum: the remote hop forwards the delivered value to the composer.
    function test_lzCompose_forwardsValueToComposer() public {
        PayableComposer composer = new PayableComposer();
        address endpoint = hop.endpoint();
        deal(endpoint, 1 ether);
        deal(FRXUSD, address(hop), IERC20(FRXUSD).balanceOf(address(hop)) + 5e18);
        bytes memory message = _composeMessage(
            FRAXTAL_EID,
            ETHEREUM_EID,
            hop.remoteHop(FRAXTAL_EID),
            address(composer),
            hex"01",
            5e18,
            1
        );

        vm.prank(endpoint);
        hop.lzCompose{ value: 0.01 ether }(FRXUSD_OFT, bytes32(0), message, address(0), "");

        assertEq(composer.lastValue(), 0.01 ether, "value delivered");
        assertEq(composer.lastAmount(), 5e18, "tokens delivered");
    }
}
