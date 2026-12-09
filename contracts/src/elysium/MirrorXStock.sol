// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20, SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {IERC8056} from "../interfaces/IERC8056.sol";

/// Arbitrum address aliasing: a parent-chain contract's messages arrive from this address.
function l1ToL2Alias(address l1) pure returns (address) {
    unchecked {
        return address(uint160(l1) + uint160(0x1111000000000000000000000000000000001111));
    }
}

/// Elysium side of one xStock. Wraps the bridged ERC-4626 xStock vault token (e.g. the
/// Elysium copy of wNVDAx, a plain ERC-20 there) 1:1 and gives it the ERC-8056 view the
/// Cordon core already prices and indexes Robinhood Stock Tokens by: balances never
/// change, and the xStock multiplier (one vault share = `uiMultiplier` underlying shares)
/// arrives from ElysiumRelay on HyperEVM, including a scheduled change ahead of time.
/// `effectiveAt` keeps the time the multiplier in force last changed (scheduled or not),
/// so PriceOracle keeps refusing price rounds from before it, as for a Stock Token.
/// Before the first sync every multiplier reads 0, which the core treats as a broken
/// asset (ActionEngine keeps its last index); list the token only after a sync.
contract MirrorXStock is ERC20, IERC8056 {
    using SafeERC20 for IERC20;

    IERC20 public immutable bridged;
    address public immutable relay; // the aliased ElysiumRelay
    uint8 internal immutable _decimals;

    uint64 public nonce;
    uint256 internal current;
    uint256 internal next;
    uint256 public effectiveAt;

    /// Emitted when a multiplier schedule from the relay is applied.
    event Synced(uint64 nonce, uint256 current, uint256 next, uint256 at);

    error NotRelay();
    error BadMultiplier();

    /// `relayOnHyperEVM` is the ElysiumRelay address on the parent chain (not aliased).
    constructor(IERC20 bridged_, address relayOnHyperEVM, string memory name_, string memory symbol_)
        ERC20(name_, symbol_)
    {
        (bridged, relay, _decimals) = (bridged_, l1ToL2Alias(relayOnHyperEVM), IERC20Metadata(address(bridged_)).decimals());
    }

    function decimals() public view override returns (uint8) {
        return _decimals;
    }

    /// Deposits `amount` bridged tokens and mints the same amount.
    function wrap(uint256 amount) external {
        bridged.safeTransferFrom(msg.sender, address(this), amount);
        _mint(msg.sender, amount);
    }

    /// Burns `amount` and returns the same amount of bridged tokens.
    function unwrap(uint256 amount) external {
        _burn(msg.sender, amount);
        bridged.safeTransfer(msg.sender, amount);
    }

    /// Applies a multiplier schedule from the relay. Retryable tickets can be redeemed out
    /// of order, so an older nonce is ignored rather than reverted (a revert would leave
    /// the ticket pending for nothing). A schedule with an activation time sets it; one
    /// without (the xStock rolled the update in, or applied it at once) keeps the last
    /// one unless the multiplier in force changed, which then counts as taking effect now.
    function sync(uint64 n, uint256 current_, uint256 next_, uint256 at) external {
        if (msg.sender != relay) revert NotRelay();
        if (current_ == 0 || next_ == 0) revert BadMultiplier();
        if (n <= nonce) return;
        uint256 before = uiMultiplier();
        (nonce, current, next) = (n, current_, next_);
        if (at != 0) effectiveAt = at;
        else if (current_ != before) effectiveAt = block.timestamp;
        emit Synced(n, current_, next_, effectiveAt);
    }

    /// Multiplier in force now (1e18 = 1x).
    function uiMultiplier() public view returns (uint256) {
        return effectiveAt != 0 && block.timestamp >= effectiveAt ? next : current;
    }

    /// Multiplier that takes effect at `effectiveAt`.
    function newUIMultiplier() external view returns (uint256) {
        return next;
    }
}
