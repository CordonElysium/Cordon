// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {ActionEngine} from "../src/ActionEngine.sol";
import {AssetGate} from "../src/AssetGate.sol";
import {CordonControl} from "../src/CordonControl.sol";
import {PriceOracle} from "../src/PriceOracle.sol";
import {IERC8056, effectiveMultiplier} from "../src/interfaces/IERC8056.sol";
import {ElysiumRelay, IInbox, IXStock} from "../src/elysium/ElysiumRelay.sol";
import {MirrorXStock, l1ToL2Alias} from "../src/elysium/MirrorXStock.sol";
import {MirrorFeed} from "../src/elysium/MirrorFeed.sol";

/// The xStock fields the relay reads, settable.
contract FakeXStock {
    uint256 public lastMultiplier = 1e18;
    uint256 public newMultiplier = 1e18;
    uint256 public newMultiplierActivationTime;
    uint256 public feePerPeriod;

    function set(uint256 last, uint256 next, uint256 at) external {
        (lastMultiplier, newMultiplier, newMultiplierActivationTime) = (last, next, at);
    }

    function setFee(uint256 fee) external {
        feePerPeriod = fee;
    }
}

contract FakeVault {
    address public asset;

    constructor(address asset_) {
        asset = asset_;
    }
}

/// Records the last retryable ticket instead of sending it.
contract FakeInbox {
    address public to;
    bytes public data;
    uint256 public value;
    address public refund;
    uint256 public tickets;

    function createRetryableTicket(address to_, uint256, uint256, address excess, address, uint256, uint256, bytes calldata data_)
        external
        payable
        returns (uint256)
    {
        (to, data, value, refund) = (to_, data_, msg.value, excess);
        return ++tickets;
    }
}

/// Stands in for the HyperCore oraclePx precompile (etched at 0x807).
contract FakeOraclePx {
    mapping(uint32 => uint64) public px;
    bool public broken;

    function set(uint32 index, uint64 p) external {
        px[index] = p;
    }

    function breakIt() external {
        broken = true;
    }

    fallback(bytes calldata input) external returns (bytes memory) {
        if (broken) revert();
        return abi.encode(px[abi.decode(input, (uint32))]);
    }
}

contract Bridged is ERC20 {
    constructor() ERC20("Wrapped NVIDIA xStock", "wNVDAx") {
        _mint(msg.sender, 1000e18);
    }
}

