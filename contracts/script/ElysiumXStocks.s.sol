// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Script, console} from "forge-std/Script.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {AssetGate} from "../src/AssetGate.sol";
import {PriceOracle} from "../src/PriceOracle.sol";
import {AggregatorV3Interface} from "../src/interfaces/AggregatorV3Interface.sol";
import {ElysiumRelay, IInbox, IXStock} from "../src/elysium/ElysiumRelay.sol";
import {MirrorXStock} from "../src/elysium/MirrorXStock.sol";
import {MirrorFeed} from "../src/elysium/MirrorFeed.sol";

/// xStocks on Elysium (99901): the ERC-4626 wrapper bridged from HyperEVM (999) through
/// Elysium's standard gateway, priced by the xyz (trade.xyz) HIP-3 perp oracle on HyperCore.
/// Each checked on-chain 2026-12-09: wrapper.asset() == xStock, convertToAssets(1e18) ==
/// the xStock multiplier, feePerPeriod == 0, and the precompile price == the API oracle.
/// SPYx and QQQx are left out: HyperCore has no SPY or QQQ oracle (xyz:SP500 is the index).
library ElysiumAssets {
    struct Asset {
        string symbol;
        address xStock; // HyperEVM
        address wrapped; // HyperEVM ERC-4626 over xStock
        address bridged; // Elysium copy of `wrapped`
        uint32 perpIndex; // 10000 * perpDex + index (xyz = perpDex 1)
        uint8 pxDecimals; // 6 - szDecimals
    }

    address internal constant INBOX = 0xce59f8B65ad41C9DAE4c07A0571a39824bD92cff; // Elysium's Inbox on HyperEVM

    function all() internal pure returns (Asset[] memory a) {
        a = new Asset[](3);
        a[0] = Asset(
            "NVDA", 0xc845b2894dBddd03858fd2D643B4eF725fE0849d, 0xa8ddb5Cd96b5222AFe198316E9A57CAA642850D5,
            0x11265018bF2d5a99fb71EFaE73aD670203C1dF44, 10002, 3
        );
        a[1] = Asset(
            "MU", 0xf6a873BAe4Ba1B304e45dF52A4b7D176E1C6a8c4, 0xe2047ee3bdDb5C99ae428AB83df63f8730698e30,
            0xD4012d8b8095345cF3a83a7C118BbCf58F617079, 10015, 3
        );
        a[2] = Asset(
            "SKHY", 0x58100046a4Afcd4eE4faDbD4244f3f895a341c56, 0x6215a58ed045d71F2561AaAbe54f4C885C522998,
            0x455dD9857DfC2CD599DA185bE0203ba8Bb456603, 10099, 4
        );
    }
}

