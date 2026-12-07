pragma solidity 0.8.23;

import { ERC1967Utils } from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import { FraxtalHopV201 } from "src/contracts/hop/FraxtalHopV201.sol";
import { Ownable } from "@openzeppelin/contracts/access/Ownable.sol";
import { Strings } from "@openzeppelin/contracts/utils/Strings.sol";
import { Script, console } from "forge-std/Script.sol";
import { SafeTx, SafeTxHelper } from "frax-std/SafeTxHelper.sol";
import { HopConstants } from "src/script/hop/HopConstants.sol";

/// @dev version() every implementation deployed by the upgrade scripts must report
string constant HOP_VERSION = "2.1.0";

abstract contract UpgradeHopV2 is Script {
    using Strings for address;
    using Strings for uint256;

    address hop;

    address proxyAdmin;
    address msig;
    address newImplementation;
    SafeTx[] safeTxs;
    SafeTxHelper safeTxHelper;

    function setUp() public virtual {
        bytes32 adminSlot = vm.load(hop, ERC1967Utils.ADMIN_SLOT);
        proxyAdmin = address(uint160(uint256(adminSlot)));
        msig = Ownable(proxyAdmin).owner();

        safeTxHelper = new SafeTxHelper();
    }

    function run() public {
        _preflight();
        deployImplementation();
        generateMsigTx();
    }

    /// @dev Checks that must pass before anything is deployed or written, e.g. a spoke waiting for the hub.
    function _preflight() internal virtual {}

    function deployImplementation() internal virtual {}

    /// @dev Implementations are CREATE2-deployed under a constant salt, so the address follows from the
    ///      artifact. A contract already at that address is reused, which lets the same script generate
    ///      the batch on chains where the implementation was deployed earlier or by a replayed tx.
    ///      The factory is called directly because forge routes a salted `new` through the sender
    ///      instead of the factory on some chains (Fraxtal), which lands on a different address.
    function _deployCreate2(bytes32 salt, bytes memory initCode) internal returns (address implementation) {
        implementation = vm.computeCreate2Address(salt, keccak256(initCode));
        if (implementation.code.length == 0) {
            vm.broadcast();
            (bool ok, bytes memory out) = CREATE2_FACTORY.call(abi.encodePacked(salt, initCode));
            require(ok && address(bytes20(out)) == implementation, "CREATE2 deploy failed");
        }
        _requireImplementation(implementation);
    }

    function _requireImplementation(address implementation) internal view {
        require(implementation.code.length != 0, "implementation has no code");
        (bool ok, bytes memory out) = implementation.staticcall(abi.encodeWithSignature("version()"));
        require(ok && keccak256(out) == keccak256(abi.encode(HOP_VERSION)), "unexpected implementation version");
        console.log("implementation:", implementation);
        console.logBytes32(implementation.codehash);
    }

    function _hasRole(bytes32 role, address account) internal view returns (bool) {
        (bool ok, bytes memory out) = hop.staticcall(
            abi.encodeWithSignature("hasRole(bytes32,address)", role, account)
        );
        return ok && out.length == 32 && abi.decode(out, (bool));
    }

    /// @dev Chain-specific calls appended to the batch after the simulated upgrade, e.g. the hub's setActionModule.
    function _appendExtraTxs() internal virtual {}

    /// @dev Split into small steps on purpose: each piece keeps its frame shallow enough for via-IR codegen even
    ///      when the implementation constructor takes arguments (the Tempo variant).
    function generateMsigTx() internal virtual {
        if (block.chainid == 1) {
            _generateEthereumTx();
            return;
        }

        vm.startPrank(msig);
        _pushUpgrade();
        _pushRecoverRoleGrant();
        _appendExtraTxs();
        vm.stopPrank();

        safeTxHelper.writeTxs(safeTxs, _batchPath(msig, ".json"));
    }

    /// @dev Simulates and records the proxy upgrade.
    function _pushUpgrade() internal {
        bytes memory data = abi.encodeWithSignature(
            "upgradeAndCall(address,address,bytes)",
            hop,
            newImplementation,
            bytes("")
        );
        (bool success, ) = proxyAdmin.call(data);
        require(success, "Upgrade failed");
        safeTxs.push(SafeTx({ name: "upgrade", to: proxyAdmin, value: 0, data: data }));
    }

    /// @dev Grants RECOVER_ETH_ROLE to the multisig when the (now upgraded) target exposes it and it is not held yet.
    function _pushRecoverRoleGrant() internal {
        (bool success, bytes memory data) = hop.staticcall(abi.encodeWithSignature("RECOVER_ETH_ROLE()"));
        if (!success || data.length != 32 || _hasRole(abi.decode(data, (bytes32)), msig)) return;

        data = abi.encodeWithSignature("grantRole(bytes32,address)", abi.decode(data, (bytes32)), msig);
        (success, ) = hop.call(data);
        require(success, "grantRole(RECOVER_ETH_ROLE, msig) failed");
        safeTxs.push(SafeTx({ name: "grant recover role", to: hop, value: 0, data: data }));
    }

    /// @dev `<root>/src/script/hop/upgrade/txs/<chainid>-<signer><suffix>`
    function _batchPath(address _signer, string memory _suffix) internal view returns (string memory) {
        return
            string(
                abi.encodePacked(
                    vm.projectRoot(),
                    "/src/script/hop/upgrade/txs/",
                    block.chainid.toString(),
                    "-",
                    _signer.toHexString(),
                    _suffix
                )
            );
    }

    function _generateEthereumTx() internal {
        // On Ethereum the proxy admin is a Compound-style Timelock,
        // not a multisig.  The admin of the timelock (0xfFFffF...) is the
        // actual governor Safe.  Produce two txn files:
        //   1. queue + execute upgrade via the timelock (by the governor)
        //   2. grant RECOVER_ETH_ROLE to the timelock (by a DEFAULT_ADMIN_ROLE holder)

        address timelock = msig; // 0xb898Ad... (returned by proxyAdmin.owner())
        (bool ok, bytes memory raw) = timelock.staticcall(abi.encodeWithSignature("admin()"));
        require(ok, "Timelock admin() call failed");
        address governor = abi.decode(raw, (address)); // 0xfFFffF...

        // queueTransaction requires eta >= block.timestamp + delay when the queue tx executes, not when
        // this file is generated, so leave room for signing. TIMELOCK_ETA pins an absolute eta, to pair
        // this queue with another batch on the same timelock.
        (ok, raw) = timelock.staticcall(abi.encodeWithSignature("delay()"));
        require(ok, "Timelock delay() call failed");
        uint256 delay = abi.decode(raw, (uint256));
        uint256 eta = vm.envOr(
            "TIMELOCK_ETA",
            block.timestamp + delay + vm.envOr("TIMELOCK_ETA_MARGIN", uint256(3 days))
        );
        require(eta >= block.timestamp + delay, "eta below timelock delay");
        console.log("timelock eta:", eta);
        console.log("queue must execute before:", eta - delay);

        // --- File 1: queue the upgrade (sign now) ---
        vm.startPrank(governor);

        bytes memory upgradeCalldata = abi.encodeWithSignature(
            "upgradeAndCall(address,address,bytes)",
            hop,
            newImplementation,
            bytes("")
        );

        bytes memory queueData = abi.encodeWithSignature(
            "queueTransaction(address,uint256,string,bytes,uint256)",
            proxyAdmin,
            0,
            "",
            upgradeCalldata,
            eta
        );
        (bool success, ) = timelock.call(queueData);
        require(success, "Timelock queue failed");
        vm.stopPrank();

        SafeTx[] memory queueTxs = new SafeTx[](1);
        queueTxs[0] = SafeTx({ name: "timelock queue upgrade", to: timelock, value: 0, data: queueData });

        safeTxHelper.writeTxs(queueTxs, _batchPath(governor, "-queue.json"));

        // --- File 2: execute the upgrade (sign after eta has passed) ---
        bytes memory executeData = abi.encodeWithSignature(
            "executeTransaction(address,uint256,string,bytes,uint256)",
            proxyAdmin,
            0,
            "",
            upgradeCalldata,
            eta
        );
        vm.warp(eta);
        vm.prank(governor);
        (success, ) = timelock.call(executeData);
        require(success, "Timelock execute failed");
        require(
            address(uint160(uint256(vm.load(hop, ERC1967Utils.IMPLEMENTATION_SLOT)))) == newImplementation,
            "execute did not upgrade"
        );

        SafeTx[] memory executeTxs = new SafeTx[](1);
        executeTxs[0] = SafeTx({ name: "timelock execute upgrade", to: timelock, value: 0, data: executeData });

        safeTxHelper.writeTxs(executeTxs, _batchPath(governor, "-execute.json"));

        // --- File 3: grant RECOVER_ETH_ROLE to the timelock ---
        // The upgrade hasn't executed yet, so the proxy still runs old code
        // that doesn't expose RECOVER_ETH_ROLE. Use the known keccak256 value.
        bytes32 recoverRole = 0xfedd0e52ab05da04684e0bc204015ae57756f9c216de6f3af64eea1589a09b0e;
        _grantRecoverRoleViaRoleHolder(recoverRole, 0x6cCF3F2Ca29591F90ADB403D67E4dcB49cEcC634);
    }

    function _grantRecoverRoleViaRoleHolder(bytes32 recoverRole, address grantee) internal {
        if (_hasRole(recoverRole, grantee)) return;

        bytes32 defaultAdminRole = 0x0000000000000000000000000000000000000000000000000000000000000000;

        (bool ok, bytes memory raw) = hop.staticcall(
            abi.encodeWithSignature("getRoleMemberCount(bytes32)", defaultAdminRole)
        );
        require(ok, "getRoleMemberCount failed");
        uint256 count = abi.decode(raw, (uint256));

        address roleHolder;
        for (uint256 i = 0; i < count; i++) {
            (ok, raw) = hop.staticcall(abi.encodeWithSignature("getRoleMember(bytes32,uint256)", defaultAdminRole, i));
            require(ok, "getRoleMember failed");
            address member = abi.decode(raw, (address));
            // Prefer the deploy-script msig (0x6cCF3F...) if present
            if (member == 0x6cCF3F2Ca29591F90ADB403D67E4dcB49cEcC634) {
                roleHolder = member;
                break;
            }
            if (roleHolder == address(0)) roleHolder = member;
        }
        require(roleHolder != address(0), "No DEFAULT_ADMIN_ROLE holder found");

        bytes memory grantData = abi.encodeWithSignature("grantRole(bytes32,address)", recoverRole, grantee);

        vm.stopPrank();
        vm.startPrank(roleHolder);
        (bool success, ) = hop.call(grantData);
        require(success, "Grant role via role holder failed");
        vm.stopPrank();
        vm.startPrank(msig); // restore original prank for the caller

        SafeTx[] memory grantTxs = new SafeTx[](1);
        grantTxs[0] = SafeTx({ name: "grant recover role", to: hop, value: 0, data: grantData });

        string memory grantFilepath = string(
            abi.encodePacked(
                vm.projectRoot(),
                "/src/script/hop/upgrade/txs/",
                block.chainid.toString(),
                "-",
                roleHolder.toHexString(),
                ".json"
            )
        );
        safeTxHelper.writeTxs(grantTxs, grantFilepath);
    }
}

