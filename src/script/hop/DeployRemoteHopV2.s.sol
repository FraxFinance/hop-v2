pragma solidity 0.8.23;

import { Script } from "forge-std/Script.sol";
import { console } from "forge-std/Script.sol";
import { RemoteHopV2 } from "src/contracts/hop/RemoteHopV2.sol";
import { RemoteHopV201 } from "src/contracts/hop/RemoteHopV201.sol";
import { Vm } from "forge-std/Vm.sol";

import { RemoteAdmin } from "src/contracts/RemoteAdmin.sol";
import { IHopV201 } from "src/contracts/interfaces/IHopV201.sol";
import { HopConstants, HopV2Target } from "src/script/hop/HopConstants.sol";

import { IERC20Metadata } from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";

import { FraxUpgradeableProxy, ITransparentUpgradeableProxy } from "frax-std/FraxUpgradeableProxy.sol";

interface IVersioned {
    function version() external view returns (string memory);
}

/// @dev An address with code is not enough to upgrade a proxy to; it must be a Hop 2.1.0 implementation.
function assertHopV201(address _impl) view {
    require(_impl.code.length != 0, "REMOTE_HOP_V201_IMPL has no code");
    require(
        keccak256(bytes(IVersioned(_impl).version())) == keccak256("2.1.0"),
        "REMOTE_HOP_V201_IMPL is not Hop 2.1.0"
    );
}

interface IExecutor {
    function endpoint() external view returns (address);

    function localEidV2() external view returns (uint32);
}

interface ISendLibrary {
    function treasury() external view returns (address);

    function version() external view returns (uint64, uint8, uint8);
}

interface IDVN {
    function vid() external view returns (uint32);
}

interface IOFT {
    function token() external view returns (address);
}