/// Four steps, in order:
///   1. HyperEVM: forge script script/ElysiumXStocks.s.sol --sig "relays()" --rpc-url $HYPEREVM_RPC_URL --broadcast --private-key $DEPLOYER_KEY
///   2. Elysium:  forge script script/ElysiumXStocks.s.sol --sig "mirrors()" --rpc-url $ELYSIUM_RPC_URL --broadcast --private-key $DEPLOYER_KEY
///   3. HyperEVM: forge script script/ElysiumXStocks.s.sol --sig "bind()" --rpc-url $HYPEREVM_RPC_URL --broadcast --private-key $DEPLOYER_KEY
///   4. Once the relay keeper has pushed a multiplier and a price for every asset (an
///      unsynced mirror reads multiplier 0): forge script script/ElysiumXStocks.s.sol --sig "listing()"
///      writes the Safe's timelock batch (AssetGate.register + PriceOracle.setFeed) to 99901.listing.json.
/// The same deployer key must run steps 1 and 3 (bind is deployer-only, once).
contract ElysiumXStocks is Script {
    uint256 internal constant HYPEREVM = 999;
    uint256 internal constant ELYSIUM = 99901;
    uint32 internal constant HEARTBEAT = 1 hours; // the keeper pushes prices every 10 minutes
    string internal constant DIR = "../packages/shared/deployments/";

    function relays() external {
        require(block.chainid == HYPEREVM, "run on HyperEVM");
        ElysiumAssets.Asset[] memory a = ElysiumAssets.all();
        string memory json;
        vm.startBroadcast();
        for (uint256 i; i < a.length; ++i) {
            ElysiumRelay r = new ElysiumRelay(
                IInbox(ElysiumAssets.INBOX), IXStock(a[i].xStock), IERC4626(a[i].wrapped), a[i].perpIndex, a[i].pxDecimals
            );
            json = vm.serializeAddress("relays", a[i].symbol, address(r));
        }
        vm.stopBroadcast();
        vm.writeJson(json, string.concat(DIR, "99901.relays.json"));
    }

    function mirrors() external {
        require(block.chainid == ELYSIUM, "run on Elysium");
        ElysiumAssets.Asset[] memory a = ElysiumAssets.all();
        string memory relaysJson = vm.readFile(string.concat(DIR, "99901.relays.json"));
        string memory json;
        vm.startBroadcast();
        for (uint256 i; i < a.length; ++i) {
            address relay = vm.parseJsonAddress(relaysJson, string.concat(".", a[i].symbol));
            string memory sym = string.concat("cw", a[i].symbol, "x");
            MirrorXStock stock =
                new MirrorXStock(IERC20(a[i].bridged), relay, string.concat("Cordon wrapped ", a[i].symbol, " xStock"), sym);
            MirrorFeed feed = new MirrorFeed(relay, stock);
            vm.serializeAddress(a[i].symbol, "relay", relay);
            vm.serializeAddress(a[i].symbol, "stock", address(stock));
            string memory one = vm.serializeAddress(a[i].symbol, "feed", address(feed));
            json = vm.serializeString("mirrors", a[i].symbol, one);
        }
        vm.stopBroadcast();
        vm.writeJson(json, string.concat(DIR, "99901.mirrors.json"));
    }

    function bind() external {
        require(block.chainid == HYPEREVM, "run on HyperEVM");
        ElysiumAssets.Asset[] memory a = ElysiumAssets.all();
        string memory m = vm.readFile(string.concat(DIR, "99901.mirrors.json"));
        vm.startBroadcast();
        for (uint256 i; i < a.length; ++i) {
            string memory p = string.concat(".", a[i].symbol);
            ElysiumRelay(vm.parseJsonAddress(m, string.concat(p, ".relay"))).bind(
                vm.parseJsonAddress(m, string.concat(p, ".stock")), vm.parseJsonAddress(m, string.concat(p, ".feed"))
            );
        }
        vm.stopBroadcast();
    }

    function listing() external {
        string memory d = vm.readFile(string.concat(DIR, "99901.json"));
        AssetGate gate = AssetGate(vm.parseJsonAddress(d, ".assetGate"));
        PriceOracle oracle = PriceOracle(vm.parseJsonAddress(d, ".priceOracle"));
        TimelockController timelock = TimelockController(payable(vm.parseJsonAddress(d, ".timelock")));
        (address[] memory targets, bytes[] memory calls) = batch(gate, oracle, vm.readFile(string.concat(DIR, "99901.mirrors.json")));
        uint256[] memory values = new uint256[](targets.length);
        bytes32 salt = keccak256("cordon.elysium.listing.v1");
        uint256 delay = timelock.getMinDelay();
        vm.serializeAddress("listing", "timelock", address(timelock));
        vm.serializeBytes(
            "listing",
            "scheduleCalldata",
            abi.encodeCall(TimelockController.scheduleBatch, (targets, values, calls, bytes32(0), salt, delay))
        );
        string memory json = vm.serializeBytes(
            "listing", "executeCalldata", abi.encodeCall(TimelockController.executeBatch, (targets, values, calls, bytes32(0), salt))
        );
        vm.writeJson(json, string.concat(DIR, "99901.listing.json"));
        console.log("listing batch written:", targets.length, "calls");
    }

    /// register (STOCK8056: the mirror is an ERC-8056 token) + setFeed per asset.
    function batch(AssetGate gate, PriceOracle oracle, string memory mirrorsJson)
        public
        view
        returns (address[] memory targets, bytes[] memory calls)
    {
        ElysiumAssets.Asset[] memory a = ElysiumAssets.all();
        targets = new address[](2 * a.length);
        calls = new bytes[](targets.length);
        for (uint256 i; i < a.length; ++i) {
            string memory p = string.concat(".", a[i].symbol);
            address stock = vm.parseJsonAddress(mirrorsJson, string.concat(p, ".stock"));
            address feed = vm.parseJsonAddress(mirrorsJson, string.concat(p, ".feed"));
            (targets[2 * i], calls[2 * i]) = (
                address(gate),
                abi.encodeCall(AssetGate.register, (stock, AssetGate.Class.STOCK8056, gate.ALL_CLAIMS(), gate.ALL_TEMPLATES()))
            );
            (targets[2 * i + 1], calls[2 * i + 1]) =
                (address(oracle), abi.encodeCall(PriceOracle.setFeed, (stock, AggregatorV3Interface(feed), HEARTBEAT)));
        }
    }
}