contract ElysiumTest is Test {
    uint32 internal constant NVDA = 10002; // xyz:NVDA
    FakeOraclePx internal constant PX = FakeOraclePx(0x0000000000000000000000000000000000000807);

    FakeXStock internal xs = new FakeXStock();
    FakeInbox internal inbox = new FakeInbox();
    ElysiumRelay internal relay;
    Bridged internal bridged = new Bridged();
    MirrorXStock internal stock;
    MirrorFeed internal feed;

    function setUp() public {
        vm.warp(1_800_000_000);
        vm.etch(address(PX), address(new FakeOraclePx()).code);
        relay = new ElysiumRelay(IInbox(address(inbox)), IXStock(address(xs)), IERC4626(address(new FakeVault(address(xs)))), NVDA, 3);
        stock = new MirrorXStock(bridged, address(relay), "Cordon wNVDAx", "cwNVDAx");
        feed = new MirrorFeed(address(relay), stock);
        relay.bind(address(stock), address(feed));
    }

    /// Redeems the last ticket on "Elysium" as the aliased relay.
    function _deliver() internal {
        (address to, bytes memory data) = (inbox.to(), inbox.data());
        vm.prank(l1ToL2Alias(address(relay)));
        (bool ok, bytes memory ret) = to.call(data);
        if (!ok) {
            assembly {
                revert(add(ret, 32), mload(ret))
            }
        }
    }

    // --- relay setup ---

    function test_relayRejectsAVaultOfAnotherToken() public {
        FakeVault other = new FakeVault(address(1));
        vm.expectRevert(ElysiumRelay.WrongVault.selector);
        new ElysiumRelay(IInbox(address(inbox)), IXStock(address(xs)), IERC4626(address(other)), NVDA, 3);
    }

    function test_relayRejectsMoreThanEightPriceDecimals() public {
        FakeVault v = new FakeVault(address(xs));
        vm.expectRevert(ElysiumRelay.BadDecimals.selector);
        new ElysiumRelay(IInbox(address(inbox)), IXStock(address(xs)), IERC4626(address(v)), NVDA, 9);
    }

    function test_bindIsOnceAndDeployerOnly() public {
        vm.expectRevert(ElysiumRelay.AlreadyBound.selector);
        relay.bind(address(1), address(2));
        vm.prank(makeAddr("anyone"));
        vm.expectRevert(ElysiumRelay.NotDeployer.selector);
        relay.bind(address(1), address(2));
    }

    function test_unboundRelaySendsNothing() public {
        ElysiumRelay fresh =
            new ElysiumRelay(IInbox(address(inbox)), IXStock(address(xs)), IERC4626(address(new FakeVault(address(xs)))), NVDA, 3);
        vm.expectRevert(ElysiumRelay.NotBound.selector);
        fresh.pushMultiplier(0, 0, 0);
    }

    // --- multiplier ---

    function test_multiplierWithNothingPending() public {
        xs.set(1e18, 1.002820094544666600e18, 0);
        address payer = makeAddr("payer");
        vm.deal(payer, 1 ether);
        vm.prank(payer);
        relay.pushMultiplier{value: 0.01 ether}(1, 2, 3);
        assertEq(inbox.to(), address(stock));
        assertEq(inbox.value(), 0.01 ether);
        assertEq(inbox.refund(), payer);
        _deliver();
        assertEq(stock.uiMultiplier(), 1.002820094544666600e18);
        assertEq(stock.newUIMultiplier(), 1.002820094544666600e18);
        assertEq(stock.effectiveAt(), block.timestamp); // the first multiplier takes effect on arrival
        assertEq(effectiveMultiplier(IERC8056(address(stock))), 1.002820094544666600e18);
    }

    function test_scheduledDividendIsKnownAheadAndAppliesOnTime() public {
        uint256 at = block.timestamp + 1 days;
        xs.set(1e18, 1.004e18, at);
        relay.pushMultiplier(0, 0, 0);
        _deliver();
        assertEq(stock.uiMultiplier(), 1e18);
        assertEq(stock.newUIMultiplier(), 1.004e18);
        assertEq(stock.effectiveAt(), at);
        assertEq(effectiveMultiplier(IERC8056(address(stock))), 1e18);
        vm.warp(at);
        assertEq(stock.uiMultiplier(), 1.004e18);
        assertEq(effectiveMultiplier(IERC8056(address(stock))), 1.004e18);
    }

    function test_activationAlreadyPassedOnHyperEVM() public {
        uint256 at = block.timestamp - 1;
        xs.set(1e18, 1.004e18, at);
        relay.pushMultiplier(0, 0, 0);
        _deliver();
        assertEq(stock.uiMultiplier(), 1.004e18);
        assertEq(stock.effectiveAt(), at); // kept, so older price rounds stay refused
    }

    function test_rolledInUpdateKeepsTheActivationTime() public {
        uint256 at = block.timestamp + 1 hours;
        xs.set(1e18, 1.004e18, at);
        relay.pushMultiplier(0, 0, 0);
        _deliver();
        vm.warp(at + 1);
        xs.set(1.004e18, 1.004e18, 0); // the xStock rolled the update in and zeroed the time
        relay.pushMultiplier(0, 0, 0);
        _deliver();
        assertEq(stock.uiMultiplier(), 1.004e18);
        assertEq(stock.effectiveAt(), at);
    }

    function test_unscheduledChangeTakesEffectWhenElysiumLearnsIt() public {
        relay.pushMultiplier(0, 0, 0);
        _deliver();
        vm.warp(block.timestamp + 1 days);
        xs.set(1.002e18, 1.002e18, 0); // applied at once on HyperEVM
        relay.pushMultiplier(0, 0, 0);
        _deliver();
        assertEq(stock.uiMultiplier(), 1.002e18);
        assertEq(stock.effectiveAt(), block.timestamp);
        uint256 learned = block.timestamp;
        vm.warp(block.timestamp + 1 hours);
        relay.pushMultiplier(0, 0, 0); // same multiplier again: time kept
        _deliver();
        assertEq(stock.effectiveAt(), learned);
    }

    function test_feeChargingXStockIsRefused() public {
        xs.setFee(1);
        vm.expectRevert(ElysiumRelay.FeeToken.selector);
        relay.pushMultiplier(0, 0, 0);
    }

    function test_unsyncedMirrorReadsZero() public view {
        assertEq(stock.uiMultiplier(), 0);
        assertEq(effectiveMultiplier(IERC8056(address(stock))), 0);
    }

    function test_onlyTheAliasedRelaySyncs() public {
        vm.expectRevert(MirrorXStock.NotRelay.selector);
        stock.sync(1, 1e18, 1e18, 0);
        vm.prank(address(relay)); // the unaliased address is not the relay on Elysium
        vm.expectRevert(MirrorXStock.NotRelay.selector);
        stock.sync(1, 1e18, 1e18, 0);
    }

    function test_olderTicketRedeemedLateIsIgnored() public {
        xs.set(1e18, 1.001e18, 0);
        relay.pushMultiplier(0, 0, 0);
        bytes memory first = inbox.data();
        xs.set(1.001e18, 1.002e18, 0);
        relay.pushMultiplier(0, 0, 0);
        _deliver();
        vm.prank(l1ToL2Alias(address(relay)));
        (bool ok,) = address(stock).call(first);
        assertTrue(ok);
        assertEq(stock.uiMultiplier(), 1.002e18);
        assertEq(stock.nonce(), 2);
    }

    function test_zeroMultiplierIsRejected() public {
        vm.prank(l1ToL2Alias(address(relay)));
        vm.expectRevert(MirrorXStock.BadMultiplier.selector);
        stock.sync(1, 0, 1e18, 0);
    }

    // --- wrapping ---

    function test_wrapAndUnwrapOneToOne() public {
        bridged.approve(address(stock), 10e18);
        stock.wrap(10e18);
        assertEq(stock.balanceOf(address(this)), 10e18);
        assertEq(bridged.balanceOf(address(stock)), 10e18);
        stock.unwrap(4e18);
        assertEq(stock.balanceOf(address(this)), 6e18);
        assertEq(bridged.balanceOf(address(this)), 994e18);
        assertEq(stock.totalSupply(), bridged.balanceOf(address(stock)));
        assertEq(stock.decimals(), 18);
    }

    // --- price ---

    function test_priceIsScaledToEightDecimals() public {
        PX.set(NVDA, 130960); // 130.960, 3 decimals
        assertEq(relay.price(), 130.96e8);
        ElysiumRelay skhy = new ElysiumRelay(
            IInbox(address(inbox)), IXStock(address(xs)), IERC4626(address(new FakeVault(address(xs)))), 10099, 4
        );
        PX.set(10099, 1308700); // 130.8700, 4 decimals
        assertEq(skhy.price(), 130.87e8);
    }

    function test_missingOrBrokenPriceReverts() public {
        vm.expectRevert(ElysiumRelay.NoPrice.selector);
        relay.price();
        PX.set(NVDA, 1);
        PX.breakIt();
        vm.expectRevert(ElysiumRelay.NoPrice.selector);
        relay.price();
    }

    function test_pricePushFillsRounds() public {
        PX.set(NVDA, 130960);
        relay.pushPrice(0, 0, 0);
        assertEq(inbox.to(), address(feed));
        vm.warp(block.timestamp + 60);
        _deliver();
        (uint80 id, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredIn) = feed.latestRoundData();
        assertEq(id, 1);
        assertEq(answer, 130.96e8);
        assertEq(updatedAt, block.timestamp); // published on Elysium now, never backdated
        assertEq(startedAt, updatedAt);
        assertEq(answeredIn, 1);
        assertEq(feed.lastObservedAt(), block.timestamp - 60);
    }

    function test_feedIgnoresOlderAndHeldBackTickets() public {
        vm.startPrank(l1ToL2Alias(address(relay)));
        feed.push(100e8, block.timestamp - 10);
        feed.push(99e8, block.timestamp - 20); // observed earlier: ignored
        feed.push(99e8, block.timestamp - 10); // same observation time: ignored
        assertEq(feed.latestRound(), 1);
        vm.warp(block.timestamp + 1 hours);
        feed.push(98e8, block.timestamp - feed.MAX_DELAY() - 1); // held back too long: ignored
        assertEq(feed.latestRound(), 1);
        feed.push(101e8, block.timestamp - feed.MAX_DELAY()); // just in time
        vm.stopPrank();
        (, int256 a,, uint256 at,) = feed.getRoundData(2);
        assertEq(a, 101e8);
        assertEq(at, block.timestamp);
        (, int256 none,, uint256 noneAt,) = feed.getRoundData(3);
        assertEq(none, 0);
        assertEq(noneAt, 0);
    }

    function test_feedDropsAPriceFromBeforeAMultiplierChange() public {
        uint256 at = block.timestamp + 10;
        xs.set(1e18, 10e18, at); // a 10:1 split at `at`
        relay.pushMultiplier(0, 0, 0);
        _deliver();
        vm.warp(at + 30);
        vm.startPrank(l1ToL2Alias(address(relay)));
        feed.push(1000e8, at - 1); // pre-split price landing after the split: dropped
        assertEq(feed.latestRound(), 0);
        feed.push(100e8, at); // observed at the split: kept
        vm.stopPrank();
        assertEq(feed.latestRound(), 1);
    }

    function test_feedRejectsBadAnswersAndStrangers() public {
        vm.expectRevert(MirrorFeed.NotRelay.selector);
        feed.push(1, block.timestamp);
        vm.startPrank(l1ToL2Alias(address(relay)));
        vm.expectRevert(MirrorFeed.BadAnswer.selector);
        feed.push(0, block.timestamp);
        vm.expectRevert(MirrorFeed.BadAnswer.selector);
        feed.push(-1, block.timestamp);
        vm.stopPrank();
    }

    // --- the unchanged Cordon core on top ---

    function test_priceOracleValuesTheMirrorLikeAStockToken() public {
        AssetGate gate = new AssetGate(address(this));
        PriceOracle oracle = new PriceOracle(address(this), gate);
        gate.register(address(stock), AssetGate.Class.STOCK8056, gate.ALL_CLAIMS(), gate.ALL_TEMPLATES());
        oracle.setFeed(address(stock), feed, 1 hours);
        xs.set(1e18, 1.002820094544666600e18, 0);
        relay.pushMultiplier(0, 0, 0);
        _deliver();
        PX.set(NVDA, 130960);
        relay.pushPrice(0, 0, 0);
        _deliver();
        // USD per raw unit, 1e27 = $1: per-share price x multiplier / 1e18 raw units per token
        uint256 expected = 130.96e8 * uint256(1e27) / 1e8 * 1.002820094544666600e18 / 1e18 / 1e18;
        assertEq(oracle.rawPrice(address(stock), 1), expected);

        // A round older than a dividend that has taken effect is stale, and stays stale
        // when anyone pushes the schedule again after the activation.
        uint256 at = block.timestamp + 30 minutes;
        xs.set(1.002820094544666600e18, 1.006e18, at);
        relay.pushMultiplier(0, 0, 0);
        _deliver();
        vm.warp(at);
        vm.expectRevert(abi.encodeWithSelector(PriceOracle.StaleOracle.selector, address(stock), uint80(1)));
        oracle.rawPrice(address(stock), 1);
        vm.warp(at + 1);
        xs.set(1.006e18, 1.006e18, 0);
        relay.pushMultiplier(0, 0, 0);
        _deliver();
        vm.expectRevert(abi.encodeWithSelector(PriceOracle.StaleOracle.selector, address(stock), uint80(1)));
        oracle.rawPrice(address(stock), 1);
    }

    function test_actionEngineBooksTheDividendAsIncome() public {
        AssetGate gate = new AssetGate(address(this));
        ActionEngine actions = new ActionEngine(gate, new CordonControl(address(this), address(this), address(0)));
        gate.register(address(stock), AssetGate.Class.STOCK8056, gate.ALL_CLAIMS(), gate.ALL_TEMPLATES());
        xs.set(1e18, 1e18, 0);
        relay.pushMultiplier(0, 0, 0);
        _deliver();
        (, uint256 j0) = actions.sync(address(stock));
        assertEq(j0, 1e36);
        uint256 at = block.timestamp + 1 days;
        xs.set(1e18, 1.01e18, at);
        relay.pushMultiplier(0, 0, 0);
        _deliver();
        vm.warp(at);
        (, uint256 j1) = actions.sync(address(stock));
        assertEq(j1, uint256(1e36) * 1e18 / 1.01e18);
    }
}
