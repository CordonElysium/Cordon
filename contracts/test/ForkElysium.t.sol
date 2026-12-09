// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Test, Vm} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {IERC8056, effectiveMultiplier} from "../src/interfaces/IERC8056.sol";
import {ElysiumRelay, IInbox, IXStock} from "../src/elysium/ElysiumRelay.sol";
import {MirrorXStock, l1ToL2Alias} from "../src/elysium/MirrorXStock.sol";
import {MirrorFeed} from "../src/elysium/MirrorFeed.sol";

interface IArbInbox {
    function bridge() external view returns (address);
    function calculateRetryableSubmissionFee(uint256 dataLength, uint256 baseFee) external view returns (uint256);
}

interface IArbBridge {
    function delayedMessageCount() external view returns (uint256);
}

interface IBackedXStock {
    function getCurrentMultiplier() external view returns (uint256, uint256, uint256);
    function newMultiplier() external view returns (uint256);
}

/// Stands in for the HyperCore oraclePx precompile, which a Foundry fork cannot run.
contract ForkOraclePx {
    fallback(bytes calldata) external returns (bytes memory) {
        return abi.encode(uint64(130960));
    }
}

/// The relay against REAL HyperEVM contracts (NVDAx, wNVDAx, Elysium's Inbox), then the
/// ticket replayed on a REAL Elysium fork into a MirrorXStock over the bridged wNVDAx.
/// Offline `forge test` skips it. Run with
///   HYPEREVM_RPC_URL=https://rpc.hyperliquid.xyz/evm ELYSIUM_RPC_URL=https://rpc.elysium.kinetiq.xyz \
///   forge test --match-path test/ForkElysium.t.sol
contract ForkElysiumTest is Test {
    uint256 internal constant HYPEREVM = 999;
    uint256 internal constant ELYSIUM = 99901;
    address internal constant INBOX = 0xce59f8B65ad41C9DAE4c07A0571a39824bD92cff;
    address internal constant NVDAX = 0xc845b2894dBddd03858fd2D643B4eF725fE0849d;
    address internal constant WNVDAX = 0xa8ddb5Cd96b5222AFe198316E9A57CAA642850D5;
    address internal constant WNVDAX_ON_ELYSIUM = 0x11265018bF2d5a99fb71EFaE73aD670203C1dF44;

    uint256 internal hyper;
    ElysiumRelay internal relay;

    function setUp() public {
        string memory url = vm.envOr("HYPEREVM_RPC_URL", string(""));
        if (bytes(url).length == 0) {
            vm.skip(true);
            return;
        }
        hyper = vm.createSelectFork(url);
        assertEq(block.chainid, HYPEREVM);
        vm.etch(0x0000000000000000000000000000000000000807, address(new ForkOraclePx()).code);
        relay = new ElysiumRelay(IInbox(INBOX), IXStock(NVDAX), IERC4626(WNVDAX), 10002, 3);
        relay.bind(makeAddr("stock"), makeAddr("feed"));
        vm.deal(address(this), 10 ether);
    }

    function _fees(uint256 len) internal view returns (uint256 sub, uint256 value) {
        sub = IArbInbox(INBOX).calculateRetryableSubmissionFee(len, 0) * 2;
        value = sub + 300_000 * 1 gwei;
    }

    function test_realInboxAcceptsBothTickets() public {
        IArbBridge bridge = IArbBridge(IArbInbox(INBOX).bridge());
        uint256 before = bridge.delayedMessageCount();
        (uint256 sub, uint256 value) = _fees(4 + 4 * 32);
        relay.pushMultiplier{value: value}(sub, 300_000, 1 gwei);
        (sub, value) = _fees(4 + 2 * 32);
        relay.pushPrice{value: value}(sub, 300_000, 1 gwei);
        assertEq(bridge.delayedMessageCount(), before + 2);
    }

    function test_sentScheduleIsTheRealXStockMultiplier() public {
        (uint256 m,,) = IBackedXStock(NVDAX).getCurrentMultiplier();
        assertEq(m, IERC4626(WNVDAX).convertToAssets(1e18), "wNVDAx share = one NVDAx share");
        (uint256 sub, uint256 value) = _fees(4 + 4 * 32);
        vm.recordLogs();
        relay.pushMultiplier{value: value}(sub, 300_000, 1 gwei);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 sig = keccak256("MultiplierPushed(uint64,uint256,uint256,uint256,uint256)");
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter != address(relay) || logs[i].topics[0] != sig) continue;
            (uint64 n, uint256 current, uint256 next, uint256 at,) =
                abi.decode(logs[i].data, (uint64, uint256, uint256, uint256, uint256));
            assertEq(n, 1);
            assertEq(at == 0 ? current : next, at == 0 ? m : IBackedXStock(NVDAX).newMultiplier());
            _replayOnElysium(n, current, next, at);
            return;
        }
        fail();
    }

    /// Replays the schedule on an Elysium fork as the aliased relay would deliver it.
    function _replayOnElysium(uint64 n, uint256 current, uint256 next, uint256 at) internal {
        string memory url = vm.envOr("ELYSIUM_RPC_URL", string(""));
        if (bytes(url).length == 0) return;
        address relayAddr = address(relay);
        vm.createSelectFork(url);
        assertEq(block.chainid, ELYSIUM);
        MirrorXStock stock = new MirrorXStock(IERC20(WNVDAX_ON_ELYSIUM), relayAddr, "Cordon wNVDAx", "cwNVDAx");
        assertEq(stock.decimals(), 18);
        vm.prank(l1ToL2Alias(relayAddr));
        stock.sync(n, current, next, at);
        assertEq(effectiveMultiplier(IERC8056(address(stock))), at != 0 && block.timestamp >= at ? next : current);

        MirrorFeed feed = new MirrorFeed(relayAddr, stock);
        vm.prank(l1ToL2Alias(relayAddr));
        feed.push(130.96e8, block.timestamp);
        (, int256 answer,,,) = feed.latestRoundData();
        assertEq(answer, 130.96e8);
    }
}
