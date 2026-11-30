pragma solidity ^0.8.0;

import { ERC1967Utils } from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import { FraxtalHopV201 } from "src/contracts/hop/FraxtalHopV201.sol";
import { Ownable } from "@openzeppelin/contracts/access/Ownable.sol";
import { Strings } from "@openzeppelin/contracts/utils/Strings.sol";
import { Script, console } from "forge-std/Script.sol";
import { SafeTx, SafeTxHelper } from "frax-std/SafeTxHelper.sol";

/// @dev version() the HopV201 implementations (FraxtalHopV201, RemoteHopV201) must report
string constant HOP_VERSION = "2.0.3";
/// @dev version() the RemoteHopV201Tempo implementation must report; Tempo does not carry compose value yet
string constant HOP_VERSION_TEMPO = "2.0.2";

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
        deployImplementation();
        generateMsigTx();
    }

    function deployImplementation() internal virtual {}

    /// @dev version() the implementation this script deploys must report
    function expectedVersion() internal view virtual returns (string memory) {
        return HOP_VERSION;
    }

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
        require(ok && keccak256(out) == keccak256(abi.encode(expectedVersion())), "unexpected implementation version");
        console.log("implementation:", implementation);
        console.logBytes32(implementation.codehash);
    }

    function _hasRole(bytes32 role, address account) internal view returns (bool) {
        (bool ok, bytes memory out) = hop.staticcall(
            abi.encodeWithSignature("hasRole(bytes32,address)", role, account)
        );
        return ok && out.length == 32 && abi.decode(out, (bool));
    }

    function generateMsigTx() internal virtual {
        if (block.chainid == 1) {
            _generateEthereumTx();
            return;
        }

        vm.startPrank(msig);

        // upgrade implementation
        bytes memory data = abi.encodeWithSignature(
            "upgradeAndCall(address,address,bytes)",
            hop,
            newImplementation,
            bytes("")
        );
        (bool success, ) = proxyAdmin.call(data);
        require(success, "Upgrade failed");
        safeTxs.push(SafeTx({ name: "upgrade", to: proxyAdmin, value: 0, data: data }));

        // grant RECOVER_ETH_ROLE to multisig when the target exposes it (HopV201 variants) and it is not held yet
        bytes32 recoverRole;
        (success, data) = hop.staticcall(abi.encodeWithSignature("RECOVER_ETH_ROLE()"));
        if (success && data.length == 32 && !_hasRole(abi.decode(data, (bytes32)), msig)) {
            recoverRole = abi.decode(data, (bytes32));
            data = abi.encodeWithSignature("grantRole(bytes32,address)", recoverRole, msig);
            (success, ) = hop.call(data);
            if (success) {
                safeTxs.push(SafeTx({ name: "grant recover role", to: hop, value: 0, data: data }));
            } else {
                revert("grantRole(RECOVER_ETH_ROLE, msig) failed");
            }
        }
        vm.stopPrank();

        string memory filepath = string(
            abi.encodePacked(
                vm.projectRoot(),
                "/src/script/hop/upgrade/txs/",
                block.chainid.toString(),
                "-",
                msig.toHexString(),
                ".json"
            )
        );

        safeTxHelper.writeTxs(safeTxs, filepath);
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

        string memory queueFilepath = string(
            abi.encodePacked(
                vm.projectRoot(),
                "/src/script/hop/upgrade/txs/",
                block.chainid.toString(),
                "-",
                governor.toHexString(),
                "-queue.json"
            )
        );
        safeTxHelper.writeTxs(queueTxs, queueFilepath);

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

        string memory executeFilepath = string(
            abi.encodePacked(
                vm.projectRoot(),
                "/src/script/hop/upgrade/txs/",
                block.chainid.toString(),
                "-",
                governor.toHexString(),
                "-execute.json"
            )
        );
        safeTxHelper.writeTxs(executeTxs, executeFilepath);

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
