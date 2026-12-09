// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";

/// The parts of an xStock (Backed rebasing token) the relay reads.
interface IXStock {
    function lastMultiplier() external view returns (uint256);
    function newMultiplier() external view returns (uint256);
    function newMultiplierActivationTime() external view returns (uint256);
    function feePerPeriod() external view returns (uint256);
}

/// Arbitrum Nitro Inbox (ETH-style: the parent chain's native coin pays the ticket).
interface IInbox {
    function createRetryableTicket(
        address to,
        uint256 l2CallValue,
        uint256 maxSubmissionCost,
        address excessFeeRefundAddress,
        address callValueRefundAddress,
        uint256 gasLimit,
        uint256 maxFeePerGas,
        bytes calldata data
    ) external payable returns (uint256);
}

/// Receivers on Elysium (see MirrorXStock and MirrorFeed).
interface IMirrorXStock {
    function sync(uint64 nonce, uint256 current, uint256 next, uint256 at) external;
}

interface IMirrorFeed {
    function push(int256 answer, uint256 observedAt) external;
}

/// HyperEVM side of one xStock listed on Elysium. Reads the xStock's multiplier schedule
/// and the HyperCore oracle price of a matching perp, and sends both to Elysium as
/// retryable tickets through Elysium's own Inbox. Anyone can push (the caller pays the
/// ticket); nobody can choose what is sent, and the Elysium receivers accept only this
/// contract's aliased address, so the mirror is as trustworthy as the two sources.
contract ElysiumRelay {
    /// HyperCore oracle-price read precompile on HyperEVM: oraclePx(uint32) -> uint64.
    address internal constant ORACLE_PX = 0x0000000000000000000000000000000000000807;
    uint8 public constant FEED_DECIMALS = 8;

    IInbox public immutable inbox;
    IXStock public immutable xStock;
    /// HyperCore perp index as the precompile takes it: 10000 * perpDex + index in meta.
    uint32 public immutable perpIndex;
    /// Decimals of the precompile's price for that perp: 6 - szDecimals.
    uint8 public immutable pxDecimals;
    address internal immutable deployer;

    address public stock;
    address public feed;
    uint64 public nonce;

    /// Emitted when the Elysium receivers are set.
    event Bound(address stock, address feed);
    /// Emitted for every multiplier schedule sent.
    event MultiplierPushed(uint64 nonce, uint256 current, uint256 next, uint256 at, uint256 ticket);
    /// Emitted for every price sent (FEED_DECIMALS decimals).
    event PricePushed(int256 answer, uint256 observedAt, uint256 ticket);

    error AlreadyBound();
    error NotBound();
    error NotDeployer();
    error WrongVault();
    error BadDecimals();
    error FeeToken();
    error NoPrice();

    /// `wrapped` is the ERC-4626 vault bridged to Elysium (e.g. wNVDAx); it must hold
    /// `xStock`, so one vault share is one xStock share and its assets per share is the
    /// xStock multiplier.
    constructor(IInbox inbox_, IXStock xStock_, IERC4626 wrapped, uint32 perpIndex_, uint8 pxDecimals_) {
        if (wrapped.asset() != address(xStock_)) revert WrongVault();
        if (pxDecimals_ > FEED_DECIMALS) revert BadDecimals();
        (inbox, xStock, perpIndex, pxDecimals, deployer) = (inbox_, xStock_, perpIndex_, pxDecimals_, msg.sender);
    }

    /// Sets the Elysium receivers, once. They are deployed after this contract because
    /// they take its address.
    function bind(address stock_, address feed_) external {
        if (msg.sender != deployer) revert NotDeployer();
        if (stock != address(0)) revert AlreadyBound();
        (stock, feed) = (stock_, feed_);
        emit Bound(stock_, feed_);
    }

    /// Sends the multiplier now in force, the next one and the activation time the xStock
    /// holds (a passed one too; 0 once the xStock has rolled the update in). Fee-charging
    /// xStocks decay their multiplier every period, which a pushed schedule cannot follow,
    /// so they are refused.
    function pushMultiplier(uint256 maxSubmissionCost, uint256 gasLimit, uint256 maxFeePerGas)
        external
        payable
        returns (uint256 ticket)
    {
        if (xStock.feePerPeriod() != 0) revert FeeToken();
        uint256 next = xStock.newMultiplier();
        uint256 at = xStock.newMultiplierActivationTime();
        uint256 current = block.timestamp < at ? xStock.lastMultiplier() : next;
        uint64 n = ++nonce;
        ticket = _send(stock, abi.encodeCall(IMirrorXStock.sync, (n, current, next, at)), maxSubmissionCost, gasLimit, maxFeePerGas);
        emit MultiplierPushed(n, current, next, at, ticket);
    }

    /// Sends the perp's HyperCore oracle price (USD per share), stamped with this block's time.
    function pushPrice(uint256 maxSubmissionCost, uint256 gasLimit, uint256 maxFeePerGas)
        external
        payable
        returns (uint256 ticket)
    {
        int256 answer = price();
        ticket = _send(feed, abi.encodeCall(IMirrorFeed.push, (answer, block.timestamp)), maxSubmissionCost, gasLimit, maxFeePerGas);
        emit PricePushed(answer, block.timestamp, ticket);
    }

    /// The perp's oracle price now, with FEED_DECIMALS decimals.
    function price() public view returns (int256) {
        (bool ok, bytes memory ret) = ORACLE_PX.staticcall(abi.encode(perpIndex));
        if (!ok || ret.length != 32) revert NoPrice();
        uint256 px = abi.decode(ret, (uint64));
        if (px == 0) revert NoPrice();
        return int256(px * 10 ** (FEED_DECIMALS - pxDecimals));
    }

    function _send(address to, bytes memory data, uint256 maxSubmissionCost, uint256 gasLimit, uint256 maxFeePerGas)
        internal
        returns (uint256)
    {
        if (to == address(0)) revert NotBound();
        return inbox.createRetryableTicket{value: msg.value}(
            to, 0, maxSubmissionCost, msg.sender, msg.sender, gasLimit, maxFeePerGas, data
        );
    }
}