abstract contract DeployRemoteHopV2 is Script, HopConstants {
    address constant FRAXTAL_HOP = 0x00000000e18aFc20Afe54d4B2C8688bB60c06B36;
    address constant FRAXTAL_MSIG = 0x5f25218ed9474b721d6a38c115107428E832fA2E;

    /// @dev RemoteAdmin's CREATE2 init code includes frxUsdOft, so its address is only uniform across
    ///      chains onboarded with the deterministic OFT set (Somnia, Robinhood onward).
    address constant DETERMINISTIC_FRXUSD_OFT = 0x00000000D61733e7A393A10A5B48c311AbE8f1E5;
    address constant DETERMINISTIC_REMOTE_ADMIN = 0xbfCb6F2f811a0DA4D54386458bF888B769EbFc5F;

    address proxyAdmin;
    address endpoint;
    uint32 localEid;

    address EXECUTOR;
    address DVN;
    address SEND_LIBRARY;

    address msig;
    address frxUsdOft;
    address sfrxUsdOft;
    address frxEthOft;
    address sfrxEthOft;
    address wFraxOft;
    address fpiOft;
    address[] approvedOfts;

    function run() public virtual {
        _validateAddrs();
        bytes memory feeMultipliersCalldata = _loadFeeMultipliersCalldata();

        vm.startBroadcast();

        approvedOfts.push(frxUsdOft);
        approvedOfts.push(sfrxUsdOft);
        approvedOfts.push(frxEthOft);
        approvedOfts.push(sfrxEthOft);
        approvedOfts.push(wFraxOft);

        address remoteHop = deployRemoteHopV2({
            _proxyAdmin: proxyAdmin,
            _localEid: localEid,
            _endpoint: endpoint,
            _fraxtalHop: bytes32(uint256(uint160(FRAXTAL_HOP))),
            _numDVNs: _numDVNs(),
            _EXECUTOR: EXECUTOR,
            _DVN: DVN,
            _TREASURY: ISendLibrary(SEND_LIBRARY).treasury(),
            _approvedOfts: approvedOfts
        });
        console.log("RemoteHopV2 deployed at:", remoteHop);

        _configureRemoteHop(remoteHop, feeMultipliersCalldata);

        address remoteAdmin = _deployRemoteAdmin(remoteHop);
        console.log("RemoteAdmin deployed at:", remoteAdmin);
        // deployRemoteHopV2 pins the impl/proxy addresses, but RemoteAdmin was only checked by child
        // scripts that override _deployRemoteAdmin. Pin it here for every deterministic-OFT chain.
        if (frxUsdOft == DETERMINISTIC_FRXUSD_OFT) {
            require(remoteAdmin == DETERMINISTIC_REMOTE_ADMIN, "RemoteAdmin address mismatch");
        }

        // grant Pauser roles to msig signers
        bytes32 PAUSER_ROLE = 0x65d7a28e3265b37a6474929f336521b332c1681b933f6cb9f3376673440d862a;

        // RECOVER_ETH_ROLE goes to the chain msig and thomas, matching every live spoke
        bytes32 RECOVER_ETH_ROLE = 0xfedd0e52ab05da04684e0bc204015ae57756f9c216de6f3af64eea1589a09b0e;

        // sam
        RemoteHopV2(payable(remoteHop)).grantRole(PAUSER_ROLE, 0x17e06ce6914E3969f7BD37D8b2a563890cA1c96e);
        // dhruvin
        RemoteHopV2(payable(remoteHop)).grantRole(PAUSER_ROLE, 0x8d8290d49e88D16d81C6aDf6C8774eD88762274A);
        // travis
        RemoteHopV2(payable(remoteHop)).grantRole(PAUSER_ROLE, 0xcbc616D595D38483e6AdC45C7E426f44bF230928);
        // thomas
        RemoteHopV2(payable(remoteHop)).grantRole(PAUSER_ROLE, 0x381e2495e683868F693AA5B1414F712f21d34b40);
        // nader
        RemoteHopV2(payable(remoteHop)).grantRole(PAUSER_ROLE, 0x6e74053a3798e0fC9a9775F7995316b27f21c4D2);
        // dennis
        RemoteHopV2(payable(remoteHop)).grantRole(PAUSER_ROLE, 0xC6EF452b0de9E95Ccb153c2A5A7a90154aab3419);

        // grant Recover role to the msig & thomas and transfer admin role to msig & RemoteAdmin, then renounce from deployer
        RemoteHopV2(payable(remoteHop)).grantRole(RECOVER_ETH_ROLE, msig);
        RemoteHopV2(payable(remoteHop)).grantRole(RECOVER_ETH_ROLE, 0x381e2495e683868F693AA5B1414F712f21d34b40);
        RemoteHopV2(payable(remoteHop)).grantRole(bytes32(0), msig);
        RemoteHopV2(payable(remoteHop)).grantRole(bytes32(0), remoteAdmin);
        RemoteHopV2(payable(remoteHop)).renounceRole(bytes32(0), msg.sender);

        vm.stopBroadcast();
    }

    function _validateAddrs() internal view {
        (uint64 major, uint8 minor, uint8 endpointVersion) = ISendLibrary(SEND_LIBRARY).version();
        require(major == 3 && minor == 0 && endpointVersion == 2, "Invalid SendLibrary version");

        require(IExecutor(EXECUTOR).endpoint() == endpoint, "Invalid executor endpoint");
        try IExecutor(EXECUTOR).localEidV2() returns (uint32 eid) {
            require(eid == localEid, "Invalid executor localEidV2");
        } catch {}
        require(IDVN(DVN).vid() != 0, "Invalid DVN vid");

        require(msig != address(0), "msig is not set");
        require(proxyAdmin != address(0), "proxyAdmin is not set");
        require(_numDVNs() != 0, "numDVNs is not set");

        require(isStringEqual(IERC20Metadata(IOFT(frxUsdOft).token()).symbol(), "frxUSD"), "frxUsdOft != frxUSD");
        require(isStringEqual(IERC20Metadata(IOFT(sfrxUsdOft).token()).symbol(), "sfrxUSD"), "sfrxUsdOft != sfrxUSD");
        require(isStringEqual(IERC20Metadata(IOFT(frxEthOft).token()).symbol(), "frxETH"), "frxEthOft != frxETH");
        require(isStringEqual(IERC20Metadata(IOFT(sfrxEthOft).token()).symbol(), "sfrxETH"), "sfrxEthOft != sfrxETH");
        require(isStringEqual(IERC20Metadata(IOFT(wFraxOft).token()).symbol(), "WFRAX"), "wFraxOft != WFRAX");
        // FPI is retired: chains onboarded after (Robinhood onward) have no FPI OFT deployed,
        // so their child scripts leave fpiOft unset and every FPI step is skipped.
        if (fpiOft != address(0)) {
            require(isStringEqual(IERC20Metadata(IOFT(fpiOft).token()).symbol(), "FPI"), "fpiOft != FPI");
        }
    }

    function isStringEqual(string memory _a, string memory _b) public pure returns (bool) {
        return keccak256(abi.encodePacked(_a)) == keccak256(abi.encodePacked(_b));
    }

    function _numDVNs() internal pure virtual returns (uint32) {
        return 3;
    }

    function _loadFeeMultipliersCalldata() internal view returns (bytes memory data) {
        HopV2Target storage target = _hopV2TargetFor(block.chainid);
        string memory filename = string.concat("out/feeMultipliers/", _feeMultiplierConfigName(target.name), ".json");
        string memory json = vm.readFile(filename);

        require(vm.parseJsonUint(json, ".chainId") == block.chainid, "fee multiplier chainId mismatch");
        require(vm.parseJsonUint(json, ".eid") == localEid, "fee multiplier eid mismatch");

        data = vm.parseJsonBytes(json, ".setFeeMultipliersBatchCalldata");
        require(data.length >= 4, "fee multiplier calldata missing");

        bytes4 selector;
        assembly {
            selector := mload(add(data, 0x20))
        }
        require(selector == IHopV201.setFeeMultipliersBatch.selector, "invalid fee multiplier calldata");
    }

    function _configureRemoteHop(address remoteHop, bytes memory feeMultipliersCalldata) internal {
        RemoteHopV2 hop = RemoteHopV2(payable(remoteHop));

        hop.setExecutorOptions(30_168, hex"0100210100000000000000000000000000030D40000000000000000000000000002DC6C0");
        hop.setExecutorOptions(30_410, abi.encodePacked(uint8(1), uint16(17), uint8(1), uint128(2_500_000)));
        hop.setExecutorOptions(30_380, abi.encodePacked(uint8(1), uint16(17), uint8(1), uint128(1_000_000)));

        (bool success, ) = remoteHop.call(feeMultipliersCalldata);
        require(success, "Unable to set fee multipliers");

        // FPI is deliberately omitted from the initializer so it is never transiently approved.
        // On chains where FPI exists (pre-retirement), disable it explicitly for belt-and-braces.
        if (fpiOft != address(0)) {
            hop.setApprovedOft(fpiOft, false);
            require(!hop.approvedOft(fpiOft), "FPI OFT is still approved");
        }
        require(hop.numDVNs() == _numDVNs(), "numDVNs mismatch");
    }

    function _deployRemoteAdmin(address remoteHop) internal virtual returns (address) {
        address remoteAdmin = address(new RemoteAdmin{ salt: bytes32(uint256(1)) }(frxUsdOft, remoteHop, FRAXTAL_MSIG));
        return remoteAdmin;
    }
}