/// @dev Spoke upgrades. No spoke batch is written unless both of these hold:
///      - The Fraxtal hub already runs HOP_VERSION with an action module set. A 2.1.0 spoke charges a tagged send
///        as a plain hub leg, but an older hub reads the tag as compose data: it pays for a compose with the
///        sender's `dstGas` out of its own float, and the destination spoke calls `hopCompose` on the recipient,
///        which reverts for an EOA and leaves the tokens on that spoke.
///      - The spoke has fee multipliers for its own eid. A tagged send to the same chain goes to Fraxtal and back,
///        and the spoke charges the return leg as `quoteHop(localEid)` scaled by `feeMultipliers(localEid)`. Left
///        unset (1x), that charge covers only part of what the hub pays, and the hub's float pays the rest.
///      The batch sets the multipliers itself when they are unset, from the generateFeeMultipliers.ts output in
///      out/feeMultipliers. The hub is read through FRAXTAL_RPC_URL (default https://rpc.frax.com).
abstract contract UpgradeRemoteHopV2Base is UpgradeHopV2, HopConstants {
    address internal constant FRAXTAL_HOP = 0x00000000e18aFc20Afe54d4B2C8688bB60c06B36;

    function _preflight() internal virtual override {
        _requireHubUpgraded();
        // The Ethereum batch goes through the timelock, which holds no role on the hop, so it cannot carry the
        // admin call: set the multipliers beforehand (BuildSetFeeMultipliers through RemoteAdmin).
        if (block.chainid == 1) {
            require(_ownFeeMultipliersSet(), "set feeMultipliers(localEid) on Ethereum before the upgrade");
        }
    }

    /// @dev Runs under the msig prank right after the simulated upgrade.
    function _appendExtraTxs() internal virtual override {
        if (_ownFeeMultipliersSet()) return;
        require(
            _hasRole(bytes32(0), msig),
            "msig is not a hop admin: set feeMultipliers(localEid) through BuildSetFeeMultipliers first"
        );

        bytes memory data = _ownFeeMultipliersCall();
        (bool success, ) = hop.call(data);
        require(success, "setFeeMultipliers failed");
        require(_ownFeeMultipliersSet(), "feeMultipliers(localEid) still unset");
        safeTxs.push(SafeTx({ name: "set own-eid fee multipliers", to: hop, value: 0, data: data }));
    }

    function _requireHubUpgraded() internal {
        string memory url = vm.envOr("FRAXTAL_RPC_URL", string("https://rpc.frax.com"));
        bytes memory out = _ethCall(url, FRAXTAL_HOP, abi.encodeWithSignature("version()"));
        require(keccak256(out) == keccak256(abi.encode(HOP_VERSION)), "upgrade the Fraxtal hub before any spoke");
        out = _ethCall(url, FRAXTAL_HOP, abi.encodeWithSignature("actionModule()"));
        require(
            out.length == 32 && abi.decode(out, (address)) != address(0),
            "set the Fraxtal hub's action module before upgrading any spoke"
        );
    }

    function _ethCall(string memory _url, address _to, bytes memory _data) internal returns (bytes memory) {
        string memory params = string.concat(
            '[{"to":"',
            vm.toString(_to),
            '","data":"',
            vm.toString(_data),
            '"},"latest"]'
        );
        return vm.rpc(_url, "eth_call", params);
    }

    function _localEid() internal view returns (uint32) {
        (bool ok, bytes memory out) = hop.staticcall(abi.encodeWithSignature("localEid()"));
        require(ok && out.length == 32, "localEid() failed");
        return abi.decode(out, (uint32));
    }

    function _ownFeeMultipliersSet() internal view returns (bool) {
        (bool ok, bytes memory out) = hop.staticcall(abi.encodeWithSignature("feeMultipliers(uint32)", _localEid()));
        require(ok && out.length == 96, "feeMultipliers(uint32) failed");
        (uint64 dvn, uint64 executor, uint64 treasury) = abi.decode(out, (uint64, uint64, uint64));
        return dvn != 0 || executor != 0 || treasury != 0;
    }

    /// @dev `setFeeMultipliers(localEid, ...)` with this chain's own row from the generator's `<chain>.json`.
    function _ownFeeMultipliersCall() internal view returns (bytes memory) {
        uint32 eid = _localEid();
        string memory path = string.concat(
            "out/feeMultipliers/",
            _feeMultiplierConfigName(_hopV2TargetFor(block.chainid).name),
            ".json"
        );
        string memory json = vm.readFile(path);
        require(vm.parseJsonUint(json, ".chainId") == block.chainid, "fee multiplier chainId mismatch");
        require(vm.parseJsonUint(json, ".eid") == eid, "fee multiplier eid mismatch");

        uint256[] memory eids = vm.parseJsonUintArray(json, ".eids");
        for (uint256 i; i < eids.length; ++i) {
            if (eids[i] != eid) continue;
            string memory row = string.concat(".multipliers[", vm.toString(i), "]");
            console.log("own-eid fee multipliers from", path);
            console.log("generated at", vm.parseJsonString(json, ".generatedAt"));
            return
                abi.encodeWithSignature(
                    "setFeeMultipliers(uint32,uint64,uint64,uint64)",
                    eid,
                    _jsonMultiplier(json, string.concat(row, ".dvn")),
                    _jsonMultiplier(json, string.concat(row, ".executor")),
                    _jsonMultiplier(json, string.concat(row, ".treasury"))
                );
        }
        revert("no row for this chain's own eid: rerun scripts/generateFeeMultipliers.ts");
    }

    /// @dev The generator writes multipliers as decimal strings; 0 would mean "unset" on chain.
    function _jsonMultiplier(string memory _json, string memory _key) internal pure returns (uint64) {
        uint256 value = vm.parseUint(vm.parseJsonString(_json, _key));
        require(value != 0 && value <= type(uint64).max, "fee multiplier out of range");
        return uint64(value);
    }
}