function deployRemoteHopV2(
    address _proxyAdmin,
    uint32 _localEid,
    address _endpoint,
    bytes32 _fraxtalHop,
    uint32 _numDVNs,
    address _EXECUTOR,
    address _DVN,
    address _TREASURY,
    address[] memory _approvedOfts
) returns (address payable) {
    bool isTest = msg.sender != 0x54F9b12743A7DeeC0ea48721683cbebedC6E17bC;

    bytes memory initializeArgs = abi.encodeCall(
        RemoteHopV2.initialize,
        (_localEid, _endpoint, _fraxtalHop, _numDVNs, _EXECUTOR, _DVN, _TREASURY, _approvedOfts)
    );

    // @dev: for paris
    /*
    address hopV2 = address(new RemoteHopV2{salt: bytes32(0x4e59b44847b379578588920ca78fbf26c0b4956c2791269a18c599f416240000) }());
    require(hopV2 == 0x00000000115aFDdC31Ecf21723EB657f3457B419, "hopV2 address mismatch");

    FraxUpgradeableProxy proxy = new FraxUpgradeableProxy{ salt: bytes32(0x4e59b44847b379578588920ca78fbf26c0b4956cab19add5db38737da0030080) }(
        hopV2,
        msg.sender,
        ""
    );
    require(address(proxy) == 0x000000004388B53172053d6a45B9B34B3A98A3C3, "Proxy address mismatch");
    */

    // @dev: for cancun
    address hopV2 = address(
        new RemoteHopV2{ salt: bytes32(0x4e59b44847b379578588920ca78fbf26c0b4956c9354ec210d62dd5b592000c0) }()
    );
    if (!isTest) require(hopV2 == 0x0000000087ED0dD8b999aE6C7c30f95e9707a3C6, "hopV2 address mismatch");

    FraxUpgradeableProxy proxy = new FraxUpgradeableProxy{
        salt: bytes32(0x4e59b44847b379578588920ca78fbf26c0b4956cf4079e3d6eda7a014e9e0040)
    }(hopV2, 0x54F9b12743A7DeeC0ea48721683cbebedC6E17bC, "");
    if (!isTest) require(address(proxy) == 0x0000006D38568b00B457580b734e0076C62de659, "Proxy address mismatch");

    // upgrade the proxy to the V201 implementation
    // @dev Hop 2.1.0 implementations have no mined address. On a live chain deploy it first with
    //      UpgradeRemoteHopV2.s.sol (CREATE2 under its constant salt; this script compiles under
    //      FOUNDRY_PROFILE=deploy for the V2/proxy salts) and pass it in as REMOTE_HOP_V201_IMPL; the fresh
    //      deploy below is for tests.
    Vm vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));
    address hopV201 = vm.envOr("REMOTE_HOP_V201_IMPL", address(0));
    if (hopV201 == address(0)) {
        // A fresh deploy here is a plain CREATE, so it lands at an address no other chain shares.
        require(isTest, "set REMOTE_HOP_V201_IMPL to the CREATE2 implementation");
        hopV201 = address(new RemoteHopV201());
    }
    assertHopV201(hopV201);

    ITransparentUpgradeableProxy(address(proxy)).upgradeToAndCall(hopV201, initializeArgs);
    ITransparentUpgradeableProxy(address(proxy)).changeAdmin(_proxyAdmin);

    return payable(address(proxy));
}
